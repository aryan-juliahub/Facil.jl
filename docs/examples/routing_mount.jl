using Facil

#= snippet: mount =#
const ORGS = Set(["acme", "initech"])

function known_org(next)
    function (req)
        route_param(req, "org") in ORGS || return Response(StatusCodes.NOT_FOUND, "no such org\n")
        next(req)
    end
end

const users = Router()
route!(users, "GET", "/", req -> "users of $(route_param(req, "org"))\n")
route!(users, "GET", "/:id", req -> "user $(route_param(req, "id")) of $(route_param(req, "org"))\n")
use!(users, known_org)

const app = Router()
route!(app, "GET", "/", req -> "home\n")
mount!(app, "/orgs/:org/users", users)
mount!(app, "/assets", req -> "asset $(route_param(req, "**"))\n")

serve(app, "127.0.0.1", 8080)
#= end =#
