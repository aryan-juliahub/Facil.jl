# HTTP/2: the same handlers over h2 (TLS ALPN), prior knowledge and Upgrade: h2c;
# streams, uploads, flow control, shutdown, limits and the known attacks.
# Clients: curl, Node's http2 module (test/http2/client.mjs) and raw frames.
# Ports 3730-3749.
module Http2Tests

using Facil, Test, Sockets, JSON, SHA

const PORTS = 3730:3749
# nghttp2 1.67.0 to 1.68.1 (Julia 1.13.0 and 1.13.1) answer a malformed request with
# GOAWAY(PROTOCOL_ERROR) and end the connection; every other release resets the stream only.
const MALFORMED_ENDS_CONNECTION = 0x014300 <= (@ccall Facil.LIBFJL.fjl_h2_nghttp2_version()::Cint) < 0x014500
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

function withserver(f, handler; kw...)
    p = free_port()
    srv = serve!(handler, "127.0.0.1", p; kw...)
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

curl(args...) = read(ignorestatus(`curl -s --max-time 20 $args`), String)
h2(args...) = curl("--http2-prior-knowledge", args...)

# Runs the Node client; `requests` are named tuples or dicts.
function node(url, requests; kw...)
    spec = Dict{String,Any}("url" => url, "requests" => requests)
    for (k, v) in kw
        spec[string(k)] = v
    end
    out = read(ignorestatus(`node $CLIENT $(JSON.json(spec))`), String)
    isempty(strip(out)) && error("the Node client printed nothing")
    JSON.parse(out)
end

pattern(n, seed = 0) = UInt8[(i * 31 + seed) & 0xff for i in 0:n-1]
# What client.mjs uploads for {size, chunk}: every chunk restarts the pattern.
function upload_bytes(size, chunk)
    v = UInt8[]
    off = 0
    while off < size
        n = min(chunk, size - off)
        append!(v, pattern(n, off & 0xff))
        off += n
    end
    v
end
hex(v::Vector{UInt8}) = bytes2hex(sha256(v))
# SHA on Julia 1.10 takes quadratic time for a String; a Vector over the same bytes does not
hex(s::String) = hex(unsafe_wrap(Vector{UInt8}, s))

# ---- raw frames ----

const PREFACE = Vector{UInt8}("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
const DATA, HEADERS, PRIORITY, RST, SETTINGS, PING, GOAWAY, WINDOW, CONT = 0x0, 0x1, 0x2, 0x3, 0x4, 0x6, 0x7, 0x8, 0x9
u32(x) = UInt8[(x >> 24) & 0xff, (x >> 16) & 0xff, (x >> 8) & 0xff, x & 0xff]
frame(t, flags, sid, payload = UInt8[]) =
    vcat(u32(length(payload))[2:4], UInt8[t, flags], u32(sid), payload)
function hpack_len(n)
    n < 127 && return UInt8[n]
    out = UInt8[127]
    n -= 127
    while n >= 128
        push!(out, (n & 0x7f) | 0x80)
        n >>= 7
    end
    push!(out, n)
    out
end
lit(name, value) = vcat(0x00, hpack_len(sizeof(name)), codeunits(name), hpack_len(sizeof(value)), codeunits(value))
request_block(path = "/"; method = "GET", extra = ()) =
    vcat(lit(":method", method), lit(":scheme", "http"), lit(":path", path), lit(":authority", "raw.test"),
         (lit(k, v) for (k, v) in extra)...)

function raw_open(port)
    s = connect(ip"127.0.0.1", port)
    write(s, PREFACE, frame(SETTINGS, 0, 0))
    s
end

struct Frames
    list::Vector{Tuple{UInt8,UInt8,Int,Vector{UInt8}}}
    closed::Bool
end
of(f::Frames, t) = [x for x in f.list if x[1] == t]
goaway_code(f::Frames) = (g = of(f, GOAWAY); isempty(g) ? nothing : Int(ntoh(reinterpret(UInt32, g[end][4][5:8])[1])))
rst_codes(f::Frames) = [Int(ntoh(reinterpret(UInt32, x[4][1:4])[1])) for x in of(f, RST)]

# Reads frames until the server closes the connection or `timeout` passes.
function raw_read(s; timeout = 2.0)
    list = Tuple{UInt8,UInt8,Int,Vector{UInt8}}[]
    timed_out = Ref(false)
    t = Timer(_ -> (timed_out[] = true; close(s)), timeout)
    buf = UInt8[]
    try
        while true
            while length(buf) >= 9
                n = (Int(buf[1]) << 16) | (Int(buf[2]) << 8) | buf[3]
                length(buf) >= 9 + n || break
                sid = Int(ntoh(reinterpret(UInt32, buf[6:9])[1]) & 0x7fffffff)
                push!(list, (buf[4], buf[5], sid, buf[10:9+n]))
                deleteat!(buf, 1:9+n)
            end
            eof(s) && break
            append!(buf, readavailable(s))
        end
    catch
    finally
        close(t)
    end
    Frames(list, !timed_out[])
end

send_quietly(s, bytes) = try
    write(s, bytes)
catch
end

# ---- the app ----

const SEEN = (handled = Threads.Atomic{Int}(0), gone = Threads.Atomic{Int}(0), writes = Threads.Atomic{Int}(0),
              started = Threads.Atomic{Int}(0), sse_closed = Threads.Atomic{Int}(0), stream_gone = Threads.Atomic{Int}(0))
const BIG = String(pattern(3_000_000, 7))

hv(hs, k) = (v = get(hs, k, nothing); v === nothing ? "" : as_str(v))
pause(s) = Facil.fjl_on_reactor() || Facil.sleep(s)

function app(req)
    Threads.atomic_add!(SEEN.handled, 1)
    p = path(uri(req))
    if p == "/info"
        hs = headers(req)
        return json_response((version = string(version(req)), method = string(method(req)), uri = string(uri(req)),
                              host = hv(hs, "host"), cookie = get(cookies(req), "b", ""),
                              ncookie = length(cookies(req)), x = hv(hs, "x-test"),
                              upgrade = Facil.is_upgrade(req), addr = string(client_address(req)[1])))
    elseif p == "/echo"
        return Response(StatusCodes.OK, body(req); headers = ["x-len" => string(sizeof(body(req)))])
    elseif p == "/sha"
        return hex(body(req))
    elseif p == "/big"
        return Response(StatusCodes.OK, BIG)
    elseif p == "/bytes"
        return Response(StatusCodes.OK, pattern(200_000, 3))
    elseif p == "/empty"
        return Response(StatusCodes.NO_CONTENT)
    elseif p == "/teapot"
        return Response(StatusCode(418), "short and stout"; headers = ["connection" => "close", "keep-alive" => "x",
                                                                        "set-cookie" => "a=1", "x-custom" => "yes"])
    elseif p == "/cookies"
        res = Response(StatusCodes.OK, "ok")
        set_cookie!(res, "a", "1")
        set_cookie!(res, "b", "2")
        return res
    elseif p == "/hints"
        return Response(StatusCode(103))
    elseif p == "/boom"
        error("boom")
    elseif p == "/slow"
        Threads.atomic_add!(SEEN.started, 1)
        Facil.sleep(parse(Float64, something(query(uri(req)), "0.3")))
        return "slept"
    elseif p == "/wait-gone"
        Threads.atomic_add!(SEEN.started, 1)
        on_disconnect(() -> Threads.atomic_add!(SEEN.gone, 1), req)
        t0 = time()
        while isconnected(req) && time() - t0 < 8
            Facil.sleep(0.02)
        end
        return isconnected(req) ? "still here" : "gone"
    elseif p == "/stream"
        n = parse(Int, something(query(uri(req)), "5"))
        return stream(req; headers = ["content-type" => "text/plain"]) do io
            for i in 1:n
                println(io, "line ", i)
                flush(io)
                pause(0.03)
            end
        end
    elseif p == "/stream-big"
        return stream(req; high_water = 1 << 20) do io
            chunk = pattern(1 << 20, 9)
            try
                for _ in 1:48
                    write(io, chunk)
                    Threads.atomic_add!(SEEN.writes, 1)
                end
            catch e
                e isa Base.IOError || rethrow()
                Threads.atomic_add!(SEEN.stream_gone, 1)
            end
        end
    elseif p == "/stream-fail"
        return stream(req) do io
            write(io, "partial")
            flush(io)
            error("stream failed")
        end
    elseif p == "/sse"
        return sse(req) do s
            for i in 1:3
                write_event(s; data = "tick $i", id = i)
                Facil.sleep(0.03)
            end
        end
    elseif p == "/sse-held"
        return sse(req) do s
            write_event(s, "open")
            while isopen(s)
                Facil.sleep(0.02)
            end
            Threads.atomic_add!(SEEN.sse_closed, 1)
        end
    elseif p == "/file"
        return sendfile(joinpath(@__DIR__, "certs", "rsa_cert.pem"))
    elseif startswith(p, "/up/")
        if p == "/up/chunks"
            n, h = 0, SHA.SHA256_CTX()
            for c in body_chunks(req)
                n += length(c)
                SHA.update!(h, c)
            end
            return "$n $(bytes2hex(SHA.digest!(h)))"
        elseif p == "/up/slow"
            Facil.sleep(1.0)
            n = 0
            for c in body_chunks(req)
                n += length(c)
            end
            return string(n)
        elseif p == "/up/spool"
            io = body_stream(req)
            v = read(io)
            return "$(length(v)) $(hex(v))"
        elseif p == "/up/callback"
            return "callback $(CALLBACK_BYTES[])"
        elseif p == "/up/early"
            return "not read"
        end
        return "$(sizeof(body(req))) $(hex(body(req)))"
    end
    Response(StatusCodes.NOT_FOUND, "no such page")
end

const CALLBACK_BYTES = Ref(0)
function before_body(head)
    p = path(head.uri)
    p == "/up/chunks" && return Stream()
    p == "/up/slow" && return Stream()
    p == "/up/early" && return Stream()
    p == "/up/spool" && return Spool()
    p == "/up/reject" && return Reject(403)
    p == "/up/callback" && return (CALLBACK_BYTES[] = 0; Stream(c -> (CALLBACK_BYTES[] += length(c); nothing)))
    Buffer()
end

info(port, args...) = JSON.parse(h2(args..., "http://127.0.0.1:$port/info?a=1&b=2"))

@testset "http2" begin

@testset "requests and responses (inline = $inline)" for inline in (false, true)
    withserver(app; inline, before_body, compress = true) do port, _
        base = "http://127.0.0.1:$port"
        i = info(port, "-H", "x-test: one", "-H", "cookie: a=1", "-H", "cookie: b=2")
        @test i["version"] == "HTTP/2.0"
        @test i["method"] == "GET"
        @test i["uri"] == "/info?a=1&b=2"
        @test i["host"] == "127.0.0.1:$port"
        @test i["x"] == "one"
        @test i["cookie"] == "2" && i["ncookie"] == 2
        @test i["upgrade"] == false
        @test i["addr"] == "127.0.0.1"

        # the same port still speaks HTTP/1.1
        @test JSON.parse(curl("--http1.1", "$base/info"))["version"] == "HTTP/1.1"
        @test curl("--http1.1", "-w", "%{http_version}", "$base/empty") == "1.1"

        # Upgrade: h2c, and a request with a body that stays on HTTP/1.1
        @test curl("--http2", "-o", "/dev/null", "-w", "%{http_version} %{http_code}", "$base/info") == "2 200"
        @test JSON.parse(curl("--http2", "$base/info"))["version"] == "HTTP/2.0"
        @test curl("--http2", "-d", "abc", "-w", " %{http_version}", "$base/echo") == "abc 1.1"
        @test curl("--http2", "-I", "-o", "/dev/null", "-w", "%{http_version} %{http_code}", "$base/big") == "2 200"

        @test h2("-d", "hello body", "$base/echo") == "hello body"
        @test h2("-o", "/dev/null", "-w", "%{http_code} %{size_download}", "$base/big") == "200 3000000"
        @test hex(read(`curl -s --http2-prior-knowledge $base/big`)) == hex(BIG)
        @test hex(read(`curl -s --http2-prior-knowledge $base/bytes`)) == hex(pattern(200_000, 3))
        @test h2("-o", "/dev/null", "-w", "%{http_code} %{size_download}", "$base/empty") == "204 0"
        @test h2("-w", " %{http_code}", "$base/nope") == "no such page 404"
        @test h2("-w", " %{http_code}", "$base/boom") == "Internal Server Error 500"

        head = h2("-I", "$base/big")
        @test occursin("HTTP/2 200", head) && occursin("content-length: 3000000", head)

        # fields that describe an HTTP/1.1 connection are not sent
        t = h2("-i", "$base/teapot")
        @test occursin("HTTP/2 418", t) && endswith(t, "short and stout")
        @test occursin("x-custom: yes", t) && occursin("set-cookie: a=1", t)
        @test !occursin(r"^connection:"im, t) && !occursin(r"^keep-alive:"im, t) && !occursin("transfer-encoding", t)
        c = h2("-i", "$base/cookies")
        @test occursin("set-cookie: a=1", c) && occursin("set-cookie: b=2", c)

        # compression is chosen per request as on HTTP/1.1
        z = h2("-i", "-H", "accept-encoding: gzip", "-o", "/dev/null", "-D", "-", "$base/big")
        @test occursin("content-encoding: gzip", z)
        @test hex(read(`curl -s --compressed --http2-prior-knowledge $base/big`)) == hex(BIG)

        # a file, with the conditional request it supports
        pem = read(joinpath(CERTS, "rsa_cert.pem"), String)
        @test h2("$base/file") == pem
        etag = match(r"etag: (\S+)"i, h2("-I", "$base/file"))[1]
        @test h2("-o", "/dev/null", "-w", "%{http_code}", "-H", "if-none-match: $etag", "$base/file") == "304"
        @test h2("-H", "range: bytes=0-9", "$base/file") == pem[1:10]
    end
end

@testset "streams on one connection run together" begin
    withserver(app) do port, _
        url = "http://127.0.0.1:$port"
        Threads.threadpoolsize() > 1 || return
        r = node(url, [Dict("path" => "/slow?0.4") for _ in 1:100])
        @test r["error"] === nothing
        @test all(x -> x["status"] == 200 && x["text"] == "slept", r["results"])
        @test r["ms"] < 3000 * SLOW
        @test r["remoteSettings"]["maxConcurrentStreams"] == 100

        mixed = node(url, vcat([Dict("path" => "/big", "keepText" => false) for _ in 1:10],
                               [Dict("path" => "/echo", "method" => "POST", "body" => "body $i") for i in 1:20],
                               [Dict("path" => "/stream?3") for _ in 1:5]))
        res = mixed["results"]
        @test all(x -> x["sha"] == hex(BIG), res[1:10])
        @test [x["text"] for x in res[11:30]] == ["body $i" for i in 1:20]
        @test all(x -> x["text"] == "line 1\nline 2\nline 3\n", res[31:35])
    end
end

@testset "streamed responses and event streams (inline = $inline)" for inline in (false, true)
    withserver(app; inline) do port, _
        url = "http://127.0.0.1:$port"
        @test h2("$url/stream?4") == "line 1\nline 2\nline 3\nline 4\n"
        @test occursin("HTTP/2 200", h2("-I", "$url/stream"))
        @test h2("$url/sse") == "id: 1\ndata: tick 1\n\nid: 2\ndata: tick 2\n\nid: 3\ndata: tick 3\n\n"
        @test occursin("content-type: text/event-stream", h2("-i", "$url/sse"))

        r = node(url, [Dict("path" => "/stream?4")])["results"][1]
        @test r["status"] == 200 && !haskey(r["headers"], "transfer-encoding")
        inline || @test length(r["chunks"]) >= 3

        # a body that fails half-way resets its stream; the connection lives on
        f = node(url, [Dict("path" => "/stream-fail"), Dict("path" => "/echo", "method" => "POST", "body" => "after", "startMs" => 300)])
        @test f["results"][1]["rst"] != 0
        @test f["results"][2]["text"] == "after"

        # the client leaving an event stream is seen by its handler
        before = SEEN.sse_closed[]
        g = node(url, [Dict("path" => "/sse-held", "cancelAfterMs" => 200), Dict("path" => "/info", "startMs" => 500)])
        @test g["results"][2]["status"] == 200
        @test wait_until(() -> SEEN.sse_closed[] == before + 1)
        @test wait_until(() -> Facil.live_streams() == 0)
    end
end

@testset "a slow reader holds its handler back" begin
    withserver(app) do port, _
        Threads.threadpoolsize() > 1 || return
        SEEN.writes[] = 0
        seen_early = Ref(-1)
        t = @async (sleep(1.0); seen_early[] = SEEN.writes[])
        r = node("http://127.0.0.1:$port", [Dict("path" => "/stream-big", "readPauseMs" => 2000, "keepText" => false)];
                 settings = Dict("initialWindowSize" => 65535))
        wait(t)
        x = r["results"][1]
        @test x["len"] == 48 << 20
        @test x["sha"] == hex(repeat(pattern(1 << 20, 9), 48))
        # one second in, the client had stopped reading: most writes were still to come
        @test 0 <= seen_early[] < 24
        @test wait_until(() -> Facil.live_streams() == 0)

        # a reader that goes away ends the handler's writes
        gone = SEEN.stream_gone[]
        node("http://127.0.0.1:$port", [Dict("path" => "/stream-big", "readPauseMs" => 3000, "cancelAfterMs" => 300, "keepText" => false)];
             settings = Dict("initialWindowSize" => 65535))
        @test wait_until(() -> SEEN.stream_gone[] == gone + 1)
        @test wait_until(() -> Facil.live_streams() == 0)
    end
end

@testset "request bodies (inline = $inline)" for inline in (false, true)
    withserver(app; inline, before_body, max_body_size = 40 << 20) do port, _
        url = "http://127.0.0.1:$port"
        small, big = pattern(5000, 1), pattern(9 << 20, 2)
        mktempdir() do dir
            fs, fb = joinpath(dir, "small"), joinpath(dir, "big")
            write(fs, small); write(fb, big)
            for (name, bytes, file) in (("small", small, fs), ("big", big, fb))
                want = "$(length(bytes)) $(hex(bytes))"
                @test h2("--data-binary", "@$file", "$url/up/buffer") == want
                @test h2("--data-binary", "@$file", "$url/up/chunks") == want
                @test h2("--data-binary", "@$file", "$url/up/spool") == want
                @test h2("--data-binary", "@$file", "$url/up/callback") == "callback $(length(bytes))"
                # without a content-length
                @test h2("-T", file, "-H", "content-length:", "$url/up/buffer") == want
                @test h2("-T", file, "-H", "content-length:", "$url/up/chunks") == want
            end
            @test h2("--data-binary", "@$fb", "-w", " %{http_code}", "$url/up/reject") == "Forbidden 403"
        end
        # several uploads at once, each with its own bytes
        r = node(url, [Dict("path" => "/up/$(isodd(i) ? "chunks" : "buffer")", "method" => "POST",
                            "upload" => Dict("size" => 300_000 + 1000i, "chunk" => 7000 + i)) for i in 1:16])
        for (i, x) in enumerate(r["results"])
            v = upload_bytes(300_000 + 1000i, 7000 + i)
            @test x["text"] == "$(length(v)) $(hex(v))"
        end
        # over the limit: answered, the upload is stopped, the connection stays
        over = node(url, [Dict("path" => "/up/buffer", "method" => "POST", "upload" => Dict("size" => 64 << 20, "chunk" => 65536)),
                          Dict("path" => "/up/buffer", "method" => "POST", "headers" => Dict("content-length" => string(64 << 20)),
                               "upload" => Dict("size" => 64 << 20, "chunk" => 65536)),
                          Dict("path" => "/up/reject", "method" => "POST", "upload" => Dict("size" => 64 << 20, "chunk" => 65536)),
                          Dict("path" => "/info", "startMs" => 1500)])
        @test [x["status"] for x in over["results"]] == [413, 413, 403, 200]
        @test all(x -> x["sent"] < 64 << 20, over["results"][1:3])
        @test wait_until(() -> Facil.pending_bodies() == 0)
        # a handler that answers without reading its streamed body
        e = node(url, [Dict("path" => "/up/early", "method" => "POST", "upload" => Dict("size" => 8 << 20, "chunk" => 65536, "everyMs" => 5)),
                       Dict("path" => "/info", "startMs" => 800)])
        @test e["results"][1]["text"] == "not read"
        @test e["results"][2]["status"] == 200
        @test wait_until(() -> Facil.pending_bodies() == 0)
    end
end

@testset "an upload waits for the handler that reads it" begin
    withserver(app; before_body, max_body_size = 200 << 20) do port, _
        Threads.threadpoolsize() > 1 || return
        r = node("http://127.0.0.1:$port", [Dict("path" => "/up/slow", "method" => "POST",
                                                  "upload" => Dict("size" => 96 << 20, "chunk" => 1 << 20))])
        x = r["results"][1]
        @test x["text"] == string(96 << 20)
        # the handler sleeps for a second first: the windows let only a part through
        early = [n for (ms, n) in x["sentAt"] if ms < 700]
        @test !isempty(early) && maximum(early) < 48 << 20
    end
end

@testset "a client that resets its stream" begin
    withserver(app) do port, _
        Threads.threadpoolsize() > 1 || return
        url = "http://127.0.0.1:$port"
        gone = SEEN.gone[]
        r = node(url, [Dict("path" => "/wait-gone", "cancelAfterMs" => 300), Dict("path" => "/info", "startMs" => 1500)])
        @test r["results"][2]["status"] == 200
        @test wait_until(() -> SEEN.gone[] == gone + 1)
        @test wait_until(() -> Facil.paused_requests() == 0)
        # and one that stays is not reported gone
        @test h2("$url/slow?0.5") == "slept"
    end
end

@testset "TLS: ALPN picks the protocol" begin
    cfg = TLSConfig(joinpath(CERTS, "rsa_cert.pem"), joinpath(CERTS, "rsa_key.pem"))
    withserver(app; tls = cfg, before_body) do port, _
        url = "https://127.0.0.1:$port"
        @test curl("-k", "--http2", "-o", "/dev/null", "-w", "%{http_version}", "$url/info") == "2"
        @test curl("-k", "--http1.1", "-o", "/dev/null", "-w", "%{http_version}", "$url/info") == "1.1"
        @test JSON.parse(curl("-k", "--http2", "$url/info"))["version"] == "HTTP/2.0"
        @test JSON.parse(curl("-k", "--http1.1", "$url/info"))["version"] == "HTTP/1.1"
        @test hex(read(`curl -sk --http2 $url/big`)) == hex(BIG)
        @test curl("-k", "--http2", "$url/stream?3") == "line 1\nline 2\nline 3\n"
        @test curl("-k", "--http2", "$url/sse") == "id: 1\ndata: tick 1\n\nid: 2\ndata: tick 2\n\nid: 3\ndata: tick 3\n\n"
        r = node(url, vcat([Dict("path" => "/slow?0.2") for _ in 1:30],
                           [Dict("path" => "/up/chunks", "method" => "POST", "upload" => Dict("size" => 2_000_000, "chunk" => 50_000))]);
                 insecure = true)
        @test r["alpn"] == "h2"
        @test all(x -> x["text"] == "slept", r["results"][1:30])
        v = upload_bytes(2_000_000, 50_000)
        @test r["results"][31]["text"] == "$(length(v)) $(hex(v))"
    end
    withserver(app; tls = cfg, http2 = false) do port, _
        @test curl("-k", "--http2", "-o", "/dev/null", "-w", "%{http_version}", "https://127.0.0.1:$port/info") == "1.1"
    end
end

@testset "http2 = false" begin
    withserver(app; http2 = false) do port, _
        url = "http://127.0.0.1:$port"
        @test curl("--http2", "-o", "/dev/null", "-w", "%{http_version} %{http_code}", "$url/info") == "1.1 200"
        @test success(`curl -s --max-time 5 $url/info`)
        @test !success(`curl -s --max-time 5 --http2-prior-knowledge $url/info`)
    end
end

@testset "keywords" begin
    @test_throws ArgumentError serve!(app, 0; http2_max_frame_size = 100)
    @test_throws ArgumentError serve!(app, 0; http2_max_concurrent_streams = 0)
    @test_throws ArgumentError serve!(app, 0; http2_initial_window_size = 0)
    @test_throws ArgumentError serve!(app, 0; http2_connection_window_size = 10)
    withserver(app; http2_max_concurrent_streams = 7, http2_max_frame_size = 32768, http2_initial_window_size = 100_000,
               max_header_size = 4096) do port, _
        r = node("http://127.0.0.1:$port", [Dict("path" => "/info")])
        s = r["remoteSettings"]
        @test s["maxConcurrentStreams"] == 7
        @test s["maxFrameSize"] == 32768
        @test s["initialWindowSize"] == 100_000
        @test s["maxHeaderListSize"] == 4096
        # once it knows the limit the client queues what is over it, and all are served
        many = node("http://127.0.0.1:$port", [Dict("path" => "/slow?0.05", "startMs" => 300) for _ in 1:30])
        @test all(x -> x["text"] == "slept", many["results"])
    end
end

@testset "graceful shutdown sends GOAWAY" begin
    p = free_port()
    srv = serve!(app, "127.0.0.1", p)
    Threads.threadpoolsize() > 1 || (close(srv); wait(srv); return)
    started = SEEN.started[]
    t = @async node("http://127.0.0.1:$p", [Dict("path" => "/slow?1.5")]; holdMs = 1500)
    @test wait_until(() -> SEEN.started[] == started + 1)
    close(srv; grace = 10)
    r = fetch(t)
    wait(srv)
    @test r["results"][1]["text"] == "slept"
    @test r["goaway"] !== nothing && r["goaway"]["code"] == 0
    @test r["goaway"]["at"] < r["results"][1]["ms"]
end

@testset "idle connections and odd requests" begin
    withserver(app; timeout = 1) do port, _
        url = "http://127.0.0.1:$port"
        # nothing in progress for `timeout` seconds: GOAWAY, then closed
        s = raw_open(port)
        write(s, frame(HEADERS, 0x5, 1, request_block("/echo")))
        f = raw_read(s; timeout = 8.0)
        @test f.closed && goaway_code(f) == 0
        # an open event stream with nothing to say keeps its connection
        r = node(url, [Dict("path" => "/sse-held", "cancelAfterMs" => 3500)])
        @test r["goaway"] === nothing && r["error"] === nothing
        @test r["results"][1]["status"] == 200 && r["results"][1]["ms"] >= 3400
        # so does a handler that takes longer than the timeout
        Threads.threadpoolsize() > 1 && @test h2("$url/slow?2.5") == "slept"

        # no host at all, and a host header that contradicts :authority
        block = vcat(lit(":method", "GET"), lit(":scheme", "http"), lit(":path", "/info"))
        s = raw_open(port)
        hosts = vcat(frame(HEADERS, 0x5, 3, request_block("/info"; extra = [("host", "other.test")])),
                     frame(HEADERS, 0x5, 5, request_block("/info"; extra = [("host", "RAW.test")])))
        if MALFORMED_ENDS_CONNECTION
            write(s, frame(HEADERS, 0x5, 1, block))
            f = raw_read(s; timeout = 5.0)
            @test f.closed && goaway_code(f) == 1 && isempty(of(f, HEADERS))
            s = raw_open(port)
            write(s, hosts)
            f = raw_read(s; timeout = 0.7)
            @test isempty(of(f, RST))
        else
            write(s, frame(HEADERS, 0x5, 1, block), hosts)
            f = raw_read(s; timeout = 0.7)
            @test [(x[3], Int(x[4][4])) for x in of(f, RST)] == [(1, 1)]
        end
        heads = Dict(x[3] => x[4][1] for x in of(f, HEADERS))
        @test heads == Dict(3 => 0x8c, 5 => 0x88)
        @test !f.closed
        # a final status below 200 cannot be sent
        @test h2("-o", "/dev/null", "-w", "%{http_code}", "$url/hints") == "500"
        @test Facil.http2_stats().open >= 0
    end
end

@testset "limits and abuse" begin
    withserver(app; inline = true, max_header_size = 8192, max_pending_output = 1 << 20) do port, srv
        url = "http://127.0.0.1:$port"
        alive() = h2("$url/echo", "-d", "ok") == "ok"

        # a head over max_header_size gets 431 and the connection stays
        r = node(url, [Dict("path" => "/info", "headers" => Dict("x-big-$i" => "v"^100 for i in 1:100)),
                       Dict("path" => "/info", "startMs" => 300)])
        @test [x["status"] for x in r["results"]] == [431, 200]
        @test r["goaway"] === nothing

        # rapid reset: streams opened and reset at once never reach the handler
        handled, before = SEEN.handled[], Facil.http2_stats()
        s = raw_open(port)
        block = request_block("/info")
        for chunk in Iterators.partition(1:2:6001, 100)
            send_quietly(s, reduce(vcat, [vcat(frame(HEADERS, 0x5, sid, block), frame(RST, 0, sid, u32(8))) for sid in chunk]))
        end
        f = raw_read(s; timeout = 5.0)
        @test f.closed && goaway_code(f) == 11
        @test SEEN.handled[] - handled < 300
        @test Facil.http2_stats().abuse == before.abuse + 1
        @test alive()

        # CONTINUATION flood
        s = raw_open(port)
        send_quietly(s, vcat(frame(HEADERS, 0x1, 1, request_block("/info")), reduce(vcat, [frame(CONT, 0, 1, lit("x-$i", "y")) for i in 1:200])))
        f = raw_read(s; timeout = 5.0)
        @test f.closed && goaway_code(f) == 11

        # PING and SETTINGS floods
        for flood in (frame(PING, 0, 0, zeros(UInt8, 8)), frame(SETTINGS, 0, 0), frame(PRIORITY, 0, 1, UInt8[0, 0, 0, 3, 16]),
                      frame(0x20, 0, 0, UInt8[1, 2, 3]))
            s = raw_open(port)
            send_quietly(s, repeat(flood, 5000))
            f = raw_read(s; timeout = 5.0)
            @test f.closed && goaway_code(f) == 11
        end

        # empty DATA frames on an open stream
        s = raw_open(port)
        send_quietly(s, vcat(frame(HEADERS, 0x4, 1, request_block("/echo"; method = "POST")), repeat(frame(DATA, 0, 1), 5000)))
        f = raw_read(s; timeout = 5.0)
        @test f.closed && goaway_code(f) == 11

        # HPACK bomb: one stored field, referenced over and over
        s = raw_open(port)
        stored = vcat(0x40, hpack_len(5), codeunits("x-big"), hpack_len(3000), fill(UInt8('a'), 3000))
        send_quietly(s, frame(HEADERS, 0x5, 1, vcat(request_block("/info"), stored, fill(0xbe, 12_000))))
        f = raw_read(s; timeout = 5.0)
        @test f.closed && goaway_code(f) == 11
        @test alive()

        # a client that asks for much and reads nothing is dropped
        s = raw_open(port)
        write(s, frame(SETTINGS, 0, 0, vcat(UInt8[0, 4], u32(0))))
        write(s, reduce(vcat, [frame(HEADERS, 0x5, sid, request_block("/big")) for sid in 1:2:39]))
        @test raw_read(s; timeout = 15.0).closed
        @test alive()
        @test wait_until(() -> Facil.connections(srv) == 0; timeout = 5)
    end
end

end

end
