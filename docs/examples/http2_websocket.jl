using Facil

# One route serves both kinds of WebSocket request: the HTTP/1.1 upgrade and
# the HTTP/2 stream a browser uses once it has an HTTP/2 connection.
app = Router()
route!(app, "GET", "/") do req
    "you spoke $(version(req))\n"
end
route!(app, "GET", "/chat") do req
    Facil.is_upgrade(req) || return Response(StatusCodes.UPGRADE_REQUIRED, "WebSocket only")
    via = string(version(req))
    websocket(req;
              on_open = ws -> send(ws, "connected over $via"),
              on_message = (ws, msg) -> send(ws, msg))
end

serve(app, "127.0.0.1", 8080)
