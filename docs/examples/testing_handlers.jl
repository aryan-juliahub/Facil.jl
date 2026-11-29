using Facil, Test

#= snippet: app =#
# One handler that reads a route parameter, a cookie, the body and a query
# parameter. Its signature names the type the server passes.
function rename_user(req::Request{String})
    id = tryparse(Int, route_param(req, :id))
    id === nothing && return Response(StatusCodes.BAD_REQUEST, "bad id")
    haskey(cookies(req), "sid") || return Response(StatusCodes.UNAUTHORIZED, "sign in first")
    isempty(body(req)) && return Response(StatusCodes.UNPROCESSABLE_ENTITY, "name missing")
    name = query_param(req, "upper"; default = "0") == "1" ? uppercase(body(req)) : body(req)
    json_response((id = id, name = name))
end

const app = Router()
route!(app, "GET", "/health", req -> "ok")
route!(app, "PUT", "/users/:id", rename_user)
#= end =#

#= snippet: friction =#
# Requests built with the `Request` constructor are not what the server passes.
@testset "requests built by hand" begin
    by_hand = Request(Methods.PUT, "/users/7"; headers = ["cookie" => "sid=abc"])
    @test by_hand isa Request{Nothing}                    # the server passes a Request{String}
    @test_throws MethodError rename_user(by_hand)         # so the typed handler does not accept it
    @test_throws MethodError isempty(body(by_hand))       # and the body is `nothing`, not ""

    with_body = Request(Methods.PUT, "/users/7", "ada"; headers = ["cookie" => "sid=abc"])
    @test route_param(with_body, :id) === nothing         # no router ran, so there is no `:id`
    @test_throws MethodError rename_user(with_body)       # and `tryparse(Int, nothing)` fails
end
#= end =#

#= snippet: router =#
# Through the router: the path gives the route parameter, as on a server.
@testset "through the router" begin
    res = Facil.test_response(app, "PUT", "/users/7?upper=1", "ada"; cookies = ["sid" => "abc"])
    @test status(res) == StatusCodes.OK
    @test String(copy(body(res))) == """{"id":7,"name":"ADA"}"""
    @test headers(res)["content-type"] == "application/json"

    @test status(Facil.test_response(app, "PUT", "/users/7", "ada")) == StatusCodes.UNAUTHORIZED
    @test status(Facil.test_response(app, "PUT", "/users/7"; cookies = ["sid" => "abc"])) == 422
    @test status(Facil.test_response(app, "PUT", "/users/x", "ada")) == StatusCodes.BAD_REQUEST

    # What the router answers by itself is covered too.
    res = Facil.test_response(app, "POST", "/users/7")
    @test status(res) == StatusCodes.METHOD_NOT_ALLOWED
    @test status(Facil.test_response(app, "GET", "/nope")) == StatusCodes.NOT_FOUND

    # A handler that returns a plain string: the response a client would get.
    res = Facil.test_response(app, "GET", "/health")
    @test status(res) == 200 && body(res) == "ok"
    @test headers(res)["content-type"] == "text/plain; charset=utf-8"
    @test headers(res)["content-length"] == "2"
end
#= end =#

#= snippet: direct =#
# One handler alone: `route_params` stands in for the router.
@testset "one handler" begin
    req = Facil.test_request("PUT", "/users/7", "ada"; cookies = ["sid" => "abc"], route_params = [:id => 7])
    @test req isa Request{String}
    res = rename_user(req)
    @test status(res) == StatusCodes.OK
    @test String(copy(body(res))) == """{"id":7,"name":"ada"}"""

    # A request without a body has the body "", as on a server.
    req = Facil.test_request("PUT", "/users/7"; cookies = ["sid" => "abc"], route_params = [:id => 7])
    @test body(req) == ""
    @test status(rename_user(req)) == StatusCodes.UNPROCESSABLE_ENTITY
end
#= end =#

#= snippet: convert =#
# A request you already built converts, whatever its body type.
@testset "converting a request" begin
    by_hand = Request(Methods.PUT, "/users/7"; headers = ["cookie" => "sid=abc"])
    @test Facil.test_request(by_hand) isa Request{String}
    @test status(Facil.test_response(app, by_hand)) == StatusCodes.UNPROCESSABLE_ENTITY

    bytes = Request(Methods.PUT, "/users/7", Vector{UInt8}("ada"); headers = ["cookie" => "sid=abc"])
    @test status(Facil.test_response(app, bytes)) == StatusCodes.OK
end
#= end =#
