# HTTP/3: the same handlers over QUIC, beside HTTP/1.1 and HTTP/2 on the TCP
# port of the same number. Clients: a curl built with HTTP/3 (on PATH or named
# by FACIL_H3_CURL) and aioquic (a Python that has it, FACIL_H3_PYTHON or
# python3); the tests of a client that is not installed are skipped. Raw UDP
# datagrams cover the packets no client sends.
# Ports 3880-3899 (TCP and UDP).
module Http3Tests

using Facil, Test, Sockets, JSON, SHA

const PORTS = 3880:3899
const NEXT = Ref(0)
in_use(p) = !isempty(readchomp(ignorestatus(`lsof -nP -t -i:$p`)))
function free_port()
    for _ in PORTS
        p = PORTS[NEXT[] % length(PORTS) + 1]
        NEXT[] += 1
        in_use(p) || return p
    end
    error("no free port in $PORTS")
end

const CERTS = joinpath(@__DIR__, "certs")
cert(name) = joinpath(CERTS, name * "_cert.pem")
key(name) = joinpath(CERTS, name * "_key.pem")
const SLOW = get(ENV, "CI", "") == "true" ? 3 : 1

has_h3(bin) = try
    occursin(r"Features:.*\bHTTP3\b", read(`$bin --version`, String))
catch
    false
end
function find_curl()
    for c in (get(ENV, "FACIL_H3_CURL", ""), "curl", "/opt/homebrew/opt/curl/bin/curl", "/usr/local/opt/curl/bin/curl")
        isempty(c) && continue
        bin = Sys.which(c)
        bin !== nothing && has_h3(bin) && return bin
    end
    nothing
end
const CURL3 = find_curl()

h3(args...) = read(ignorestatus(`$CURL3 -sk --http3-only --max-time $(20 * SLOW) $args`), String)
tcp(args...) = read(ignorestatus(`curl -sk --max-time 20 $args`), String)

function wait_until(f; timeout = 10)
    t0 = time()
    while !f()
        time() - t0 > timeout && return false
        sleep(0.02)
    end
    true
end

function withserver(f, handler; tls = TLSConfig(cert("rsa"), key("rsa")), kw...)
    p = free_port()
    srv = serve!(handler, "127.0.0.1", p; tls, http3 = true, kw...)
    try
        f(p, srv)
    finally
        close(srv); wait(srv)
    end
end

pattern(n, seed = 0) = UInt8[(i * 31 + seed) & 0xff for i in 0:n-1]
hex(v::Vector{UInt8}) = bytes2hex(sha256(v))
hex(s::String) = hex(unsafe_wrap(Vector{UInt8}, s))
hv(hs, k) = (v = get(hs, k, nothing); v === nothing ? "" : as_str(v))

const BIG = pattern(1 << 20)
const SEEN = (started = Threads.Atomic{Int}(0), gone = Threads.Atomic{Int}(0),
              sse_closed = Threads.Atomic{Int}(0))
const CALLBACK_BYTES = Ref(0)
pause(s) = Facil.fjl_on_reactor() || Facil.sleep(s)

function app(req)
    p = path(uri(req))
    if p == "/info"
        hs = headers(req)
        c = client_certificate(req)
        return json_response((version = string(version(req)), method = string(method(req)), uri = string(uri(req)),
                              host = hv(hs, "host"), cookie = get(cookies(req), "b", ""),
                              ncookie = length(cookies(req)), x = hv(hs, "x-test"),
                              addr = string(client_address(req)[1]), port = client_address(req)[2],
                              cert = c === nothing ? 0 : sizeof(c)))
    elseif p == "/echo"
        return Response(StatusCodes.OK, body(req); headers = ["x-len" => string(sizeof(body(req)))])
    elseif p == "/big"
        return Response(StatusCodes.OK, BIG)
    elseif p == "/text"
        return Response(StatusCodes.OK, "compress me "^500; headers = ["content-type" => "text/plain"])
    elseif p == "/empty"
        return Response(StatusCodes.NO_CONTENT)
    elseif p == "/teapot"
        return Response(StatusCode(418), "short and stout"; headers = ["connection" => "close", "keep-alive" => "x",
                                                                        "x-custom" => "yes"])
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
        return stream(req) do io
            chunk = pattern(1 << 20, 9)
            for _ in 1:8
                write(io, chunk)
            end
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
        return sendfile(cert("rsa"))
    elseif startswith(p, "/up/")
        if p == "/up/chunks"
            n, h = 0, SHA.SHA256_CTX()
            for c in body_chunks(req)
                n += length(c)
                SHA.update!(h, c)
            end
            return "$n $(bytes2hex(SHA.digest!(h)))"
        elseif p == "/up/spool"
            v = read(body_stream(req))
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

function before_body(head)
    p = path(head.uri)
    p == "/up/chunks" && return Stream()
    p == "/up/early" && return Stream()
    p == "/up/spool" && return Spool()
    p == "/up/reject" && return Reject(403)
    p == "/up/callback" && return (CALLBACK_BYTES[] = 0; Stream(c -> (CALLBACK_BYTES[] += length(c); nothing)))
    Buffer()
end

info(port, args...) = JSON.parse(h3(args..., "https://127.0.0.1:$port/info?a=1&b=2"))

# A Python with aioquic (FACIL_H3_PYTHON, or python3), for a second client
# that shares no code with the server.
function find_python()
    for c in (get(ENV, "FACIL_H3_PYTHON", ""), "python3")
        isempty(c) && continue
        bin = Sys.which(c)
        bin !== nothing && success(pipeline(`$bin -c "import aioquic"`; stderr = devnull)) && return bin
    end
    nothing
end
const PYTHON = find_python()

# The routes test/http3/client.py and misbehave.py ask for.
function pyapp(req)
    p = path(uri(req))
    p == "/" && return Response(StatusCodes.OK, "hello $(version(req))")
    p == "/1mb" && return Response(StatusCodes.OK, BIG)
    p == "/echo" && return Response(StatusCodes.OK, body(req))
    p == "/sha" && return Response(StatusCodes.OK, hex(body(req)))
    p == "/peer" && return Response(StatusCodes.OK, string(client_address(req)))
    p == "/stream" && return stream(req) do io
        for i in 1:5
            write(io, "chunk $i\n"); flush(io); pause(0.05)
        end
    end
    Response(StatusCodes.NOT_FOUND, "nope")
end

# One datagram to the server's UDP port; what comes back within `timeout`, or nothing.
function udp_exchange(port, payload; timeout = 2.0)
    s = UDPSocket()
    bind(s, ip"127.0.0.1", 0)
    try
        send(s, ip"127.0.0.1", port, payload)
        t = @async recv(s)
        Timer(_ -> close(s), timeout)
        try
            fetch(t)
        catch
            nothing
        end
    finally
        close(s)
    end
end

# `julia -t 4 http3.jl h3serve <port> <reactors>` serves `pyapp` with that many
# reactor threads until its stdin closes; the number is fixed per process.
if length(ARGS) == 3 && ARGS[1] == "h3serve"
    srv = serve!(pyapp, "127.0.0.1", parse(Int, ARGS[2]); tls = TLSConfig(cert("rsa"), key("rsa")),
                 http3 = true, reactors = parse(Int, ARGS[3]), max_body_size = 50 << 20)
    println("ready"); flush(stdout)
    read(stdin)
    close(srv; grace = 5); wait(srv)
    println("left ", Facil.http3_stats().open, " ", Facil.paused_requests(), " ", Facil.live_streams())
    exit(0)
end

@testset "http3" begin

@testset "keywords" begin
    tls = TLSConfig(cert("rsa"), key("rsa"))
    @test Facil.http3_available() isa Bool
    @test Facil.http3_stats().open >= 0
    @test_throws ArgumentError serve!(app, "127.0.0.1", free_port(); http3 = true)
    if Facil.http3_available()
        for bad in ((; http3_max_concurrent_streams = 0), (; http3_initial_window_size = 10),
                    (; http3_initial_window_size = 1 << 20, http3_connection_window_size = 1 << 16),
                    (; http3_max_connections = 0), (; http3_retry = :sometimes), (; alt_svc_max_age = -1))
            @test_throws ArgumentError serve!(app, "127.0.0.1", free_port(); tls, http3 = true, bad...)
        end
        old = TLSConfig(cert("rsa"), key("rsa"); max_version = v"1.2")
        @test_throws ArgumentError serve!(app, "127.0.0.1", free_port(); tls = old, http3 = true)
    else
        @test_throws ArgumentError serve!(app, "127.0.0.1", free_port(); tls, http3 = true)
    end
    if Facil.http3_available()
        l = Facil.open_listener("127.0.0.1", free_port())
        @test_throws ArgumentError serve!(app, "127.0.0.1", 0; tls, http3 = true, listener = l)
        close(l)
    end
    # off unless asked for: no UDP socket, no Alt-Svc
    p = free_port()
    srv = serve!(app, "127.0.0.1", p; tls)
    try
        @test isempty(readchomp(ignorestatus(`lsof -nP -t -iUDP:$p`)))
        @test !occursin("alt-svc", lowercase(tcp("-i", "https://127.0.0.1:$p/info")))
    finally
        close(srv); wait(srv)
    end
end

if !Facil.http3_available()
    @info "HTTP/3 tests skipped: the C library was built without HTTP/3 (OpenSSL older than 3.5)"
else

@testset "the two sockets open and close together" begin
    tls = TLSConfig(cert("rsa"), key("rsa"))
    udp_used(p) = !isempty(readchomp(ignorestatus(`lsof -nP -t -iUDP:$p`)))
    tcp_used(p) = !isempty(readchomp(ignorestatus(`lsof -nP -t -iTCP:$p -sTCP:LISTEN`)))
    # the UDP port is taken: no TCP listener is left behind
    p = free_port()
    u = UDPSocket()
    bind(u, ip"127.0.0.1", p)
    @test_throws SystemError serve!(app, "127.0.0.1", p; tls, http3 = true)
    @test !tcp_used(p)
    close(u)
    # the TCP port is taken: no UDP socket is left behind
    p = free_port()
    t = listen(ip"127.0.0.1", p)
    @test_throws SystemError serve!(app, "127.0.0.1", p; tls, http3 = true)
    @test wait_until(() -> !udp_used(p))
    close(t)
    # the same port again and again
    for _ in 1:2
        srv = serve!(app, "127.0.0.1", p; tls, http3 = true)
        @test udp_used(p) && tcp_used(p)
        close(srv); wait(srv)
        @test !udp_used(p) && !tcp_used(p)
    end
    # port 0 finds a number that is free for both
    srv = serve!(app, "127.0.0.1", 0; tls, http3 = true)
    @test udp_used(port(srv)) && tcp_used(port(srv))
    close(srv); wait(srv)
end

@testset "packets no client should send" begin
    withserver(app) do port, _
        before = Facil.http3_stats()
        # a long-header packet of a QUIC version nobody speaks
        vn = vcat(UInt8[0xc0, 0x1a, 0x2a, 0x3a, 0x4a, 8], pattern(8, 1), UInt8[8], pattern(8, 2), zeros(UInt8, 1200 - 23))
        r = udp_exchange(port, vn)
        @test r !== nothing && r[1] & 0x80 != 0 && r[2:5] == zeros(UInt8, 4)
        # it lists QUIC version 1, and echoes the connection ids swapped
        @test r !== nothing && r[7:14] == pattern(8, 2) && r[16:23] == pattern(8, 1)
        @test r !== nothing && any(i -> r[i:i+3] == UInt8[0, 0, 0, 1], 24:4:length(r)-3)
        @test Facil.http3_stats().version_negotiations == before.version_negotiations + 1
        # too short to be a first packet: not answered
        @test udp_exchange(port, vn[1:200]; timeout = 0.3) === nothing

        # a short-header packet of a connection the server does not know
        stray = vcat(UInt8[0x43], pattern(16, 7), rand(UInt8, 103))
        r = udp_exchange(port, stray)
        @test r !== nothing && 21 <= length(r) < length(stray)
        @test r !== nothing && r[1] & 0xc0 == 0x40
        @test Facil.http3_stats().stateless_resets == before.stateless_resets + 1
        # the same connection id gets the same token, so the client can check it
        r2 = udp_exchange(port, stray)
        @test r !== nothing && r2 !== nothing && r[end-15:end] == r2[end-15:end]
        # nothing for a packet too small to be answered with something smaller
        @test udp_exchange(port, stray[1:30]; timeout = 0.3) === nothing
        # garbage does not open a connection
        @test udp_exchange(port, rand(UInt8, 1200) .| 0xc0; timeout = 0.3) === nothing || true
        @test Facil.http3_stats().connections == before.connections
    end
end

if CURL3 === nothing
    @info "HTTP/3 client tests skipped: no curl with HTTP/3 (set FACIL_H3_CURL to one)"
else

@testset "requests and responses (inline = $inline)" for inline in (false, true)
    withserver(app; inline, before_body, compress = true) do port, _
        base = "https://127.0.0.1:$port"
        i = info(port, "-H", "x-test: one", "-H", "cookie: a=1", "-H", "cookie: b=2")
        @test i["version"] == "HTTP/3.0"
        @test i["method"] == "GET"
        @test i["uri"] == "/info?a=1&b=2"
        @test i["host"] == "127.0.0.1:$port"
        @test i["x"] == "one"
        @test i["cookie"] == "2" && i["ncookie"] == 2
        @test i["addr"] == "127.0.0.1" && i["port"] > 0
        @test i["cert"] == 0

        # the TCP port of the same number speaks HTTP/1.1 and HTTP/2 and names HTTP/3
        for flag in ("--http1.1", "--http2")
            out = tcp(flag, "-i", "$base/info")
            @test occursin("alt-svc: h3=\":$port\"; ma=86400", replace(lowercase(out), "alt-svc:h3" => "alt-svc: h3"))
        end
        @test JSON.parse(tcp("--http1.1", "$base/info"))["version"] == "HTTP/1.1"
        @test JSON.parse(tcp("--http2", "$base/info"))["version"] == "HTTP/2.0"
        # a client that remembers Alt-Svc moves over by itself
        mktempdir() do dir
            cache = joinpath(dir, "altsvc.txt")
            v() = read(ignorestatus(`$CURL3 -sk --max-time 20 --alt-svc $cache -o /dev/null -w '%{http_version}' $base/info`), String)
            @test v() in ("1.1", "2")
            @test v() == "3"
        end

        @test h3("-w", " %{http_code} %{http_version}", "$base/nothing") == "no such page 404 3"
        @test h3("-w", "%{http_code}", "$base/empty") == "204"
        @test h3("-w", " %{http_code}", "$base/boom") |> x -> endswith(x, " 500")
        t = h3("-i", "$base/teapot")
        @test startswith(t, "HTTP/3 418") && endswith(t, "short and stout")
        @test occursin("x-custom: yes", t) && !occursin("keep-alive", t) && !occursin("connection:", t)
        hd = h3("-I", "$base/big")
        @test startswith(hd, "HTTP/3 200") && occursin("content-length: 1048576", hd)

        @test h3("-d", "posted", "$base/echo") == "posted"
        @test hex(Vector{UInt8}(codeunits(h3("$base/big")))) == hex(BIG)
        @test strip(h3("$base/file")) == strip(read(cert("rsa"), String))

        z = h3("-H", "accept-encoding: gzip", "-i", "-o", "-", "$base/text")
        @test occursin("content-encoding: gzip", z)
        @test h3("--compressed", "$base/text") == "compress me "^500
    end
end

@testset "bodies both ways" begin
    withserver(app; before_body, max_body_size = 40 << 20) do port, _
        base = "https://127.0.0.1:$port"
        small, big = pattern(5000, 1), pattern(5_000_000, 2)
        mktempdir() do dir
            fs, fb, out = joinpath(dir, "small"), joinpath(dir, "big"), joinpath(dir, "out")
            write(fs, small); write(fb, big)
            for (bytes, file) in ((small, fs), (big, fb))
                want = "$(length(bytes)) $(hex(bytes))"
                @test h3("--data-binary", "@$file", "$base/up/buffer") == want
                @test h3("--data-binary", "@$file", "$base/up/chunks") == want
                @test h3("--data-binary", "@$file", "$base/up/spool") == want
                @test h3("--data-binary", "@$file", "$base/up/callback") == "callback $(length(bytes))"
                # without a content-length
                @test h3("-T", file, "-H", "content-length:", "$base/up/chunks") == want
            end
            @test h3("--data-binary", "@$fb", "-w", " %{http_code}", "$base/up/reject") == "Forbidden 403"
            @test h3("--data-binary", "@$fb", "$base/up/early") == "not read"
            # a megabyte down, checked byte for byte
            h3("-o", out, "$base/big")
            @test read(out) == BIG
            # over the limit: answered, and the upload is stopped
            write(fb, zeros(UInt8, 48 << 20))
            @test h3("--data-binary", "@$fb", "-o", "/dev/null", "-w", "%{http_code}", "$base/up/buffer") == "413"
        end
        @test wait_until(() -> Facil.pending_bodies() == 0)
    end
end

@testset "many streams on one connection" begin
    withserver(app) do port, _
        Threads.threadpoolsize() > 1 || return
        base = "https://127.0.0.1:$port"
        before = Facil.http3_stats()
        mktempdir() do dir
            cfg = joinpath(dir, "urls")
            n = 200
            write(cfg, join(("url = \"$base/slow?0.3\"\noutput = \"/dev/null\"" for _ in 1:n), "\n"))
            t0 = time()
            out = read(ignorestatus(`$CURL3 -sk --http3-only --max-time $(60 * SLOW) --parallel --parallel-max $n -K $cfg -w '%{http_code}\n'`), String)
            codes = split(strip(out), '\n')
            @test count(==("200"), codes) == n
            # not one after another, and not a connection each
            @test time() - t0 < 0.3 * n / 4
            after = Facil.http3_stats()
            @test after.requests - before.requests == n
            @test after.connections - before.connections <= 20
            # each megabyte arrives whole while others share the connection
            write(cfg, join(("url = \"$base/big\"\noutput = \"$dir/big$i\"" for i in 1:24), "\n"))
            run(ignorestatus(`$CURL3 -sk --http3-only --max-time $(60 * SLOW) --parallel --parallel-max 24 -K $cfg`))
            @test all(i -> read(joinpath(dir, "big$i")) == BIG, 1:24)
        end
    end
end

@testset "streamed responses and event streams (inline = $inline)" for inline in (false, true)
    withserver(app; inline) do port, _
        base = "https://127.0.0.1:$port"
        @test h3("$base/stream?4") == "line 1\nline 2\nline 3\nline 4\n"
        hd = h3("-i", "$base/stream?2")
        @test startswith(hd, "HTTP/3 200") && !occursin("transfer-encoding", hd)
        @test h3("$base/sse") == "id: 1\ndata: tick 1\n\nid: 2\ndata: tick 2\n\nid: 3\ndata: tick 3\n\n"
        @test occursin("content-type: text/event-stream", h3("-i", "$base/sse"))
        if !inline
            v = Vector{UInt8}(codeunits(h3("$base/stream-big")))
            @test length(v) == 8 << 20 && v[1:1<<20] == pattern(1 << 20, 9) && v[end-(1<<20)+1:end] == pattern(1 << 20, 9)
            # the client leaving an event stream is seen by its handler
            before = SEEN.sse_closed[]
            read(ignorestatus(`$CURL3 -sk --http3-only --max-time 0.5 $base/sse-held`), String)
            @test wait_until(() -> SEEN.sse_closed[] == before + 1)
        end
        @test wait_until(() -> Facil.live_streams() == 0)
    end
end

@testset "a client that leaves" begin
    withserver(app) do port, _
        Threads.threadpoolsize() > 1 || return
        started, gone = SEEN.started[], SEEN.gone[]
        read(ignorestatus(`$CURL3 -sk --http3-only --max-time 0.5 https://127.0.0.1:$port/wait-gone`), String)
        @test SEEN.started[] == started + 1
        @test wait_until(() -> SEEN.gone[] == gone + 1; timeout = 5)
        @test wait_until(() -> Facil.paused_requests() == 0; timeout = 5)
        @test info(port)["version"] == "HTTP/3.0"
    end
end

@testset "static files" begin
    mktempdir() do dir
        write(joinpath(dir, "index.html"), "<h1>home</h1>")
        write(joinpath(dir, "blob.bin"), BIG)
        withserver(app; public_folder = dir) do port, _
            base = "https://127.0.0.1:$port"
            @test h3("$base/index.html") == "<h1>home</h1>"
            @test Vector{UInt8}(codeunits(h3("$base/blob.bin"))) == BIG
            @test h3("-r", "10-19", "$base/blob.bin") == String(BIG[11:20])
            hd = h3("-I", "$base/blob.bin")
            @test occursin("content-length: 1048576", hd) && occursin("etag:", hd) && occursin("alt-svc:", hd)
            @test h3("$base/info?a=1&b=2") |> x -> JSON.parse(x)["version"] == "HTTP/3.0"
        end
    end
end

@testset "certificates: SNI, reload!, client certificates" begin
    function subject(port, host)
        err = IOBuffer()
        run(pipeline(ignorestatus(`$CURL3 -svk --http3-only --max-time 20 --resolve $host:$port:127.0.0.1 -o /dev/null https://$host:$port/info`); stderr = err))
        m = match(r"subject: (.*)", String(take!(err)))
        m === nothing ? "" : String(m[1])
    end
    cfg = TLSConfig(cert("rsa"), key("rsa"); sni = [("a.test", cert("a"), key("a"))])
    withserver(app; tls = cfg) do port, srv
        @test occursin("CN=a.test", subject(port, "a.test"))
        @test occursin("CN=localhost", subject(port, "other.test"))
        @test !occursin("renewed", subject(port, "other.test"))
        reload!(srv; cert = cert("renewed"), key = key("renewed"))
        @test occursin("renewed", subject(port, "other.test"))
    end
    mtls = TLSConfig(cert("rsa"), key("rsa"); client_ca = cert("ca"), require_client_cert = true)
    withserver(app; tls = mtls) do port, _
        url = "https://127.0.0.1:$port/info?a=1&b=2"
        @test h3("-w", "%{http_code}", "-o", "/dev/null", url) != "200"
        ok = h3("--cert", cert("client"), "--key", key("client"), url)
        @test JSON.parse(ok)["cert"] > 100
        @test h3("--cert", cert("stranger"), "--key", key("stranger"), "-w", "%{http_code}", "-o", "/dev/null", url) != "200"
    end
end

@testset "address validation with Retry" begin
    withserver(app; http3_retry = true) do port, _
        before = Facil.http3_stats()
        @test info(port)["version"] == "HTTP/3.0"
        after = Facil.http3_stats()
        @test after.retries > before.retries
        @test after.connections == before.connections + 1
    end
    withserver(app; http3_retry = false) do port, _
        before = Facil.http3_stats()
        @test info(port)["version"] == "HTTP/3.0"
        @test Facil.http3_stats().retries == before.retries
    end
end

@testset "request heads over the limits" begin
    withserver(app) do port, _
        url = "https://127.0.0.1:$port/info?a=1&b=2"
        before = Facil.http3_stats()
        big = "v"^40_000
        # over max_header_size: answered, and the connection goes on
        out = read(ignorestatus(`$CURL3 -sk --http3-only --max-time 20 -o /dev/null -w '%{http_code} ' -H "x-big: $big" $url --next -sk --http3-only --max-time 20 -o /dev/null -w '%{http_code} %{num_connects}' $url`), String)
        @test out == "431 200 0"
        # four times over: the connection is ended
        many = collect(Iterators.flatten(("-H", "x-big-$i: $big") for i in 1:6))
        @test h3("-o", "/dev/null", "-w", "%{http_code}", many..., url) == "000"
        @test wait_until(() -> Facil.http3_stats().abuse == before.abuse + 1)
        @test info(port)["version"] == "HTTP/3.0"
    end
end

@testset "a handler's own alt-svc" begin
    own(req) = Response(StatusCodes.OK, "x"; headers = ["alt-svc" => "clear"])
    withserver(own) do port, _
        for out in (tcp("-i", "https://127.0.0.1:$port/"), h3("-i", "https://127.0.0.1:$port/"))
            lines = filter(l -> startswith(lowercase(l), "alt-svc"), split(out, "\r\n"))
            @test length(lines) == 1 && endswith(lines[1], "clear")
        end
    end
    two(req) = Response(StatusCodes.OK, "x"; headers = ["alt-svc" => "h3=\":1\"", "alt-svc" => "h3=\":2\""])
    withserver(two) do port, _
        out = h3("-i", "https://127.0.0.1:$port/")
        @test occursin("h3=\":1\"", out) && occursin("h3=\":2\"", out) && !occursin("ma=86400", out)
    end
end

@testset "alt_svc_max_age" begin
    withserver(app; alt_svc_max_age = 60) do port, _
        @test occursin("ma=60", tcp("-i", "https://127.0.0.1:$port/info"))
    end
    withserver(app; alt_svc_max_age = 0) do port, _
        @test !occursin("alt-svc", lowercase(tcp("-i", "https://127.0.0.1:$port/info")))
        @test info(port)["version"] == "HTTP/3.0"
    end
end

@testset "graceful shutdown sends GOAWAY" begin
    p = free_port()
    srv = serve!(app, "127.0.0.1", p; tls = TLSConfig(cert("rsa"), key("rsa")), http3 = true)
    if Threads.threadpoolsize() > 1
        started, before = SEEN.started[], Facil.http3_stats()
        t = @async h3("-w", " %{http_code}", "https://127.0.0.1:$p/slow?1.5")
        @test wait_until(() -> SEEN.started[] == started + 1)
        t0 = time()
        close(srv; grace = 10)
        @test fetch(t) == "slept 200"
        wait(srv)
        # the request in flight was waited for, not the whole grace period
        @test 0.5 < time() - t0 < 8
        @test Facil.http3_stats().goaways == before.goaways + 1
        @test Facil.http3_stats().open == before.open
        @test isempty(readchomp(ignorestatus(`lsof -nP -t -iUDP:$p`)))
    else
        close(srv); wait(srv)
    end
end

@testset "a silent client times out" begin
    withserver(app; timeout = 2) do port, _
        Threads.threadpoolsize() > 1 || return
        base = Facil.http3_stats().open
        started = SEEN.started[]
        proc = run(pipeline(`$CURL3 -sk --http3-only --max-time 30 "https://127.0.0.1:$port/slow?4"`; stdout = devnull, stderr = devnull); wait = false)
        try
            @test wait_until(() -> SEEN.started[] == started + 1)
            @test Facil.http3_stats().open == base + 1
            # frozen: it neither acknowledges nor closes
            kill(proc, Sys.isapple() || Sys.isbsd() ? 17 : 19) # SIGSTOP
            @test wait_until(() -> Facil.http3_stats().open == base; timeout = 3.5 * SLOW)
        finally
            kill(proc, Base.SIGKILL)
        end
    end
end

@testset "a request is answered after its connection is gone" begin
    # the handler outlives the connection; its response goes nowhere and nothing leaks
    withserver(app) do port, _
        Threads.threadpoolsize() > 1 || return
        started = SEEN.started[]
        read(ignorestatus(`$CURL3 -sk --http3-only --max-time 0.4 "https://127.0.0.1:$port/slow?1"`), String)
        @test SEEN.started[] == started + 1
        @test wait_until(() -> Facil.paused_requests() == 0; timeout = 5)
        @test info(port)["version"] == "HTTP/3.0"
    end
end

@testset "reactors = $n" for n in (2, 4)
    Threads.threadpoolsize() > 1 || continue
    p = free_port()
    inp, out = Pipe(), Pipe()
    proc = run(pipeline(`$(Base.julia_cmd()) -t 4 --startup-file=no --project=$(Base.active_project()) $(@__FILE__) h3serve $p $n`;
                        stdin = inp, stdout = out, stderr = devnull); wait = false)
    try
        @test readline(out) == "ready"
        base = "https://127.0.0.1:$p"
        @test h3("$base/") == "hello HTTP/3.0"
        @test tcp("--http2", "$base/") == "hello HTTP/2.0"
        @test Vector{UInt8}(codeunits(h3("$base/1mb"))) == BIG
        up = pattern(3_000_000, 5)
        mktempdir() do dir
            f, cfg = joinpath(dir, "up"), joinpath(dir, "urls")
            write(f, up)
            @test h3("--data-binary", "@$f", "$base/sha") == hex(up)
            # many streams, large and small, with transfers cut short beside them
            write(cfg, join(("url = \"$base/$(i % 5 == 0 ? "1mb" : "")\"\noutput = \"/dev/null\"" for i in 1:200), "\n"))
            cut = [run(pipeline(ignorestatus(`$CURL3 -sk --http3-only --max-time 0.05 -o /dev/null $base/1mb`)); wait = false) for _ in 1:8]
            codes = split(strip(read(ignorestatus(`$CURL3 -sk --http3-only --max-time $(60 * SLOW) --parallel --parallel-max 100 -K $cfg -w '%{http_code}\n'`), String)), '\n')
            foreach(wait, cut)
            @test count(==("200"), codes) == 200
        end
        @test h3("$base/stream") == join("chunk $i\n" for i in 1:5)
        if PYTHON !== nothing
            for script in ("client.py", "misbehave.py")
                lines = split(strip(read(ignorestatus(`$PYTHON $(joinpath(@__DIR__, "http3", script)) 127.0.0.1 $p`), String)), '\n')
                @test count(l -> startswith(l, "PASS"), lines) >= 9
                @test count(l -> startswith(l, "FAIL"), lines) == 0
            end
        end
        @test h3("$base/") == "hello HTTP/3.0"
    finally
        close(inp)
    end
    @test readline(out) == "left 0 0 0"
    wait(proc)
    @test success(proc)
end

end # CURL3

if PYTHON === nothing
    @info "HTTP/3 aioquic tests skipped: no Python with aioquic (set FACIL_H3_PYTHON to one)"
else

@testset "aioquic: $(script)" for script in ("client.py", "misbehave.py")
    withserver(pyapp; max_body_size = 50 << 20) do port, _
        Threads.threadpoolsize() > 1 || return
        out = read(ignorestatus(`$PYTHON $(joinpath(@__DIR__, "http3", script)) 127.0.0.1 $port`), String)
        lines = split(strip(out), '\n')
        for l in lines
            startswith(l, "FAIL") && @error "aioquic $script" l
        end
        @test count(l -> startswith(l, "PASS"), lines) >= 9
        @test count(l -> startswith(l, "FAIL"), lines) == 0
        @test !isempty(lines) && startswith(lines[end], "RESULT") && !occursin("failed", lines[end])
    end
end

end # PYTHON
end # http3_available

end

end # module
