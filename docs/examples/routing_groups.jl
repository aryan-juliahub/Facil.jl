using Facil

#= snippet: typed =#
const app = Router()

route!(app, "GET", "/users/:id::Int", req -> "user number $(route_param(Int, req, "id"))\n")
route!(app, "GET", "/users/:name", req -> "user named $(route_param(req, "name"))\n")
route!(app, "GET", "/archive/:year([0-9]{4})/:month(0[1-9]|1[0-2])") do req
    "posts of $(route_param(req, "year"))-$(route_param(req, "month"))\n"
end
#= end =#

#= snippet: groups =#
const API_KEY = get(ENV, "API_KEY", "k-123")

function api_key(next)
    function (req)
        key = get(headers(req), "x-api-key", nothing)
        key !== nothing && Facil.secure_compare(as_str(key), API_KEY) ||
            return Response(StatusCodes.UNAUTHORIZED, "key required\n")
        next(req)
    end
end

group!(app, "/api/v1", api_key) do api
    route!(api, "GET", "/orders/:id::Int", req -> "order $(route_param(req, "id"))\n")
    group!(api, "/admin") do admin
        route!(admin, "GET", "/stats", req -> "42 orders\n")
    end
end

serve(app, "127.0.0.1", 8080)
#= end =#
