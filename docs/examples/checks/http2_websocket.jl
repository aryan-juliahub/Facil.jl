@test curl("--http2-prior-knowledge", "http://127.0.0.1:$(ex.port)/") == "you spoke HTTP/2.0\n"
c = ws_connect(ex, "/chat")
@test ws_recv(c) == "connected over HTTP/1.1"
ws_send(c, "hello")
@test ws_recv(c) == "hello"
ws_close(c)
r = http(ex, "GET", "/chat")
@test r.status == 426
node = Sys.which("node")
if node !== nothing
    client = joinpath(@__DIR__, "..", "..", "..", "test", "http2", "ws_client.mjs")
    spec = """{"url":"http://127.0.0.1:$(ex.port)","sockets":[{"path":"/chat","steps":[{"expect":1},{"text":"hi"},{"expect":1},{"close":1000}]}]}"""
    out = read(`$node $client $spec`, String)
    @test occursin("\"connectProtocol\":true", out)
    @test occursin("\"text\":\"connected over HTTP/2.0\"", out)
    @test occursin("\"text\":\"hi\"", out)
    @test occursin("\"code\":1000", out)
else
    @info "http2_websocket: node not found; the HTTP/2 WebSocket client was not run"
end
@test wait_until(() -> Facil.open_websockets() == 0)
