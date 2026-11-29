# Facil.test_request and Facil.test_response against what a real server passes
# and sends. Port 0.
module TestingTests

using Facil, Test
import Downloads
const F = Facil

function fetch_url(url; method = "GET", body = nothing, headers = Pair{String,String}[])
    out = IOBuffer()
    r = Downloads.request(url; method, input = body === nothing ? nothing : IOBuffer(body), output = out, headers, throw = false)
    (status = r.status, headers = Dict(r.headers), body = String(take!(out)))
end

text(b::Vector{UInt8}) = String(copy(b))
text(b::AbstractString) = String(b)
text(::Nothing) = ""

function describe(req::Request{String})
    string("id=", route_param(req, :id), " q=", query_param(req, "q"; default = "none"),
           " sid=", get(cookies(req), "sid", "none"), " body=", repr(body(req)),
           " form=", parse_form(req), " type=", typeof(req))
end

const APP = Router()
route!(APP, "POST", "/users/:id", describe)
route!(APP, "GET", "/users/:id", describe)
route!(APP, "GET", "/bytes", req -> Response(StatusCodes.OK, UInt8[1, 2, 3]))
route!(APP, "GET", "/empty", req -> Response(StatusCodes.OK, ""))
route!(APP, "GET", "/none", req -> Response(StatusCodes.NO_CONTENT))
route!(APP, "GET", "/none-with-body", req -> Response(StatusCodes.NO_CONTENT, "dropped"))
route!(APP, "GET", "/not-modified", req -> Response(StatusCodes.NOT_MODIFIED, "dropped"; headers = ["etag" => "\"1\""]))
route!(APP, "GET", "/typed", req -> Response(StatusCodes.CREATED, "<p>"; headers = ["content-type" => "text/html", "x-a" => "1"]))
route!(APP, "GET", "/json", req -> json_response((a = 1,)))
route!(APP, "GET", "/bad", req -> 42)
route!(APP, "GET", "/throws", req -> error("handler failure"))
route!(APP, "GET", "/stream", req -> stream(io -> write(io, "x"), req))
const SHARED = Response(StatusCodes.OK, "shared")
route!(APP, "GET", "/shared", req -> SHARED)

@testset "test helpers" begin
    @testset "test_request" begin
        req = F.test_request("GET", "/a/b?x=1")
        @test req isa Request{String} && body(req) == ""
        @test method(req) == Methods.GET && path(uri(req)) == "/a/b" && query_param(req, "x") == "1"
        @test version(req) == Versions.HTTP_11 && isempty(headers(req))
        @test body(F.test_request(Methods.POST, "/", nothing)) == ""
        @test body(F.test_request(Methods.POST, "/", SubString("xhix", 2, 3))) == "hi"

        bytes = UInt8[0x68, 0x69]
        req = F.test_request("POST", "/", bytes)
        bytes[1] = 0x00
        @test body(req) == "hi"
        @test_throws ArgumentError F.test_request("POST", "/", 42)
        @test_throws InvalidMethod F.test_request("NOT A METHOD", "/")
        @test_throws InvalidHeaderName F.test_request("GET", "/"; headers = ["bad name" => "x"])

        hm = HeaderMap("x-a" => "1")
        req = F.test_request("GET", "/"; headers = hm, cookies = ["sid" => "abc", :theme => "dark"])
        @test cookies(req) == Dict("sid" => "abc", "theme" => "dark")
        @test headers(req)["cookie"] == "sid=abc; theme=dark"
        @test length(hm) == 1
        req = F.test_request("GET", "/"; headers = ["cookie" => "a=1"], cookies = ["b" => "2"])
        @test cookies(req) == Dict("a" => "1", "b" => "2")

        req = F.test_request("GET", "/"; route_params = [:id => 7, "name" => "café / x", "**" => "a/b"])
        @test route_param(req, :id) == "7" && route_param(req, "name") == "café / x" && route_param(req, "**") == "a/b"
        @test route_params(req) == Dict("id" => "7", "name" => "café / x", "**" => "a/b")
        @test route_param(req, :other; default = "d") == "d"
        @test isempty(route_params(F.test_request("GET", "/")))

        @test client_address(req) === nothing && client_certificate(req) === nothing && isconnected(req)

        # Body accessors also take a request built by hand without a body.
        @test isempty(parse_form(Request(Methods.POST, "/f")))
        @test read(body_stream(Request(Methods.POST, "/f")), String) == ""
        @test isempty(collect(body_chunks(Request(Methods.POST, "/f"))))

        s = Request(Methods.POST, "/x", "body")
        @test F.test_request(s) === s
        n = Request(Methods.GET, "/x?y=1"; headers = ["x-a" => "1"], extensions = (7,))
        c = F.test_request(n)
        @test c isa Request{String} && body(c) == "" && headers(c)["x-a"] == "1"
        @test uri(c) == uri(n) && get(extensions(c), Int, 0) == 7
        @test body(F.test_request(Request(Methods.POST, "/x", UInt8[0x61]))) == "a"
        @test_throws ArgumentError F.test_request(Request(Methods.POST, "/x", 1.5))
    end

    @testset "test_response" begin
        res = F.test_response(APP, "POST", "/users/caf%C3%A9?q=a+b", "k=v"; cookies = ["sid" => "s1"])
        @test res isa Response{String} && status(res) == 200
        @test body(res) == "id=café q=a b sid=s1 body=\"k=v\" form=[\"k\" => \"v\"] type=$(Request{String})"
        @test headers(res)["content-type"] == "text/plain; charset=utf-8"
        @test headers(res)["content-length"] == string(sizeof(body(res)))

        by_hand = Request(Methods.GET, "/users/1")
        @test_throws MethodError describe(by_hand)
        @test_throws MethodError APP(by_hand)
        @test occursin("id=1 q=none sid=none body=\"\"", body(F.test_response(APP, by_hand)))
        @test occursin("body=\"hi\"", body(F.test_response(APP, Request(Methods.POST, "/users/1", Vector{UInt8}("hi")))))

        @test status(F.test_response(APP, "DELETE", "/users/1")) == StatusCodes.METHOD_NOT_ALLOWED
        @test status(F.test_response(APP, "GET", "/nope")) == StatusCodes.NOT_FOUND

        res = F.test_response(APP, "GET", "/bytes")
        @test body(res) == UInt8[1, 2, 3] && headers(res)["content-type"] == "application/octet-stream"
        @test headers(res)["content-length"] == "3"
        res = F.test_response(APP, "GET", "/empty")
        @test body(res) == "" && headers(res)["content-length"] == "0" && !haskey(headers(res), "content-type")
        res = F.test_response(APP, "GET", "/typed")
        @test status(res) == 201 && headers(res)["content-type"] == "text/html" && headers(res)["x-a"] == "1"
        res = F.test_response(APP, "GET", "/json")
        @test String(copy(body(res))) == "{\"a\":1}" && headers(res)["content-type"] == "application/json"

        @test F.test_response(req -> "pong", "GET", "/") isa Response{String}
        @test body(F.test_response(req -> SubString("xpongx", 2, 5), "GET", "/")) == "pong"
        @test_throws ArgumentError F.test_response(APP, "GET", "/bad")
        @test_throws ErrorException F.test_response(APP, "GET", "/throws")

        @test body(F.test_response(APP, "GET", "/shared")) == "shared"
        @test isempty(headers(SHARED))

        res = F.test_response(APP, "GET", "/stream")
        @test res isa Response && !(body(res) isa Union{String,Vector{UInt8},Nothing})
        up = F.test_response(req -> websocket(req), "GET", "/"; headers = ["upgrade" => "websocket"])
        @test up isa F.WebSocketUpgrade
    end

    @testset "the same answers as a server" begin
        server = serve!(APP, "127.0.0.1", 0)
        try
            base = "http://127.0.0.1:$(port(server))"
            for (m, target, b) in (("POST", "/users/caf%C3%A9?q=a+b", "k=v"), ("GET", "/users/1", nothing),
                                   ("GET", "/bytes", nothing), ("GET", "/empty", nothing), ("GET", "/none", nothing), ("GET", "/none-with-body", nothing), ("GET", "/not-modified", nothing),
                                   ("GET", "/typed", nothing), ("GET", "/json", nothing), ("GET", "/nope", nothing),
                                   ("DELETE", "/users/1", nothing), ("GET", "/shared", nothing))
                real = fetch_url(base * target; method = m, body = b, headers = ["cookie" => "sid=s1"])
                res = F.test_response(APP, m, target, b; cookies = ["sid" => "s1"])
                @testset "$m $target" begin
                    @test real.status == status(res)
                    @test real.body == text(body(res))
                    for h in ("content-type", "content-length", "allow", "x-a", "etag")
                        mine = get(headers(res), h, nothing)
                        theirs = get(real.headers, h, nothing)
                        @test (h, theirs) == (h, mine === nothing ? nothing : String(as_str(mine)))
                    end
                end
            end
        finally
            close(server)
            wait(server)
        end
    end
end

end
