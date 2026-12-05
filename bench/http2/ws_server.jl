# WebSocket echo for bench/http2/ws_run.py, over HTTP/1.1 and HTTP/2.
# usage: julia -t N ws_server.jl <port> <spawn: true|false>
using Facil

const SPAWN = parse(Bool, ARGS[2])

function app(req)
    Facil.is_upgrade(req) || return Response(StatusCodes.OK, "ok")
    websocket(req; spawn = SPAWN, max_message_size = 1 << 20, on_message = (ws, msg) -> send(ws, msg))
end

serve!(app, "127.0.0.1", parse(Int, ARGS[1]); inline = true, http2_max_concurrent_streams = 1000)
println("ready")
wait(Condition())
