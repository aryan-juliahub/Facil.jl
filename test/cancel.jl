# A handler learns that its client left: isconnected in inline handlers, cancel
# tokens for requests, streams and event streams, over HTTP/1.1, HTTPS and
# HTTP/2. Ports 3820-3839.
module CancelTests

using Facil, Test, Sockets, JSON

const PORTS = 3820:3839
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
const CLIENT = joinpath(@__DIR__, "http2", "client.mjs")
const SLOW = get(ENV, "CI", "") == "true" ? 3 : 1
const TASKS = Threads.threadpoolsize() > 1
curl(args...) = read(ignorestatus(`curl -s -k --max-time 20 $args`), String)

function withserver(f, handler; tls = false, kw...)
    p = free_port()
    cfg = tls ? TLSConfig(joinpath(CERTS, "rsa_cert.pem"), joinpath(CERTS, "rsa_key.pem")) : nothing
    srv = serve!(handler, "127.0.0.1", p; tls = cfg, kw...)
    try
        f(p, srv)
    finally
        close(srv); wait(srv)
    end
end

function wait_until(f; timeout = 10)
    t0 = time()
    while !f()
        time() - t0 > timeout && return false
        sleep(0.02)
    end
    true
end

# Closes `s` with a reset instead of a FIN.
function reset_close(s::TCPSocket)
    fd = Base._fd(s)
    sol, linger = Sys.isapple() ? (0xffff, 0x0080) : (1, 13)
    ccall(:setsockopt, Cint, (Cint, Cint, Cint, Ptr{Cvoid}, Cuint), fd, sol, linger, Ref((Int32(1), Int32(0))), 8)
    close(s)
end

function read_all(s; timeout = 10)
    t = Timer(_ -> close(s), timeout)
    out = try
        String(read(s))
    catch
        ""
    end
    close(t)
    out
end

const REC = Dict{String,Any}()
const REC_LOCK = ReentrantLock()
record(id, x) = lock(() -> (REC[id] = x), REC_LOCK)
recorded(id) = lock(() -> get(REC, id, nothing), REC_LOCK)
const STARTED = Threads.Atomic{Int}(0)
const CANCELLED = Threads.Atomic{Int}(0)
const CALLBACKS = Threads.Atomic{Int}(0)
const KEPT = Any[]

# A pause that suits where the handler runs: the reactor must not yield.
pause(s) = Facil.fjl_on_reactor() ? Libc.systemsleep(s) : Facil.sleep(s)

function app(req)
    p, id = path(uri(req)), something(query(uri(req)), "")
    if p == "/work"
        tok = cancel_token(req)
        cb = Threads.Atomic{Bool}(false)
        on_cancel(() -> (cb[] = true), tok)
        Threads.atomic_add!(STARTED, 1)
        t0 = time()
        while !iscancelled(tok) && time() - t0 < 6
            pause(0.02)
        end
        record(id, (cancelled = iscancelled(tok), connected = isconnected(req), after = time() - t0,
                    same = cancel_token(req) === tok, cb = cb))
        return "worked"
    elseif p == "/quick"
        tok = cancel_token(req)
        on_cancel(() -> Threads.atomic_add!(CALLBACKS, 1), tok)
        ok = true
        for _ in 1:3
            ok &= !iscancelled(tok) && isconnected(req)
            pause(0.002)
        end
        Facil.fjl_on_reactor() || (ok &= !wait(tok; timeout = 0.005))
        lock(() -> push!(KEPT, tok), REC_LOCK)
        return ok ? "ok" : "cancelled"
    elseif p == "/hold"
        tok = cancel_token(req)
        on_cancel(() -> Threads.atomic_add!(CALLBACKS, 1), tok)
        Threads.atomic_add!(STARTED, 1)
        wait(tok; timeout = 30) && Threads.atomic_add!(CANCELLED, 1)
        return "held"
    elseif p == "/poll"
        Threads.atomic_add!(STARTED, 1)
        t0 = time()
        while isconnected(req) && time() - t0 < 3
            pause(0.005)
        end
        isconnected(req) || Threads.atomic_add!(CANCELLED, 1)
        return "polled"
    elseif p == "/stream" || p == "/stream-lazy"
        from_req = p == "/stream" ? cancel_token(req) : nothing
        return stream(req; headers = ["content-type" => "text/plain"]) do io
            tok = cancel_token(io)
            Threads.atomic_add!(STARTED, 1)
            t0 = time()
            threw = false
            try
                while !iscancelled(tok) && time() - t0 < 6
                    println(io, "tick")
                    flush(io)
                    pause(0.02)
                end
            catch e
                e isa Base.IOError || rethrow()
                threw = true
            end
            wait_until(() -> iscancelled(tok); timeout = 2)
            iscancelled(tok) && Threads.atomic_add!(CANCELLED, 1)
            record(id, (cancelled = iscancelled(tok), same = from_req === nothing || from_req === tok,
                        after = time() - t0, open = isopen(io), threw = threw))
        end
    elseif p == "/stream-done"
        from_req = cancel_token(req)
        on_cancel(() -> Threads.atomic_add!(CALLBACKS, 1), from_req)
        return stream(req) do io
            lock(() -> push!(KEPT, cancel_token(io)), REC_LOCK)
            println(io, "all")
        end
    elseif p == "/sse"
        from_req = cancel_token(req)
        return sse(req) do s
            tok = cancel_token(s)
            Threads.atomic_add!(STARTED, 1)
            t0 = time()
            n = 0
            while !wait(tok; timeout = 0.02) && time() - t0 < 6
                write_event(s, "tick")
                n += 1
            end
            iscancelled(tok) && Threads.atomic_add!(CANCELLED, 1)
            record(id, (cancelled = iscancelled(tok), same = from_req === tok, after = time() - t0, events = n))
        end
    elseif p == "/sse-done"
        return sse(req) do s
            tok = cancel_token(s)
            on_cancel(() -> Threads.atomic_add!(CALLBACKS, 1), tok)
            lock(() -> push!(KEPT, tok), REC_LOCK)
            write_event(s, "only")
        end
    elseif p == "/wait-inline"
        tok = cancel_token(req)
        return try
            wait(tok)
            "waited"
        catch e
            e isa ArgumentError ? "refused" : rethrow()
        end
    end
    "ok"
end

# (scheme, curl flags, serve! keywords) for each protocol.
const PROTOCOLS = [("HTTP/1.1", "http", ["--http1.1"], false),
                   ("HTTPS", "https", ["--http1.1"], true),
                   ("HTTP/2 cleartext", "http", ["--http2-prior-knowledge"], false),
                   ("HTTP/2 over TLS", "https", ["--http2"], true)]
modes() = TASKS ? (false, true) : (true,)

function node(spec)
    run(pipeline(`node $CLIENT $(JSON.json(spec))`; stdout = devnull, stderr = devnull); wait = false)
end
node_wait(spec) = JSON.parse(read(ignorestatus(`node $CLIENT $(JSON.json(spec))`), String))

# Opens `n` connections that each send one request, then drops them all:
# every other one with a reset, the rest with a normal close.
function drop_clients(port, target, n; wait_started = true)
    s0 = STARTED[]
    socks = [connect(ip"127.0.0.1", port) for _ in 1:n]
    for s in socks
        write(s, "GET $target HTTP/1.1\r\nHost: x\r\n\r\n")
    end
    started = !wait_started || wait_until(() -> STARTED[] >= s0 + n; timeout = 20 * SLOW)
    for (i, s) in enumerate(socks)
        isodd(i) ? reset_close(s) : close(s)
    end
    started
end

no_leaks(srv) = wait_until(timeout = 30 * SLOW) do
    Facil.paused_requests() == 0 && Facil.connections(srv) == 0 && Facil.live_streams() == 0 &&
        isempty(Facil.WATCHED) && Facil.pinned_bodies() == 0
end

@testset "client gone: isconnected and cancel tokens" begin
    @testset "a token on its own" begin
        t = CancelToken()
        @test !iscancelled(t)
        t0 = time()
        @test wait(t; timeout = 0.1) == false
        @test 0.09 < time() - t0 < 1
        @test wait(t; timeout = 0) == false
        calls = Threads.Atomic{Int}(0)
        on_cancel(() -> Threads.atomic_add!(calls, 1), t)
        on_cancel(() -> error("logged, not thrown"), t)
        waiter = Threads.@spawn wait(t)
        timed = Threads.@spawn wait(t; timeout = 30)
        sleep(0.05)
        @test !istaskdone(waiter) && calls[] == 0
        Facil.cancel!(t)
        Facil.cancel!(t)
        @test iscancelled(t)
        @test fetch(waiter) === true && fetch(timed) === true
        @test wait(t) === true && wait(t; timeout = 5) === true
        @test wait_until(() -> calls[] == 1)
        on_cancel(() -> Threads.atomic_add!(calls, 1), t)
        @test wait_until(() -> calls[] == 2)
        sleep(0.1)
        @test calls[] == 2
        @test sprint(show, t) == "Facil.CancelToken(cancelled)"
        @test sprint(show, CancelToken()) == "Facil.CancelToken(active)"

        # a request Facil did not receive: one token, never set
        req = Facil.test_request("GET", "/")
        tok = cancel_token(req)
        @test tok === cancel_token(req)
        @test !iscancelled(tok) && isconnected(req)
        @test Facil.test_response(r -> string(iscancelled(cancel_token(r))), "GET", "/").body == "false"
    end

    @testset "disconnect mid-handler: $name, inline = $inline" for (name, scheme, flags, tls) in PROTOCOLS, inline in modes()
        withserver(app; tls, inline) do port, srv
            id = "gone-$scheme-$(join(flags))-$inline"
            url = "$scheme://127.0.0.1:$port/work?$id"
            run(ignorestatus(`curl -s -k $flags --max-time 0.5 $url`))
            left = time()
            @test wait_until(() -> recorded(id) !== nothing; timeout = 5 * SLOW)
            r = recorded(id)
            @test r !== nothing && r.cancelled && !r.connected && r.same
            @test r.after < 0.5 + 1.5 * SLOW
            @test time() - left < 1.5 * SLOW + 0.5
            @test wait_until(() -> r.cb[]; timeout = 3 * SLOW)
            @test no_leaks(srv)
            # the server still answers
            @test curl(flags..., "$scheme://127.0.0.1:$port/") == "ok"
        end
    end

    @testset "a request answered normally never cancels: $name, inline = $inline" for (name, scheme, flags, tls) in PROTOCOLS, inline in modes()
        empty!(KEPT)
        calls = CALLBACKS[]
        withserver(app; tls, inline) do port, srv
            base = "$scheme://127.0.0.1:$port"
            urls = ["$base/quick?$i" for i in 1:40]
            out = curl(flags..., urls...)
            @test out == "ok"^40
            @test curl(flags..., "-H", "Connection: close", "$base/quick") == "ok"
            @test occursin("all", curl(flags..., "$base/stream-done"))
            @test occursin("data: only", curl(flags..., "$base/sse-done"))
            @test no_leaks(srv)
        end
        sleep(0.6)
        @test length(KEPT) == 43
        @test !any(iscancelled, KEPT)
        @test CALLBACKS[] == calls
    end

    @testset "inline handlers" begin
        # a half-close is not a disconnect: HTTP/1.1 gets the interim reply, HTTP/1.0 is left alone
        for version in ("1.1", "1.0")
            seen = Channel{Bool}(1)
            watcher = function (req)
                ok = true
                t0 = time()
                while time() - t0 < 0.8
                    ok &= isconnected(req)
                    Libc.systemsleep(0.02)
                end
                put!(seen, ok && !iscancelled(cancel_token(req)))
                "body"
            end
            withserver(watcher; inline = true) do port, _
                s = connect(ip"127.0.0.1", port)
                write(s, "GET / HTTP/$version\r\nHost: x\r\n\r\n")
                closewrite(s)
                out = read_all(s)
                @test take!(seen)
                @test endswith(out, "\r\n\r\nbody")
                @test startswith(out, version == "1.1" ? "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200" : "HTTP/1.1 200")
                @test count("100 Continue", out) == (version == "1.1" ? 1 : 0)
            end
        end

        # a reset counts at once, also for HTTP/1.0
        withserver(app; inline = true) do port, srv
            n = CANCELLED[]
            s = connect(ip"127.0.0.1", port)
            write(s, "GET /poll HTTP/1.0\r\nHost: x\r\n\r\n")
            sleep(0.2)
            reset_close(s)
            @test wait_until(() -> CANCELLED[] == n + 1; timeout = 2 * SLOW)
            # waiting on a token would stop the reactor
            @test curl("http://127.0.0.1:$port/wait-inline") == "refused"
            @test no_leaks(srv)
        end
    end

    @testset "streams and event streams: $name" for (name, scheme, flags, tls) in PROTOCOLS
        TASKS || continue
        withserver(app; tls) do port, srv
            base = "$scheme://127.0.0.1:$port"
            for target in ("stream", "stream-lazy", "sse")
                id = "$target-$scheme-$(join(flags))"
                url = "$base/$target?$id"
                run(pipeline(ignorestatus(`curl -s -k -N $flags --max-time 0.5 $url`); stdout = devnull))
                @test wait_until(() -> recorded(id) !== nothing; timeout = 5 * SLOW)
                r = recorded(id)
                @test r !== nothing && r.cancelled && r.same
                @test r.after < 0.5 + 1.5 * SLOW
            end
            @test no_leaks(srv)
        end
    end

    @testset "HTTP/2: a reset stream cancels only its own token" begin
        TASKS || return
        withserver(app) do port, srv
            url = "http://127.0.0.1:$port"
            r = node_wait(Dict("url" => url, "requests" => [Dict("path" => "/work?h2-reset", "cancelAfterMs" => 300),
                                                             Dict("path" => "/quick?h2-stays"),
                                                             Dict("path" => "/quick?h2-later", "startMs" => 1200)]))
            @test r["results"][2]["status"] == 200 && r["results"][3]["status"] == 200
            @test wait_until(() -> recorded("h2-reset") !== nothing; timeout = 5 * SLOW)
            x = recorded("h2-reset")
            @test x.cancelled && !x.connected && x.after < 0.3 + 1.5 * SLOW

            # a dropped connection cancels every stream on it
            s0 = STARTED[]
            proc = node(Dict("url" => url, "requests" => [Dict("path" => "/work?h2-drop-$i") for i in 1:5]))
            @test wait_until(() -> STARTED[] == s0 + 5; timeout = 10 * SLOW)
            kill(proc, Base.SIGKILL)
            @test wait_until(() -> all(i -> recorded("h2-drop-$i") !== nothing, 1:5); timeout = 5 * SLOW)
            @test all(i -> (y = recorded("h2-drop-$i"); y !== nothing && y.cancelled && y.after < 6), 1:5)
            @test no_leaks(srv)
        end
    end

    @testset "closing the server cancels" begin
        TASKS || return
        p = free_port()
        srv = serve!(app, "127.0.0.1", p)
        n, s0 = CANCELLED[], STARTED[]
        client = @async curl("http://127.0.0.1:$p/hold")
        @test wait_until(() -> STARTED[] == s0 + 1)
        close(srv)
        @test wait_until(() -> CANCELLED[] == n + 1; timeout = 3 * SLOW)
        wait(srv); wait(client)
    end

    @testset "1,000 disconnects leave nothing behind" begin
        TASKS || return
        withserver(app) do port, srv
            n, calls = CANCELLED[], CALLBACKS[]
            for _ in 1:10
                drop_clients(port, "/hold", 100)
            end
            @test wait_until(() -> CANCELLED[] == n + 1000; timeout = 30 * SLOW)
            @test wait_until(() -> CALLBACKS[] == calls + 1000; timeout = 10 * SLOW)
            @test no_leaks(srv)
            @test curl("http://127.0.0.1:$port/") == "ok"

            # streams of HTTP/2 connections, reset by the client
            n = CANCELLED[]
            for _ in 1:2
                node_wait(Dict("url" => "http://127.0.0.1:$port",
                               "requests" => [Dict("path" => "/hold", "cancelAfterMs" => 200) for _ in 1:100]))
            end
            @test wait_until(() -> CANCELLED[] == n + 200; timeout = 30 * SLOW)
            @test no_leaks(srv)
        end
        # inline handlers, one at a time
        withserver(app; inline = true) do port, srv
            n = CANCELLED[]
            for _ in 1:200
                s0 = STARTED[]
                s = connect(ip"127.0.0.1", port)
                write(s, "GET /poll HTTP/1.1\r\nHost: x\r\n\r\n")
                wait_until(() -> STARTED[] > s0; timeout = 5)
                reset_close(s)
            end
            @test wait_until(() -> CANCELLED[] == n + 200; timeout = 30 * SLOW)
            @test no_leaks(srv)
            @test curl("http://127.0.0.1:$port/") == "ok"
        end
    end

    @testset "disconnects while the collector runs without pause" begin
        TASKS || return
        collections = Threads.Atomic{Int}(0)
        # Runs `f` while a task collects garbage back to back. On a shared CI
        # runner with few cores it leaves 5 ms between collections.
        gap = SLOW > 1 ? 0.005 : 0.0
        function collecting(f)
            stop = Threads.Atomic{Bool}(false)
            collector = Threads.@spawn while !stop[]
                GC.gc(Threads.atomic_add!(collections, 1) % 8 == 0)
                gap > 0 ? sleep(gap) : yield()
            end
            try
                f()
            finally
                stop[] = true
                wait(collector)
            end
        end
        function mixed(port)
            base = "http://127.0.0.1:$port"
            started = drop_clients(port, "/hold", 60)
            started &= drop_clients(port, "/stream-lazy?gc", 20)
            started &= drop_clients(port, "/sse?gc", 20)
            answered = curl(["$base/quick?$i" for i in 1:10]...) == "ok"^10
            node_wait(Dict("url" => base, "requests" => [Dict("path" => "/hold", "cancelAfterMs" => 100) for _ in 1:30]))
            (; started, answered)
        end
        function resets(port, count)
            for _ in 1:count
                s0 = STARTED[]
                s = connect(ip"127.0.0.1", port)
                write(s, "GET /poll HTTP/1.1\r\nHost: x\r\n\r\n")
                wait_until(() -> STARTED[] > s0; timeout = 5)
                reset_close(s)
            end
        end
        # each workload runs once before the collector starts, so nothing is compiled under it
        withserver(app) do port, srv
            n = CANCELLED[]
            @test mixed(port) == (started = true, answered = true)
            @test wait_until(() -> CANCELLED[] == n + 130; timeout = 30 * SLOW)
            rounds, all_cancelled, clean = collecting() do
                r = [mixed(port), mixed(port)]
                r, wait_until(() -> CANCELLED[] == n + 3 * 130; timeout = 60 * SLOW), no_leaks(srv)
            end
            @test all(x -> x.started, rounds)
            @test all(x -> x.answered, rounds)
            @test all_cancelled
            @test CANCELLED[] == n + 3 * 130
            @test clean
        end
        withserver(app; inline = true) do port, srv
            n = CANCELLED[]
            resets(port, 3)
            @test collecting(() -> (resets(port, 30); wait_until(() -> CANCELLED[] == n + 33; timeout = 30 * SLOW)))
            @test curl("http://127.0.0.1:$port/") == "ok"
        end
        @test collections[] > 10
    end
end

end # module
