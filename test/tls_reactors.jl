# HTTPS on several reactor threads: HTTP/1.1, HTTP/2 and WebSockets (on their
# own connections and on HTTP/2 streams) over TLS under a mixed load that
# checks every body, with connections dropped mid-transfer and, for task
# handlers, collections forced throughout; then clients that give up, which
# the handler must notice (`cancel_token`, `isconnected`).
# Client: test/tls/load.mjs. Ports 3810-3819.
# `julia -t 4 tls_reactors.jl reactors <n> [ms] [passes] [clients]` runs one
# thread count alone: `ms` per pass, passes from `i,t,ig,tg` (inline or task
# handlers, `g` with forced collections), that many client processes.
module TLSReactorTests

using Facil, Test, JSON

const PORTS = 3810:3819
const NEXT = Ref(0)
in_use(p) = !isempty(readchomp(ignorestatus(`lsof -nP -t -iTCP:$p`)))
function free_port()
    for _ in PORTS
        p = PORTS[NEXT[] % length(PORTS) + 1]
        NEXT[] += 1
        in_use(p) || return p
    end
    error("no free port in $PORTS")
end

const CERTS = joinpath(@__DIR__, "certs")
const CLIENT = joinpath(@__DIR__, "tls", "load.mjs")
cert(name) = joinpath(CERTS, name * "_cert.pem")
key(name) = joinpath(CERTS, name * "_key.pem")

pattern(n, seed) = UInt8[((i * 7 + (i >>> 10) + seed) & 0xff) % UInt8 for i in 0:n-1]
const PATTERNS = Dict{Tuple{Int,Int},Vector{UInt8}}()
const PLOCK = ReentrantLock()
cached(n, seed) = lock(() -> get!(() -> pattern(n, seed), PATTERNS, (n, seed)), PLOCK)

const GONE = Threads.Atomic{Int}(0)

# Works until its client has left, for 6 s at most. An inline handler holds
# its reactor thread, so it asks on each turn and does not yield.
function until_gone(req)
    tok = cancel_token(req)
    t0 = time()
    while !iscancelled(tok) && time() - t0 < 6
        Facil.fjl_on_reactor() ? Libc.systemsleep(0.01) : wait(tok; timeout = 0.05)
    end
    iscancelled(tok) && !isconnected(req) && Threads.atomic_add!(GONE, 1)
    "left"
end

function app(req)
    parts = split(path(uri(req)), '/')
    what = parts[2]
    if what == "gone"
        return until_gone(req)
    elseif what == "echo"
        return Response(StatusCodes.OK, body(req))
    elseif what == "cert"
        return something(client_certificate(req), "none")
    elseif what == "ws"
        return websocket(req; on_message = (ws, msg) -> send(ws, msg))
    elseif what == "ws-task"
        return websocket(req; on_message = (ws, msg) -> Threads.@spawn send(ws, msg))
    end
    length(parts) == 3 || return Response(StatusCodes.NOT_FOUND)
    n, seed = parse(Int, parts[3]), parse(Int, query_param(req, "s"; default = "0"))
    if what == "bytes"
        Response(StatusCodes.OK, cached(n, seed))
    elseif what == "fresh"
        Response(StatusCodes.OK, pattern(n, seed))
    elseif what == "stream"
        src = cached(n, seed)
        stream(req) do io
            for i in 1:65536:n
                write(io, src[i:min(i + 65535, n)])
            end
        end
    else
        Response(StatusCodes.NOT_FOUND)
    end
end

# Runs `procs` Node clients at once and adds up what they counted.
function load(port; ms, procs = 2, kw...)
    spec = Dict{String,Any}("port" => port, "ms" => ms, "cert" => cert("client"), "key" => key("client"))
    for (k, v) in kw
        spec[string(k)] = v
    end
    runs = [Threads.@spawn read(ignorestatus(`node $CLIENT $(JSON.json(spec))`), String) for _ in 1:procs]
    counts, aborts, errors = Dict{String,Dict{String,Int}}(), Dict{String,Int}(), String[]
    for x in runs
        out = fetch(x)
        isempty(strip(out)) && error("the Node client printed nothing")
        r = JSON.parse(out)
        for (name, c) in r["counts"], f in ("ok", "bad", "err")
            d = get!(() -> Dict("ok" => 0, "bad" => 0, "err" => 0), counts, name)
            d[f] += c[f]
        end
        for (name, n) in r["aborts"]
            aborts[name] = get(aborts, name, 0) + n
        end
        append!(errors, r["errors"])
    end
    (; counts, aborts, errors)
end

function wait_until(f; timeout = 20)
    t0 = time()
    while !f()
        time() - t0 > timeout && return false
        sleep(0.02)
    end
    true
end

const CHECKED = vcat(["$p $k" for p in ("h1", "h2") for k in
                      ("download 1024", "download 102400", "download 1048576", "upload 1024", "upload 102400",
                       "upload 1048576", "stream 300000", "fresh 102400", "client certificate")],
                     ["$p echo $n" for p in ("wss", "wss on h2") for n in (100, 300, 70000, 300000)])
const DROPPED = ["h1 without ALPN: dropped mid-download", "h1: dropped mid-download", "h2: dropped mid-download",
                 "h1 upload: dropped mid-upload", "wss: dropped mid-echo"]

function scenario(n, ms; passes = ((true, false), (false, true)), procs = 2)
    cfg = TLSConfig(cert("rsa"), key("rsa"); client_ca = cert("ca"))
    for (inline, collect) in passes
        @testset "$n reactor threads, $(inline ? "inline" : "task") handlers$(collect ? ", GC forced" : "")" begin
            p = free_port()
            srv = serve!(app, "127.0.0.1", p; tls = cfg, reactors = n, inline)
            stop = Threads.Atomic{Bool}(false)
            collections = Threads.Atomic{Int}(0)
            collector = collect ? Threads.@spawn(while !stop[]
                                                     GC.gc(rand(Bool))
                                                     Threads.atomic_add!(collections, 1)
                                                     sleep(0.002)
                                                 end) : nothing
            try
                @test Facil.fjl_reactor_threads() == n
                before = Facil.http2_stats()
                r = load(p; ms, procs, h1 = 8, h2 = 4, streams = 4, ws = 4, wsh2 = 2, aborts = 6)
                counts, aborts = r.counts, r.aborts
                println("  $n reactors, inline=$inline, gc=$collect: ",
                        sum(c["ok"] for c in values(counts); init = 0), " checked replies, ",
                        sum(values(aborts); init = 0), " dropped connections, ", collections[], " collections")
                flush(stdout)
                isempty(r.errors) || println("  ", r.errors)
                @test isempty(r.errors)
                @test all(c -> c["bad"] == 0 && c["err"] == 0, values(counts))
                for k in CHECKED
                    @test haskey(counts, k) && counts[k]["ok"] > 0
                end
                @test issubset(keys(aborts), DROPPED)
                issubset(keys(aborts), DROPPED) || println("  ", aborts)
                @test Facil.http2_stats().abuse == before.abuse
                @test !collect || collections[] > 20
                for k in DROPPED
                    @test get(aborts, k, 0) > 0
                end
                # a client that gives up is noticed by the handler it left, on either protocol
                for flag in ("--http1.1", "--http2"), _ in 1:2
                    gone = GONE[]
                    t0 = time()
                    run(ignorestatus(`curl -sk $flag --max-time 0.5 -o /dev/null "https://127.0.0.1:$p/gone"`))
                    @test wait_until(() -> GONE[] == gone + 1; timeout = 5)
                    @test time() - t0 < 5
                end
                @test wait_until(() -> Facil.connections(srv) == 0)
                stop[] = true
                collector === nothing || wait(collector)
                @test wait_until(() -> Facil.live_streams() == 0 && Facil.pinned_bodies() == 0 && Facil.paused_requests() == 0)
                @test read(`curl -sk --max-time 10 "https://127.0.0.1:$p/bytes/5?s=1"`) == pattern(5, 1)
            finally
                stop[] = true
                close(srv); wait(srv)
            end
        end
    end
end

function subprocess(threads, args...)
    cmd = `$(Base.julia_cmd()) -t $threads --project=$(Base.active_project()) $(@__FILE__) $args`
    success(pipeline(cmd; stdout, stderr))
end

function run_all()
    @testset "HTTPS on several reactor threads" begin
        for n in (2, 4, 8)
            @test subprocess(4, "reactors", n)
        end
    end
end

if isempty(ARGS) || ARGS[1] != "reactors"
    run_all()
else
    ms = length(ARGS) > 2 ? parse(Int, ARGS[3]) : 4000
    passes = [(startswith(x, "i"), endswith(x, "g")) for x in split(length(ARGS) > 3 ? ARGS[4] : "i,tg", ',')]
    procs = length(ARGS) > 4 ? parse(Int, ARGS[5]) : 2
    @testset "HTTPS on $(ARGS[2]) reactor threads" begin
        scenario(parse(Int, ARGS[2]), ms; passes, procs)
    end
end

end
