# A tiny-reply server: a bare handler or a 20-route Router, for bench/router/run.sh.
# julia -t 1 --project=. bench/router/server.jl bare|router PORT
using Facil

const mode, port = ARGS[1], parse(Int, ARGS[2])

tiny(req) = Response(StatusCodes.OK, "")

function router()
    r = Router()
    for res in ("users", "posts", "comments", "orders", "items", "carts")
        route!(r, "GET", "/api/$res", req -> "list")
        route!(r, "POST", "/api/$res", req -> "create")
        route!(r, "GET", "/api/$res/:id", req -> Response(StatusCodes.OK, ""))
    end
    route!(r, "GET", "/", req -> "home")
    route!(r, "GET", "/health", req -> "ok")
    route!(r, "GET", "/tiny", tiny)
    r
end

const handler = mode == "bare" ? tiny : router()
serve(handler, "127.0.0.1", port; inline = true)
