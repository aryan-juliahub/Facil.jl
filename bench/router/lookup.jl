# Route lookup time for a 50-route Router, without a server.
# julia --project=. bench/router/lookup.jl
using Facil

const RESOURCES = ["users", "posts", "comments", "orders", "items", "carts", "tags", "files", "teams", "events"]

function app()
    r = Router()
    for res in RESOURCES
        route!(r, "GET", "/api/$res", req -> "list")
        route!(r, "POST", "/api/$res", req -> "create")
        route!(r, "GET", "/api/$res/:id", req -> "show")
        route!(r, "PUT", "/api/$res/:id", req -> "update")
        route!(r, "GET", "/api/$res/:id/history", req -> "history")
    end
    r
end

function bench(r, req, n)
    t = time_ns()
    for _ in 1:n
        r(req)
    end
    (time_ns() - t) / n
end

r = app()
cases = [
    "static, first" => Request(Methods.GET, "/api/users"),
    "static, last" => Request(Methods.GET, "/api/events"),
    "param" => Request(Methods.GET, "/api/events/42"),
    "param, deeper" => Request(Methods.GET, "/api/events/42/history"),
    "404" => Request(Methods.GET, "/api/nope/1"),
]
println("routes: ", length(r.routes))
for (name, req) in cases
    bench(r, req, 1000)
    allocs = @allocated r(req)
    ns = minimum(bench(r, req, 200_000) for _ in 1:5)
    println(rpad(name, 16), round(ns; digits = 1), " ns  ", allocs, " bytes")
end
