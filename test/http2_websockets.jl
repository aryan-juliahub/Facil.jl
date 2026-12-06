# WebSockets over HTTP/2 (RFC 8441): the extended CONNECT, one or many
# sockets on a connection beside ordinary requests, the handshake checks,
# closing from either side, flow control in both directions, pub/sub across
# both protocols, shutdown and the `http2_websockets` keyword.
# Clients: test/h2_client.jl (prior knowledge), test/http2/ws_client.mjs
# (Node's http2 module, plain and TLS) and Chrome when it is installed.
# Ports 3750-3769.
module Http2WebSocketTests

using Facil, Test, Sockets, JSON, SHA
isdefined(Main, :H2Client) || Main.include(joinpath(@__DIR__, "h2_client.jl"))
using Main.H2Client
const F = Facil

const PORTS = 3750:3769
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
const NODE_CLIENT = joinpath(@__DIR__, "http2", "ws_client.mjs")
const TLS = TLSConfig(joinpath(CERTS, "rsa_cert.pem"), joinpath(CERTS, "rsa_key.pem"))
const SLOW = get(ENV, "CI", "") == "true" ? 3 : 1

# The page opens the WebSocket only after it was itself loaded, so the browser already holds
# an HTTP/2 connection to the server and knows its settings.
const CHROME_PAGE = """
<!doctype html><meta charset="utf-8"><title>ws</title><script>
const out = {text: null, binary: 0, binaryOk: false, closeCode: 0, wasClean: false, error: false, extensions: ""};
const big = new Uint8Array(300000); for (let i = 0; i < big.length; i++) big[i] = (i * 31 + 7) & 255;
const ws = new WebSocket("wss://" + location.host + "/ws"); ws.binaryType = "arraybuffer";
ws.onopen = () => { out.extensions = ws.extensions; ws.send("hello from chrome"); };
ws.onerror = () => { out.error = true; };
ws.onmessage = (e) => {
  if (typeof e.data === "string") { out.text = e.data; ws.send(big); return; }
  const got = new Uint8Array(e.data); out.binary = got.length;
  out.binaryOk = got.length === big.length && got.every((v, i) => v === big[i]);
  ws.close(1000, "done");
};
ws.onclose = (e) => { out.closeCode = e.code; out.wasClean = e.wasClean;
  fetch("/report", {method: "POST", body: JSON.stringify(out)}); };
</script>
"""

const CHROME = let mac = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
    get(ENV, "CI", "") == "true" && get(ENV, "FACIL_TEST_CHROME", "") != "1" ? nothing :
    haskey(ENV, "FACIL_CHROME") ? ENV["FACIL_CHROME"] :
    isfile(mac) ? mac : something(Sys.which("google-chrome"), Sys.which("chromium"), Some(nothing))
end

function withserver(f, handler; kw...)
    p = free_port()
    srv = serve!(handler, "127.0.0.1", p; kw...)
    try
        f(p, srv)
    finally
        close(srv); wait(srv)
    end
end

waitfor(f, secs = 10) = timedwait(f, secs; pollint = 0.01) == :ok
with_timeout(f, secs = 20) = (t = Threads.@spawn f(); timedwait(() -> istaskdone(t), secs) == :ok ? fetch(t) : error("timed out"))

function node(url, sockets; kw...)
    spec = Dict{String,Any}("url" => url, "sockets" => sockets)
    for (k, v) in kw
        spec[string(k)] = v
    end
    out = read(ignorestatus(`node $NODE_CLIENT $(JSON.json(spec))`), String)
    isempty(strip(out)) && error("the Node client printed nothing")
    JSON.parse(out)
end

pattern(n, seed = 0) = UInt8[(i * 31 + seed) & 0xff for i in 0:n-1]
hex(v::Vector{UInt8}) = bytes2hex(sha256(v))

# ---- WebSocket frames ----

function frame(opcode, payload::AbstractVector{UInt8}; fin = true, mask = true)
    io = IOBuffer()
    write(io, UInt8((fin ? 0x80 : 0) | opcode))
    n = length(payload)
    m = mask ? 0x80 : 0x00
    if n < 126
        write(io, UInt8(m | n))
    elseif n < 65536
        write(io, UInt8(m | 126), hton(UInt16(n)))
    else
        write(io, UInt8(m | 127), hton(UInt64(n)))
    end
    if mask
        key = rand(UInt8, 4)
        write(io, key)
        out = Vector{UInt8}(undef, n)
        @inbounds for i in 1:n
            out[i] = payload[i] ⊻ key[(i-1)%4+1]
        end
        write(io, out)
    else
        write(io, payload)
    end
    take!(io)
end
send_text(s, text) = write(s, frame(0x1, Vector{UInt8}(codeunits(text))))
send_bin(s, bytes) = write(s, frame(0x2, bytes))
send_close(s, code) = write(s, frame(0x8, UInt8[(code >> 8) & 0xff, code & 0xff]))

function read_frame(s)
    b1, b2 = read(s, UInt8), read(s, UInt8)
    n = Int(b2 & 0x7f)
    n == 126 && (n = Int(ntoh(reinterpret(UInt16, read(s, 2))[1])))
    n == 127 && (n = Int(ntoh(reinterpret(UInt64, read(s, 8))[1])))
    (opcode = b1 & 0x0f, fin = b1 & 0x80 != 0, payload = read(s, n))
end
function read_message(s)
    f = read_frame(s)
    op, data = f.opcode, f.payload
    while !f.fin
        f = read_frame(s)
        append!(data, f.payload)
    end
    (opcode = op, payload = data)
end
text_of(s) = String(read_message(s).payload)
close_code(p) = length(p) >= 2 ? Int(p[1]) << 8 | p[2] : 0

# ---- the app: a Router whose WebSocket routes are written for GET ----

const EVENTS = Channel{Any}(Inf)
drain_events() = while isready(EVENTS)
    take!(EVENTS)
end
const SEEN = (requests = Threads.Atomic{Int}(0), slow_done = Threads.Atomic{Int}(0))
const BLOB = pattern(1 << 20, 5)

origin_of(req) = (o = get(headers(req), "origin", nothing); o === nothing ? "-" : String(as_str(o)))
describe(req) = string(version(req), " ", method(req), " ", path(uri(req)), " upgrade=", F.is_upgrade(req), " origin=", origin_of(req))

function make_app()
    app = Router()
    route!(app, "GET", "/info", req -> describe(req))
    route!(app, "GET", "/ws") do req
        F.is_upgrade(req) || return Response(StatusCodes.UPGRADE_REQUIRED, "WebSocket only")
        info = describe(req)
        websocket(req;
            on_open = ws -> put!(EVENTS, (:open, ws, info)),
            on_message = (ws, msg) -> begin
                if msg isa String && startswith(msg, "close:")
                    close(ws; code = parse(Int, msg[7:end]), reason = "asked")
                elseif msg == "info"
                    send(ws, info)
                elseif msg isa String && startswith(msg, "sub:")
                    subscribe(ws, msg[5:end])
                    send(ws, "subscribed")
                elseif msg isa String && startswith(msg, "blobs:")
                    for _ in 1:parse(Int, msg[7:end])
                        send(ws, BLOB)
                    end
                else
                    send(ws, msg)
                end
            end,
            on_close = ws -> put!(EVENTS, (:close, ws, info)),
            max_message_size = 8 << 20)
    end
    route!(app, "GET", "/rooms/:room::Int/ws", req -> websocket(req; on_open = ws -> send(ws, "room " * route_param(req, "room"))))
    route!(app, "GET", "/deflate", req -> websocket(req; deflate = true, on_message = (ws, msg) -> send(ws, msg)))
    route!(app, "GET", "/proto", req -> websocket(req; subprotocol = "chat", on_open = ws -> send(ws, "hi")))
    route!(app, "GET", "/small", req -> websocket(req; max_message_size = 1000, on_message = (ws, msg) -> send(ws, msg)))
    route!(app, "GET", "/ping1", req -> websocket(req; ping_interval = 1, on_message = (ws, msg) -> send(ws, msg)))
    route!(app, "GET", "/slow", req -> websocket(req; spawn = true, max_message_size = 8 << 20,
                                                on_message = (ws, msg) -> (Facil.sleep(0.02); Threads.atomic_add!(SEEN.slow_done, 1);
                                                                           send(ws, string(sizeof(msg))))))
    route!(app, "GET", "/denied", req -> Response(StatusCodes.FORBIDDEN, "not for you"))
    route!(app, "GET", "/origin") do req
        o = get(headers(req), "origin", nothing)
        o !== nothing && as_str(o) == "https://good.example" || return Response(StatusCodes.FORBIDDEN, "bad origin")
        websocket(req; on_open = ws -> send(ws, "welcome"))
    end
    use!(app, next -> req -> (Threads.atomic_add!(SEEN.requests, 1); next(req)))
    app
end

get_text(conn, path) = begin
    s = h2_request(conn, [":method" => "GET", ":scheme" => "http", ":path" => path, ":authority" => "127.0.0.1"]; end_stream = true)
    wait_closed(s)
    (s.status, String(read(s.inbuf)))
end

function run_all()
@testset "WebSockets over HTTP/2" begin

@testset "the extended CONNECT reaches a GET route (inline = $inline)" for inline in (true, false)
    withserver(make_app(); inline) do port, srv
        drain_events()
        before = F.http2_stats().websockets
        conn = h2_connect(port)
        @test conn.settings[8] == 1
        s = ws_connect(conn, "/ws"; origin = "https://app.example")
        @test s.status == 200
        @test !haskey(s.headers, "sec-websocket-accept") && !haskey(s.headers, "content-length")
        @test !haskey(s.headers, "upgrade") && !haskey(s.headers, "connection")
        ev = with_timeout(() -> take!(EVENTS))
        @test ev[1] == :open && isopen(ev[2])
        @test ev[3] == "HTTP/2.0 GET /ws upgrade=true origin=https://app.example"
        @test F.http2_stats().websockets == before + 1
        with_timeout() do
            send_text(s, "hello")
            @test text_of(s) == "hello"
            send_text(s, "info")
            @test text_of(s) == ev[3]
            for n in (0, 1, 125, 126, 65535, 65536, 300_000, 3_000_000)
                b = rand(UInt8, n)
                send_bin(s, b)
                m = read_message(s)
                @test m.opcode == 0x2 && m.payload == b
            end
            write(s, frame(0x1, Vector{UInt8}("frag"); fin = false), frame(0x0, Vector{UInt8}("ment")))
            @test text_of(s) == "fragment"
            write(s, frame(0x9, Vector{UInt8}("p1")))
            f = read_frame(s)
            @test f.opcode == 0xA && String(f.payload) == "p1"
            # ordinary requests go on beside it, on the same connection
            @test get_text(conn, "/info") == (200, "HTTP/2.0 GET /info upgrade=false origin=-")
            @test get_text(conn, "/ws") == (426, "WebSocket only")
            # the client closes: the code comes back and the stream ends cleanly
            send_close(s, 1000)
            f = read_frame(s)
            @test f.opcode == 0x8 && close_code(f.payload) == 1000
            @test wait_closed(s) && s.remote_end && something(s.rst, 0) == 0
        end
        ev = with_timeout(() -> take!(EVENTS))
        @test ev[1] == :close && !isopen(ev[2]) && send(ev[2], "late") == false
        # the connection outlives its WebSocket
        @test get_text(conn, "/info")[1] == 200 && conn.goaway === nothing
        # typed route parameters, a subprotocol, an origin check
        r = ws_connect(conn, "/rooms/42/ws")
        @test r.status == 200 && with_timeout(() -> text_of(r)) == "room 42"
        @test ws_connect(conn, "/rooms/x/ws").status == 404
        p = ws_connect(conn, "/proto"; subprotocol = "chat, superchat")
        @test p.status == 200 && p.headers["sec-websocket-protocol"] == "chat" && with_timeout(() -> text_of(p)) == "hi"
        @test ws_connect(conn, "/origin"; origin = "https://evil.example").status == 403
        o = ws_connect(conn, "/origin"; origin = "https://good.example")
        @test o.status == 200 && with_timeout(() -> text_of(o)) == "welcome"
        close(conn)
        @test waitfor(() -> F.open_websockets() == 0)
        @test waitfor(() -> F.connections(srv) == 0)
    end
end

@testset "handshakes that are refused" begin
    withserver(make_app(); inline = true) do port, srv
        conn = h2_connect(port)
        open_before = F.open_websockets()
        # a missing or wrong version, as for an HTTP/1.1 upgrade
        @test ws_connect(conn, "/ws"; version = nothing).status == 400
        @test ws_connect(conn, "/ws"; version = "8").status == 400
        # a handler that answers something else: its response, and the stream is over
        d = ws_connect(conn, "/denied")
        @test d.status == 403 && wait_closed(d) && String(read(d.inbuf)) == "not for you"
        @test ws_connect(conn, "/nope").status == 404
        # another protocol is not implemented
        x = ws_connect(conn, "/ws"; protocol = "connect-udp")
        @test x.status == 501 && wait_closed(x)
        # :protocol belongs to CONNECT only, and CONNECT with it needs a path
        g = ws_connect(conn, "/ws"; method = "GET")
        if MALFORMED_ENDS_CONNECTION
            @test wait_closed(g) && g.status == 0 && waitfor(() -> !isopen(conn)) && conn.goaway == (last = g.id, code = 1)
            @test waitfor(() -> F.open_websockets() == open_before)
            conn = h2_connect(port)
        else
            @test wait_closed(g) && g.rst == 1 && g.status == 0
        end
        # frames sent before the answer are not lost, and those to a refused socket are dropped
        early = h2_request(conn, [":method" => "CONNECT", ":protocol" => "websocket", ":scheme" => "http", ":path" => "/ws",
                                  ":authority" => "127.0.0.1", "sec-websocket-version" => "13"])
        send_text(early, "sent early")
        @test wait_head(early) && early.status == 200 && with_timeout(() -> text_of(early)) == "sent early"
        @test F.open_websockets() == open_before + 1
        @test get_text(conn, "/info")[1] == 200 && conn.goaway === nothing
        close(conn)
        @test waitfor(() -> F.open_websockets() == 0)
    end
end

@testset "many sockets on one connection, beside requests" begin
    withserver(make_app(); inline = true) do port, srv
        r = node("http://127.0.0.1:$port",
                 [Dict("path" => "/ws", "steps" => vcat([Dict("text" => "s$i m$k") for k in 1:50], [Dict("binary" => 70_000 + i, "seed" => i)],
                                                         [Dict("expect" => 51), Dict("close" => 1000)])) for i in 1:40];
                 requests = [Dict("path" => "/info", "atMs" => 10 * k) for k in 1:30])
        @test r["error"] === nothing && r["connectProtocol"] == true && r["goaway"] === nothing
        for (i, x) in enumerate(r["sockets"])
            @test x["status"] == 200 && x["error"] === nothing
            @test [m["text"] for m in x["messages"][1:50]] == ["s$i m$k" for k in 1:50]
            @test x["messages"][51]["sha"] == hex(pattern(70_000 + i, i))
            @test x["close"]["code"] == 1000 && x["ended"]
        end
        @test all(x -> x["status"] == 200 && startswith(x["text"], "HTTP/2.0 GET /info"), r["requests"])
        @test waitfor(() -> F.open_websockets() == 0)
        @test waitfor(() -> F.connections(srv) == 0)
    end
end

@testset "closing, limits and pings" begin
    withserver(make_app(); inline = true) do port, srv
        conn = h2_connect(port)
        with_timeout() do
            # the server closes with a code and a reason
            s = ws_connect(conn, "/ws")
            send_text(s, "close:4001")
            f = read_frame(s)
            @test f.opcode == 0x8 && close_code(f.payload) == 4001 && String(f.payload[3:end]) == "asked"
            send_close(s, 4001)
            @test wait_closed(s) && s.remote_end && something(s.rst, 0) == 0
            # a message over the limit, and text that is not UTF-8
            s = ws_connect(conn, "/small")
            send_bin(s, rand(UInt8, 900))
            @test length(read_message(s).payload) == 900
            send_bin(s, rand(UInt8, 1001))
            f = read_frame(s)
            @test f.opcode == 0x8 && close_code(f.payload) == 1009
            @test wait_closed(s)
            s = ws_connect(conn, "/ws")
            write(s, frame(0x1, UInt8[0xff, 0xfe]))
            f = read_frame(s)
            @test f.opcode == 0x8 && close_code(f.payload) == 1007
            # an unmasked frame is a protocol error
            s = ws_connect(conn, "/ws")
            write(s, frame(0x1, Vector{UInt8}("plain"); mask = false))
            f = read_frame(s)
            @test f.opcode == 0x8 && close_code(f.payload) == 1002
        end
        drain_events()
        # the client resets its stream: on_close runs, the connection stays
        s = ws_connect(conn, "/ws")
        ws = with_timeout(() -> take!(EVENTS))[2]
        reset!(s)
        ev = with_timeout(() -> take!(EVENTS))
        @test ev[1] == :close && ev[2] === ws && !isopen(ws)
        @test get_text(conn, "/info")[1] == 200
        # the client ends its side without a Close frame
        s = ws_connect(conn, "/ws")
        ws = with_timeout(() -> take!(EVENTS))[2]
        end_stream!(s)
        ev = with_timeout(() -> take!(EVENTS))
        @test ev[1] == :close && ev[2] === ws
        @test wait_closed(s) && s.remote_end
        # an idle socket is pinged inside the stream, and a pong keeps it open
        s = ws_connect(conn, "/ping1")
        last = time()
        gaps = Float64[]
        with_timeout() do
            while length(gaps) < 2
                f = read_frame(s)
                f.opcode == 0x9 || continue
                push!(gaps, time() - last)
                last = time()
                write(s, frame(0xA, f.payload))
            end
        end
        # The idle check runs once a second on whole seconds, as for a socket
        # of its own: a ping follows the last activity by more than 1 s and at
        # most 3 s, so two pings take between 2 and 6 s.
        @test all(g -> 0.95 <= g <= 3.5 * SLOW, gaps)
        send_text(s, "still open")
        @test with_timeout(() -> text_of(s)) == "still open"
        # without a pong the server gives up on the socket, not on the connection
        @test with_timeout(() -> (wait_closed(s; timeout = 8); true))
        @test s.remote_end || s.rst !== nothing
        @test get_text(conn, "/info")[1] == 200
        # the connection goes: every socket on it is closed
        drain_events()
        socks = [ws_connect(conn, "/ws") for _ in 1:5]
        opened = [with_timeout(() -> take!(EVENTS))[2] for _ in 1:5]
        close(conn)
        @test waitfor(() -> all(!isopen, opened))
        @test waitfor(() -> F.open_websockets() == 0)
        @test waitfor(() -> F.connections(srv) == 0)
    end
end

@testset "flow control holds the sender back, both ways" begin
    withserver(make_app(); inline = true, http2_initial_window_size = 256 * 1024) do port, srv
        drain_events()
        conn = h2_connect(port; settings = [4 => 1 << 20])
        s = ws_connect(conn, "/ws")
        ws = with_timeout(() -> take!(EVENTS))[2]
        # the client stops opening its window: what the server sends piles up in the socket's queue
        hold_window!(s)
        send_text(s, "blobs:24")
        @test waitfor(() -> F.pending_bytes(ws) > 8 << 20)
        @test waitfor(() -> s.received >= 1 << 20)
        got = s.received
        sleep(0.3)
        @test s.received == got && got <= (1 << 20) + 65536
        @test F.pending_bytes(ws) > 8 << 20
        release_window!(s)
        with_timeout(30) do
            @test all(read_message(s).payload == BLOB for _ in 1:24)
        end
        @test waitfor(() -> F.pending_bytes(ws) == 0)
        close(conn)

        # a slow handler: once 16 MiB wait for it, the client's uploads wait for the stream's window
        SEEN.slow_done[] = 0
        conn = h2_connect(port)
        s = ws_connect(conn, "/slow")
        big = pattern(1 << 20, 9)
        sender = Threads.@spawn for _ in 1:40
            send_bin(s, big)
        end
        sleep(0.25)
        @test !istaskdone(sender) && SEEN.slow_done[] < 20
        with_timeout(30) do
            @test [text_of(s) for _ in 1:40] == fill("1048576", 40)
        end
        wait(sender)
        close(conn)
        @test waitfor(() -> F.open_websockets() == 0)
    end
end

@testset "pub/sub reaches sockets on both protocols" begin
    withserver(make_app(); inline = true) do port, srv
        conn = h2_connect(port)
        two = [ws_connect(conn, "/ws") for _ in 1:10]
        one = [connect(ip"127.0.0.1", port) for _ in 1:5]
        for c in one
            write(c, "GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
                  "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")
            @test startswith(String(readuntil(c, "\r\n\r\n")), "HTTP/1.1 101")
        end
        with_timeout() do
            for c in vcat(two, one)
                send_text(c, "sub:news")
                @test text_of(c) == "subscribed"
            end
            for i in 1:50
                publish("news", "item $i")
            end
            for c in vcat(two, one)
                @test [text_of(c) for _ in 1:50] == ["item $i" for i in 1:50]
            end
        end
        foreach(close, one)
        close(conn)
        @test waitfor(() -> F.open_websockets() == 0)
    end
end

@testset "permessage-deflate and TLS, with Node" begin
    for (scheme, kw) in (("http", (;)), ("https", (; tls = TLS)))
        withserver(make_app(); inline = true, kw...) do port, srv
            text = repeat("compress me please ", 400)
            r = node("$scheme://127.0.0.1:$port",
                     [Dict("path" => "/deflate", "deflate" => true,
                           "steps" => [Dict("text" => text[1:4000]), Dict("binary" => 300_000, "seed" => 3), Dict("text" => "tiny", "compress" => false),
                                       Dict("expect" => 3), Dict("close" => 1001)]),
                      Dict("path" => "/ws", "deflate" => true, "steps" => [Dict("text" => "plain"), Dict("expect" => 1), Dict("close" => 1000)]),
                      Dict("path" => "/ws", "steps" => [Dict("ping" => "x"), Dict("fragments" => ["a", "b", "c"]), Dict("expect" => 1),
                                                         Dict("text" => "close:4999"), Dict("waitMs" => 300)])];
                     insecure = true)
            @test r["error"] === nothing && r["connectProtocol"] == true
            scheme == "https" && @test r["alpn"] == "h2"
            a, b, c = r["sockets"]
            @test a["status"] == 200 && a["deflate"] && occursin("permessage-deflate", a["headers"]["sec-websocket-extensions"])
            @test a["messages"][1]["text"] == text[1:4000] && a["messages"][1]["compressed"]
            @test a["messages"][2]["sha"] == hex(pattern(300_000, 3))
            @test a["messages"][3]["text"] == "tiny" && !a["messages"][3]["compressed"]
            @test a["close"]["code"] == 1001 && a["ended"]
            # a route that did not ask for deflate declines it
            @test b["status"] == 200 && !b["deflate"] && b["messages"][1]["text"] == "plain"
            @test c["pongs"] == 1 && c["messages"][1]["text"] == "abc" && c["close"]["code"] == 4999 && c["close"]["reason"] == "asked"
            @test waitfor(() -> F.open_websockets() == 0)
        end
    end
end

@testset "a task handler, and a server that shuts down" begin
    p = free_port()
    srv = serve!(make_app(), "127.0.0.1", p)
    drain_events()
    conn = h2_connect(p)
    socks = [ws_connect(conn, "/ws") for _ in 1:3]
    @test all(s -> s.status == 200, socks)
    with_timeout() do
        for (i, s) in enumerate(socks)
            send_text(s, "task $i")
            @test text_of(s) == "task $i"
        end
    end
    closer = Threads.@spawn (close(srv; grace = 5); wait(srv))
    with_timeout() do
        for s in socks
            # as over HTTP/1.1, a closing server does not wait for the client's Close
            f = read_frame(s)
            @test f.opcode == 0x8 && close_code(f.payload) == 1001
            @test wait_closed(s) && s.remote_end && something(s.rst, 0) == 0
        end
    end
    @test timedwait(() -> istaskdone(closer), 10) == :ok
    @test conn.goaway !== nothing && conn.goaway.code == 0
    @test waitfor(() -> F.open_websockets() == 0)
    close(conn)
end

@testset "http2_websockets = false" begin
    @test_throws TypeError serve!(make_app(), 0; http2_websockets = 1)
    withserver(make_app(); inline = true, http2_websockets = false) do port, srv
        conn = h2_connect(port)
        @test !haskey(conn.settings, 8)
        s = ws_connect(conn, "/ws")
        if MALFORMED_ENDS_CONNECTION
            @test wait_closed(s) && s.status == 0 && waitfor(() -> !isopen(conn)) && conn.goaway == (last = s.id, code = 1)
            conn = h2_connect(port)
        else
            @test wait_closed(s) && s.rst == 1 && s.status == 0
        end
        @test get_text(conn, "/info")[1] == 200
        close(conn)
        r = node("http://127.0.0.1:$port", [Dict("path" => "/ws", "steps" => [])])
        @test r["connectProtocol"] == false && r["sockets"][1]["status"] == 0
        # HTTP/1.1 upgrades are not affected
        c = connect(ip"127.0.0.1", port)
        write(c, "GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
              "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")
        @test startswith(String(readuntil(c, "\r\n\r\n")), "HTTP/1.1 101")
        close(c)
        @test waitfor(() -> F.open_websockets() == 0)
    end
end

@testset "Chrome opens its WebSocket on an HTTP/2 stream" begin
    if CHROME === nothing
        @info "Chrome not found (or CI): the browser test was skipped"
    else
        for h2ws in (true, false)
            seen = Channel{String}(Inf)
            reports = Channel{String}(Inf)
            app = Router()
            route!(app, "GET", "/", req -> Response(StatusCodes.OK, CHROME_PAGE; headers = ["content-type" => "text/html"]))
            route!(app, "GET", "/ws") do req
                F.is_upgrade(req) || return Response(StatusCodes.UPGRADE_REQUIRED, "WebSocket only")
                put!(seen, describe(req))
                websocket(req; deflate = true, on_message = (ws, msg) -> send(ws, msg))
            end
            route!(app, "POST", "/report", req -> (put!(reports, string(version(req), " ", body(req))); "ok"))
            withserver(app; tls = TLS, http2_websockets = h2ws) do port, srv
                before = F.http2_stats().websockets
                dir = mktempdir()
                proc = run(pipeline(`$CHROME --headless=new --disable-gpu --no-first-run --no-default-browser-check
                                     --ignore-certificate-errors --disable-quic --user-data-dir=$dir https://127.0.0.1:$port/`;
                                    stdout = devnull, stderr = devnull); wait = false)
                try
                    @test timedwait(() -> isready(reports), 60) == :ok
                    if isready(reports)
                        rep = take!(reports)
                        @test startswith(rep, "HTTP/2.0 ")
                        r = JSON.parse(rep[10:end])
                        @test r["text"] == "hello from chrome" && r["binary"] == 300_000 && r["binaryOk"]
                        @test r["closeCode"] == 1000 && r["wasClean"] && r["error"] == false
                        @test occursin("permessage-deflate", r["extensions"])
                        info = take!(seen)
                        if h2ws
                            @test startswith(info, "HTTP/2.0 GET /ws upgrade=true origin=https://127.0.0.1:$port")
                            @test F.http2_stats().websockets == before + 1
                        else
                            @test startswith(info, "HTTP/1.1 GET /ws upgrade=true origin=https://127.0.0.1:$port")
                            @test F.http2_stats().websockets == before
                        end
                        @info "Chrome" http2_websockets = h2ws request = info
                    end
                finally
                    kill(proc)
                    wait(proc)
                    rm(dir; recursive = true, force = true)
                end
                @test waitfor(() -> F.open_websockets() == 0)
            end
        end
    end
end

end
end

run_all()

end
