using Facil

#= snippet: auth =#
const TOKEN = "secret"

function require_token(next)
    function (req)
        auth = get(headers(req), "authorization", nothing)
        auth == "Bearer $TOKEN" || return Response(StatusCodes.UNAUTHORIZED, "unauthorized\n")
        next(req)
    end
end
#= end =#

#= snippet: timing =#
function server_timing(next)
    function (req)
        t0 = time_ns()
        res = next(req)
        if res isa Response
            ms = round((time_ns() - t0) / 1e6; digits = 3)
            insert!(headers(res), "server-timing", "app;dur=$ms")
        end
        res
    end
end
#= end =#

#= snippet: app =#
const app = Router()
route!(app, "GET", "/", req -> "public\n")
route!(app, "GET", "/admin", require_token(req -> "admin area\n"))

use!(app, access_log())
use!(app, cors(origin = "https://app.example"))
use!(app, server_timing)

serve(app, "127.0.0.1", 8080)
#= end =#
