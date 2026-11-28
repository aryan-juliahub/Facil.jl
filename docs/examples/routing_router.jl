using Facil

#= snippet: routes =#
const USERS = Dict(1 => "ada", 2 => "grace")

function show_user(req)
    id = tryparse(Int, route_param(req, "id"))
    name = id === nothing ? nothing : get(USERS, id, nothing)
    name === nothing && return Response(StatusCodes.NOT_FOUND, "no such user\n")
    Response(StatusCodes.OK, "$name\n")
end

const app = Router()
route!(app, "GET", "/", req -> "home\n")
route!(app, "GET", "/users", req -> join(sort!(collect(values(USERS))), "\n") * "\n")
route!(app, "GET", "/users/:id", show_user)
route!(app, "DELETE", "/users/:id", req -> Response(StatusCodes.NO_CONTENT))
route!(app, "GET", "/users/:id/posts/:post") do req
    "post $(route_param(req, "post")) of user $(route_param(req, "id"))\n"
end
route!(app, "GET", "/files/**", req -> "file $(route_param(req, "**"))\n")

serve(app, "127.0.0.1", 8080)
#= end =#
