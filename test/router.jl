# Router matching, parameters, 404/405/HEAD/OPTIONS, middleware and mounting,
# called directly and through a server with curl.
module RouterTests

using Facil, Test

curl(args...) = read(ignorestatus(`curl -s --max-time 30 $(collect(args))`), String)
call(r, m, p; kw...) = r(Request(; method = m, uri = p, kw...))
text(res::AbstractString) = String(res)
text(res::Response) = String(something(body(res), ""))
code(res) = res isa Response ? Int(status(res).code) : 200
allow(res) = String(as_str(headers(res)["allow"]))

@testset "router" begin
    @testset "precedence" begin
        r = Router()
        route!(r, "GET", "/", req -> "root")
        route!(r, "GET", "/users", req -> "list")
        route!(r, "GET", "/users/me", req -> "me")
        route!(r, "GET", "/users/:id", req -> "id " * route_param(req, "id"))
        route!(r, "GET", "/users/*/x", req -> "star")
        route!(r, "GET", "/users/**", req -> "tail")
        route!(r, "GET", "/users/:id/posts", req -> "posts")
        route!(r, "GET", "/users/me/settings", req -> "settings")
        @test text(call(r, "GET", "/")) == "root"
        @test text(call(r, "GET", "/users")) == "list"
        @test text(call(r, "GET", "/users/")) == "list"
        @test text(call(r, "GET", "/users/me")) == "me"
        @test text(call(r, "GET", "/users/me/")) == "me"
        @test text(call(r, "GET", "/users/7")) == "id 7"
        @test text(call(r, "GET", "/users/7?x=1")) == "id 7"
        @test text(call(r, "GET", "/users/7/x")) == "star"
        @test text(call(r, "GET", "/users/me/posts")) == "posts"
        @test text(call(r, "GET", "/users/me/settings")) == "settings"
        @test text(call(r, "GET", "/users/7/a/b")) == "tail"
        @test text(call(r, "GET", "/users/7/posts/1")) == "tail"
        @test code(call(r, "GET", "//users/7")) == 404
        @test text(call(r, "GET", "/users//")) == "tail"
        @test code(call(r, "GET", "/nope")) == 404
        @test code(call(r, "GET", "/USERS")) == 404
        @test code(call(r, "OPTIONS", "*")) == 404

        # A literal that matches only under another method gives way to a parameter.
        r2 = Router()
        route!(r2, "GET", "/items/new", req -> "form")
        route!(r2, "DELETE", "/items/:id", req -> "deleted " * route_param(req, :id))
        @test text(call(r2, "DELETE", "/items/new")) == "deleted new"
        @test text(call(r2, "GET", "/items/new")) == "form"
        res = call(r2, "GET", "/items/3")
        @test code(res) == 405 && allow(res) == "DELETE, OPTIONS"

        # Many literal children use an index; lookups agree with the list.
        r3 = Router()
        for k in 1:20
            route!(r3, "GET", "/k$k", req -> "k$k")
        end
        @test all(text(call(r3, "GET", "/k$k")) == "k$k" for k in 1:20)
        @test code(call(r3, "GET", "/k21")) == 404

        r4 = Router()
        route!(r4, "GET", "/café", req -> "coffee")
        @test text(call(r4, "GET", "/caf%C3%A9")) == "coffee"
    end

    @testset "parameters" begin
        r = Router()
        route!(r, "GET", "/a/:x/b/:y", route_params)
        route!(r, "GET", "/f/**", req -> route_param(req, "**"))
        route!(r, "GET", "/s/*", req -> route_param(req, "*"))
        route!(r, "GET", "/one/:v", req -> route_param(req, :v))
        route!(r, "GET", "/none", req -> (route_params(req), route_param(req, "x"; default = "d")))
        @test call(r, "GET", "/a/1/b/two") == Dict("x" => "1", "y" => "two")
        @test call(r, "GET", "/a/caf%C3%A9/b/x%20y") == Dict("x" => "café", "y" => "x y")
        @test call(r, "GET", "/one/a+b") == "a+b"
        @test call(r, "GET", "/one/100%") == "100%"
        @test call(r, "GET", "/one/%FF") == "�"
        @test call(r, "GET", "/one/a%2Fb") == "a/b"
        @test call(r, "GET", "/f/a/b%20c/d") == "a/b c/d"
        @test call(r, "GET", "/f") == ""
        @test call(r, "GET", "/f/") == ""
        @test call(r, "GET", "/s/q") == "q"
        @test code(call(r, "GET", "/s/q/r")) == 404
        @test call(r, "GET", "/none") == (Dict{String,String}(), "d")
        @test route_param(Request(; uri = "/x"), "x") === nothing
        @test route_params(Request(; uri = "/x")) == Dict{String,String}()

        # The same node under two methods may name its parameter differently.
        r2 = Router()
        route!(r2, "GET", "/u/:id", req -> route_param(req, "id"))
        route!(r2, "PUT", "/u/:uid", req -> route_param(req, "uid"))
        @test call(r2, "GET", "/u/5") == "5" && call(r2, "PUT", "/u/6") == "6"
    end

    @testset "404, 405, HEAD, OPTIONS" begin
        r = Router()
        route!(r, "GET", "/x", req -> "get")
        route!(r, ["POST", Methods.PUT], "/x", req -> "write")
        route!(r, "HEAD", "/h", req -> Response(StatusCodes.OK; headers = HeaderMap("x-head" => "1")))
        route!(r, "GET", "/h", req -> "get h")
        route!(r, "OPTIONS", "/o", req -> "custom options")
        route!(r, "*", "/any", req -> as_str(method(req)))
        res = call(r, "DELETE", "/x")
        @test code(res) == 405 && allow(res) == "GET, HEAD, OPTIONS, POST, PUT"
        @test text(res) == "Method Not Allowed"
        @test text(call(r, "HEAD", "/x")) == "get"
        @test headers(call(r, "HEAD", "/h"))["x-head"] == "1"
        res = call(r, "OPTIONS", "/x")
        @test code(res) == 204 && allow(res) == "GET, HEAD, OPTIONS, POST, PUT"
        @test call(r, "OPTIONS", "/o") == "custom options"
        @test call(r, "PATCH", "/any") == "PATCH" && call(r, "PURGE", "/any") == "PURGE"
        res = call(r, "GET", "/missing")
        @test code(res) == 404 && text(res) == "Not Found"

        r2 = Router(; not_found = req -> Response(StatusCodes.NOT_FOUND, "custom " * path(uri(req))), options = false)
        route!(r2, "GET", "/x", req -> "get")
        @test text(call(r2, "GET", "/y")) == "custom /y"
        res = call(r2, "OPTIONS", "/x")
        @test code(res) == 405 && allow(res) == "GET, HEAD"
    end

    @testset "registration" begin
        r = Router()
        route!(r, "GET", "/x", req -> "1")
        @test_throws ArgumentError route!(r, "GET", "/x", req -> "2")
        @test_throws ArgumentError route!(r, "GET", "/x/", req -> "2")
        @test_throws ArgumentError route!(r, "GET", "x", req -> "2")
        @test_throws ArgumentError route!(r, "GET", "/a/**/b", req -> "2")
        @test_throws ArgumentError route!(r, "GET", "/a/:", req -> "2")
        @test_throws ArgumentError route!(r, String[], "/e", req -> "2")
        @test route!(r, "POST", "/x", req -> "2") === r
        @test sprint(show, r) == "Router(2 routes)"
        route!(r, "GET", "/do") do req
            "do block"
        end
        @test call(r, "GET", "/do") == "do block"
    end

    @testset "middleware" begin
        order = String[]
        tag(name) = next -> function (req)
            push!(order, name)
            res = next(req)
            push!(order, "/" * name)
            res
        end
        r = Router()
        route!(r, "GET", "/", req -> (push!(order, "handler"); "ok"))
        use!(r, tag("a"))
        @test use!(r, tag("b")) === r
        @test text(call(r, "GET", "/")) == "ok"
        @test order == ["a", "b", "handler", "/b", "/a"]
        empty!(order)
        @test code(call(r, "GET", "/missing")) == 404
        @test order == ["a", "b", "/b", "/a"]

        # Per-route middleware composes with ∘.
        empty!(order)
        r2 = Router()
        route!(r2, "GET", "/", (tag("x") ∘ tag("y"))(req -> "ok"))
        @test text(call(r2, "GET", "/")) == "ok" && order == ["x", "y", "/y", "/x"]

        # access_log writes one line per request, 500 for a handler that throws.
        io = IOBuffer()
        r3 = Router()
        route!(r3, "GET", "/users/:id", req -> "u")
        route!(r3, "GET", "/boom", req -> error("boom"))
        use!(r3, access_log(io))
        call(r3, "GET", "/users/1?q=2")
        call(r3, "POST", "/users/1")
        @test_throws ErrorException call(r3, "GET", "/boom")
        lines = split(String(take!(io)), '\n'; keepempty = false)
        @test length(lines) == 3
        @test occursin(r"^- GET /users/1\?q=2 200 [\d.]+ms$", lines[1])
        @test occursin(r"^- POST /users/1 405 ", lines[2])
        @test occursin(r"^- GET /boom 500 ", lines[3])
    end

    @testset "cors" begin
        r = Router()
        route!(r, "GET", "/d", req -> "data")
        route!(r, "PUT", "/d", req -> Response(StatusCodes.NO_CONTENT))
        use!(r, cors())
        hs(res) = headers(res)
        res = call(r, "GET", "/d"; headers = HeaderMap("origin" => "https://a.example"))
        @test text(res) == "data" && hs(res)["access-control-allow-origin"] == "*"
        @test !haskey(hs(res), "vary")
        @test text(call(r, "GET", "/d")) == "data"
        pre = HeaderMap("origin" => "https://a.example", "access-control-request-method" => "PUT",
                        "access-control-request-headers" => "content-type")
        res = call(r, "OPTIONS", "/d"; headers = pre)
        @test code(res) == 204
        @test hs(res)["access-control-allow-methods"] == "PUT"
        @test hs(res)["access-control-allow-headers"] == "content-type"
        @test hs(res)["access-control-max-age"] == "600"

        r2 = Router()
        route!(r2, "GET", "/d", req -> "data")
        use!(r2, cors(; origin = ["https://a.example"], methods = ["GET", "PUT"], headers = "x-token",
                      expose = ["x-id"], credentials = true, max_age = 60))
        res = call(r2, "GET", "/d"; headers = HeaderMap("origin" => "https://a.example"))
        @test hs(res)["access-control-allow-origin"] == "https://a.example"
        @test hs(res)["vary"] == "origin"
        @test hs(res)["access-control-allow-credentials"] == "true"
        @test hs(res)["access-control-expose-headers"] == "x-id"
        res = call(r2, "OPTIONS", "/d"; headers = pre)
        @test hs(res)["access-control-allow-methods"] == "GET, PUT"
        @test hs(res)["access-control-allow-headers"] == "x-token"
        @test hs(res)["access-control-max-age"] == "60"
        res = call(r2, "GET", "/d"; headers = HeaderMap("origin" => "https://evil.example"))
        @test text(res) == "data" && !haskey(hs(res), "access-control-allow-origin")
        @test code(call(r2, "GET", "/nope"; headers = HeaderMap("origin" => "https://a.example"))) == 404
    end

    @testset "mount!" begin
        seen = String[]
        api = Router()
        route!(api, "GET", "/", req -> "api root")
        route!(api, "GET", "/users/:id", req -> "user " * route_param(req, "id") * " of " * route_param(req, "org"))
        use!(api, next -> req -> (push!(seen, "api"); next(req)))
        inner = Router()
        route!(inner, "GET", "/ping", req -> "pong")
        mount!(api, "/inner", inner)
        app = Router()
        route!(app, "GET", "/", req -> "home")
        @test mount!(app, "/orgs/:org/", api) === app
        mount!(app, "/static", req -> "static " * something(route_param(req, "**"), "-"))
        @test text(call(app, "GET", "/")) == "home"
        @test text(call(app, "GET", "/orgs/acme")) == "api root"
        @test text(call(app, "GET", "/orgs/acme/users/3")) == "user 3 of acme"
        @test text(call(app, "GET", "/orgs/acme/inner/ping")) == "pong"
        @test seen == ["api", "api", "api"]
        @test code(call(app, "GET", "/orgs/acme/nope")) == 404
        @test length(seen) == 3
        @test text(call(app, "GET", "/static")) == "static "
        @test text(call(app, "DELETE", "/static/a/b.css")) == "static a/b.css"

        root = Router()
        mount!(root, "/", api)
        @test text(call(root, "GET", "/")) == "api root"
    end

    @testset "typed and regex parameters" begin
        r = Router()
        route!(r, "GET", "/users/me", req -> "me")
        route!(r, "GET", "/users/:id::Int", req -> "int " * string(route_param(Int, req, "id")))
        route!(r, "GET", "/users/:u::UUID", req -> "uuid " * string(route_param(Base.UUID, req, :u)))
        route!(r, "GET", "/users/:slug([a-z]+-[a-z]+)", req -> "slug " * route_param(req, "slug"))
        route!(r, "GET", "/users/:name", req -> "name " * route_param(req, "name"))
        route!(r, "DELETE", "/users/:id::Int", req -> "deleted " * route_param(req, "id"))
        route!(r, "GET", "/users/:id::Int/posts/:post::Int", req -> string(route_param(Int, req, "id") + route_param(Int, req, "post")))
        route!(r, "GET", "/y/:year([0-9]{4})/:month(0[1-9]|1[0-2])", req -> route_param(req, "year") * "-" * route_param(req, "month"))
        route!(r, "GET", "/files/:name(.+\\.png)", req -> "png " * route_param(req, "name"))
        route!(r, "GET", "/files/:name(.+\\.(?:jpg|jpeg))", req -> "jpeg " * route_param(req, "name"))
        route!(r, "GET", "/i/:n((?i)abc)", req -> "ci " * route_param(req, "n"))
        @test text(call(r, "GET", "/users/me")) == "me"
        for (p, n) in (("7", 7), ("0", 0), ("-12", -12), ("007", 7), ("9223372036854775807", typemax(Int)), ("-9223372036854775808", typemin(Int)))
            @test text(call(r, "GET", "/users/$p")) == "int $n"
        end
        for p in ("9223372036854775808", "-9223372036854775809", "99999999999999999999999", "1.5", "+7", "-", "--1", "1e3", "0x1f", "1_000", "%37", "7a", " 7", "７")
            @test text(call(r, "GET", "/users/" * replace(p, " " => "%20"))) == "name " * replace(p, "%37" => "7")
        end
        u = "123e4567-e89b-12d3-a456-426614174000"
        @test text(call(r, "GET", "/users/$u")) == "uuid $u"
        @test text(call(r, "GET", "/users/" * uppercase(u))) == "uuid $u"
        for p in (u[1:end-1], u * "0", replace(u, "-" => "_"), replace(u, "e" => "g"), replace(u, "-" => ""), "123e4567e-89b-12d3-a456-426614174000")
            @test text(call(r, "GET", "/users/$p")) == "name $p"
        end
        @test text(call(r, "GET", "/users/ada-lovelace")) == "slug ada-lovelace"
        @test text(call(r, "GET", "/users/ada-lovelace-x")) == "name ada-lovelace-x"
        @test text(call(r, "GET", "/users/Ada-lovelace")) == "name Ada-lovelace"
        @test text(call(r, "GET", "/users/3/posts/4")) == "7"
        @test code(call(r, "GET", "/users/3/posts/x")) == 404
        @test code(call(r, "GET", "/users/x/posts/4")) == 404
        @test text(call(r, "GET", "/y/2026/12")) == "2026-12"
        # Raw non-ASCII bytes in a segment reach every kind of matcher.
        @test text(call(r, "GET", "/users/caf\u00e9")) == "name caf\u00e9"
        @test text(call(r, "GET", "/users/\u65e5\u672c/")) == "name \u65e5\u672c"
        many = Router()
        foreach(i -> route!(many, "GET", "/s$i", req -> "s$i"), 1:12)
        route!(many, "GET", "/:any", req -> "any " * route_param(req, "any"))
        route!(many, "GET", "/t/**", req -> "tail " * route_param(req, "**"))
        @test text(call(many, "GET", "/s12")) == "s12" && text(call(many, "GET", "/\uff17")) == "any \uff17"
        @test text(call(many, "GET", "/t/a/\u00e9")) == "tail a/\u00e9" && code(call(many, "GET", "/\u00e9/x")) == 404
        for p in ("/y/202/12", "/y/20261/12", "/y/2026/13", "/y/2026/1", "/y/2026/012", "/y/x2026/12")
            @test code(call(r, "GET", p)) == 404
        end
        @test text(call(r, "GET", "/files/a.b.png")) == "png a.b.png"
        @test text(call(r, "GET", "/files/a.jpeg")) == "jpeg a.jpeg"
        @test code(call(r, "GET", "/files/a.gif")) == 404 && code(call(r, "GET", "/files/.png")) == 404
        @test text(call(r, "GET", "/i/AbC")) == "ci AbC"
        # 405 and allow come from the routes whose constraint the path satisfies.
        @test text(call(r, "DELETE", "/users/7")) == "deleted 7"
        res = call(r, "DELETE", "/users/ada")
        @test code(res) == 405 && allow(res) == "GET, HEAD, OPTIONS"
        res = call(r, "PUT", "/users/7")
        @test code(res) == 405 && allow(res) == "DELETE, GET, HEAD, OPTIONS"
        @test code(call(r, "OPTIONS", "/y/2026/12")) == 204 && code(call(r, "OPTIONS", "/y/2026/13")) == 404
        @test text(call(r, "HEAD", "/users/7")) == "int 7"

        # The constraint added first is tried first; a later one still catches what it lets through.
        r = Router()
        route!(r, "GET", "/a/:x([0-9]+)", req -> "digits")
        route!(r, "GET", "/a/:x::Int", req -> "int")
        route!(r, "GET", "/a/:x([0-9]+)/more", req -> "digits more")
        route!(r, "GET", "/a/:y::Int/other", req -> "int other")
        @test text(call(r, "GET", "/a/5")) == "digits" && text(call(r, "GET", "/a/-5")) == "int"
        @test text(call(r, "GET", "/a/5/more")) == "digits more" && text(call(r, "GET", "/a/5/other")) == "int other"
        @test length(r.root.statics[1].second.checks) == 2

        @test route_param(Int, Facil.test_request("GET", "/"; route_params = ["n" => "12"]), "n") == 12
        @test route_param(Float64, Facil.test_request("GET", "/"; route_params = ["n" => "1.5"]), :n) == 1.5
        @test route_param(Int, Facil.test_request("GET", "/"), "n") === nothing
        @test route_param(Int, Facil.test_request("GET", "/"), "n"; default = 0) == 0
        @test_throws ArgumentError route_param(Int, Facil.test_request("GET", "/"; route_params = ["n" => "x"]), "n")
        r = Router()
        route!(r, "GET", "/:a::Int/:b(x+)/**", req -> repr(sort(collect(route_params(req)))))
        @test text(call(r, "GET", "/1/xx/rest/of")) == repr(["**" => "rest/of", "a" => "1", "b" => "xx"])

        r = Router()
        for bad in ("/a/:id::Float64", "/a/:id::", "/a/:::Int", "/a/:(x)", "/a/:id([0-9]+", "/a/:id(a/b)", "/a/:id(x)y", "/a/:id(", "/a/:id((x)", "/a/:id::int")
            @test_throws ArgumentError route!(r, "GET", bad, req -> "x")
        end
        route!(r, "GET", "/a/:id::Int", req -> "x")
        @test_throws ArgumentError route!(r, "GET", "/a/:other::Int", req -> "y")
        @test route!(r, "GET", "/a/:id", req -> "z") === r
    end

    @testset "group!" begin
        seen = String[]
        tag(name) = next -> req -> (push!(seen, name); next(req))
        app = Router()
        route!(app, "GET", "/", req -> "home")
        out = group!(app, "/api/v1", tag("api"), tag("auth")) do api
            route!(api, "GET", "/", req -> "api root")
            route!(api, "GET", "/users/:id::Int", req -> "user " * route_param(req, "id"))
            group!(api, "/admin", tag("admin")) do admin
                route!(admin, "GET", "/stats", req -> "stats")
                use!(admin, tag("late"))
            end
            group!(api, "/orgs/:org") do org
                route!(org, "GET", "/members", req -> "members of " * route_param(req, "org"))
            end
        end
        @test out === app
        @test text(call(app, "GET", "/")) == "home" && isempty(seen)
        @test text(call(app, "GET", "/api/v1")) == "api root" && seen == ["api", "auth"]
        empty!(seen)
        @test text(call(app, "GET", "/api/v1/users/7")) == "user 7" && seen == ["api", "auth"]
        @test code(call(app, "GET", "/api/v1/users/x")) == 404 && length(seen) == 2
        empty!(seen)
        @test text(call(app, "GET", "/api/v1/admin/stats")) == "stats" && seen == ["api", "auth", "admin", "late"]
        empty!(seen)
        @test text(call(app, "GET", "/api/v1/orgs/acme/members")) == "members of acme" && seen == ["api", "auth"]
        @test code(call(app, "POST", "/api/v1/admin/stats")) == 405
        @test sprint(show, app) == "Router(5 routes)"
        stop = next -> req -> Response(StatusCodes.UNAUTHORIZED)
        group!(app, "/private", stop) do g
            route!(g, "GET", "/x", req -> "secret")
        end
        @test code(call(app, "GET", "/private/x")) == 401 && code(call(app, "GET", "/private/y")) == 404
        @test_throws ArgumentError group!(g -> route!(g, "GET", "/", req -> "dup"), app, "/")
        @test_throws ArgumentError group!(g -> route!(g, "GET", "/x", req -> "x"), app, "noslash")
    end

    @testset "server" begin
        r = Router()
        route!(r, "GET", "/users/:id", req -> Response(StatusCodes.OK, "user " * route_param(req, "id")))
        route!(r, "GET", "/boom", req -> error("boom"))
        route!(r, "GET", "/stream", req -> stream(io -> (write(io, "a"); write(io, "b")), req))
        route!(r, "GET", "/events", req -> sse(s -> write_event(s, "hi"), req))
        route!(r, "GET", "/ws", req -> websocket(req; on_message = (ws, msg) -> send(ws, msg)))
        use!(r, cors())
        for inline in (true, false)
            srv = serve!(r, "127.0.0.1", 0; inline)
            try
                base = "http://127.0.0.1:$(port(srv))"
                @test curl("$base/users/caf%C3%A9") == "user café"
                out = curl("-i", "-X", "PATCH", "$base/users/1")
                @test startswith(out, "HTTP/1.1 405 ") && occursin(r"allow: ?GET, HEAD, OPTIONS\r\n"i, out)
                @test startswith(curl("-i", "$base/nope"), "HTTP/1.1 404 ")
                out = curl("-I", "$base/users/1")
                @test startswith(out, "HTTP/1.1 200 ") && occursin(r"content-length: ?6\r\n"i, out)
                @test startswith(curl("-i", "$base/boom"), "HTTP/1.1 500 ")
                @test curl("$base/stream") == "ab"
                @test occursin("data: hi", curl("-N", "--max-time", "2", "$base/events"))
                out = curl("-i", "-H", "Origin: https://x.example", "$base/users/1")
                @test occursin(r"access-control-allow-origin: ?\*\r\n"i, out)
                out = curl("-i", "--http1.1", "-H", "Connection: Upgrade", "-H", "Upgrade: websocket",
                           "-H", "Sec-WebSocket-Version: 13", "-H", "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
                           "--max-time", "1", "$base/ws")
                @test startswith(out, "HTTP/1.1 101 ")
            finally
                close(srv)
                wait(srv)
            end
        end
    end
end

end
