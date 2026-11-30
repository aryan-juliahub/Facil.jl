# Helpers for testing handlers without a server. Pure Julia.

request_body(b::String) = b
request_body(b::AbstractString) = String(b)
request_body(b::AbstractVector{UInt8}) = String(copy(b))
request_body(::Nothing) = ""
request_body(b) = throw(ArgumentError("unsupported request body type $(typeof(b)); use a String, bytes or nothing"))

function test_route_params(params)
    io = IOBuffer()
    names, ranges = String[], UnitRange{Int}[]
    for (name, value) in params
        v = percent_encode(string(value))
        push!(names, string(name))
        push!(ranges, position(io)+1:position(io)+sizeof(v))
        write(io, v)
    end
    RouteParams(SubString(String(take!(io))), names, ranges)
end

"""
    Facil.test_request(method, target, body = ""; headers = [], cookies = [],
                       route_params = [], version = Versions.HTTP_11) -> Request{String}
    Facil.test_request(req::Request) -> Request{String}

Build a request the way the server does, for calling a handler in a test.

A handler always receives a `Request{String}` whose body is `""` when the
client sent none. `Request(Methods.GET, "/health")` is a `Request{Nothing}`
instead, which a handler declared as `handler(req::Request{String})` does not
accept and on which `isempty(body(req))` throws. `test_request` removes that
difference.

# Arguments
- `method`: a method constant or a string (`Methods.POST`, `"POST"`).
- `target`: the request target, such as `"/items/3?full=1"`.
- `body`: a string, a byte vector (taken as the body's bytes) or `nothing`.
- `req`: a request built by hand; the result has the same method, target,
  version, headers and extensions, and its body as a `String`.

# Keywords
- `headers = []`: `name => value` pairs or a `HeaderMap`.
- `cookies = []`: `name => value` pairs, sent as one `cookie` header.
- `route_params = []`: `name => value` pairs that [`route_param`](@ref) and
  [`route_params`](@ref) then return, for calling a route's handler without
  its [`Router`](@ref). A request that goes through a router gets them from
  the path instead.
- `version = Versions.HTTP_11`.

# Returns
A `Request{String}`. It has no connection: [`client_address`](@ref) and
[`client_certificate`](@ref) return `nothing` and [`isconnected`](@ref) is
`true`.

# Throws
- What `Request` throws for an invalid method, target, header name or value.
- `ArgumentError` for a body of another type.

# Examples
```jldoctest
julia> using Facil

julia> req = Facil.test_request("GET", "/users/42?full=1"; cookies = ["sid" => "abc"], route_params = [:id => "42"]);

julia> req isa Request{String}, body(req)
(true, "")

julia> route_param(req, :id), query_param(req, "full"), cookies(req)["sid"]
("42", "1", "abc")

julia> body(Facil.test_request(Request(Methods.POST, "/upload", UInt8[0x68, 0x69])))
"hi"
```

See [`Facil.test_response`](@ref) and the [testing guide](@ref testing-handlers-guide).
"""
function test_request(method, target, body = ""; headers = HeaderMap{HeaderValue}(), cookies = (),
                      route_params = (), version::Version = Versions.HTTP_11)
    hm = headers isa HeaderMap{HeaderValue} ? copy(headers) : HeaderMap{HeaderValue}(headers)
    isempty(cookies) || append!(hm, header.COOKIE, HeaderValue(join((string(k, "=", v) for (k, v) in cookies), "; ")))
    req = Request(HTTPMethod(method), Uri(target), version, hm, Extensions(), request_body(body))
    isempty(route_params) || insert!(extensions(req), test_route_params(route_params))
    req
end

test_request(req::Request{String}) = req
test_request(req::Request) =
    Request(method(req), uri(req), version(req), headers(req), extensions(req), request_body(body(req)))

"""
    Facil.test_response(handler, method, target, body = ""; kw...) -> Response
    Facil.test_response(handler, req::Request) -> Response

Call `handler` with a request built by [`Facil.test_request`](@ref) and return
what a client of the server would get, without starting a server.

`handler` is anything `serve` accepts: a function or a [`Router`](@ref). The
result is always a `Response`:

- a `String` result becomes a `200` response, as the server sends it;
- a response whose body is a string or bytes gets the headers the server
  adds: `content-length`, and `content-type` when a non-empty body has none
  (`text/plain; charset=utf-8` for a string, `application/octet-stream` for
  bytes);
- a `1xx`, `204` or `304` response has no body and no `content-length`,
  whatever the handler put in;
- the handler's own `Response` is not modified: the result is a copy.

# Arguments
- `handler`: called once, on the current task.
- `method`, `target`, `body` and the keywords: as for
  [`Facil.test_request`](@ref).
- `req`: a request built by hand or by `test_request`; a `Request{Nothing}`
  or a request with a byte body is converted first.

# Throws
- Whatever `handler` throws. The server would answer `500`; a test wants the
  error and its stack trace.
- `ArgumentError` if the handler returns something the server would answer
  with a `500` (neither a `Response` nor a string).

# Notes
- The results of [`stream`](@ref), [`sse`](@ref), [`sendfile`](@ref) and
  [`websocket`](@ref) are returned unchanged. Their content is produced by the
  server: test it against a real server on port `0`.
- Nothing of the server runs: no limits, `before_body`, compression, or
  `HEAD` handling. A [`Router`](@ref) does run in full, with its middleware.

# Examples
```jldoctest
julia> using Facil

julia> app = Router();

julia> route!(app, "POST", "/users/:id") do req
           "user " * route_param(req, :id) * ", " * string(sizeof(body(req))) * " bytes"
       end;

julia> res = Facil.test_response(app, "POST", "/users/42", "hello");

julia> status(res), body(res)
(StatusCodes.OK, "user 42, 5 bytes")

julia> headers(res)["content-type"], headers(res)["content-length"]
(hv"text/plain; charset=utf-8", hv"16")

julia> status(Facil.test_response(app, "GET", "/users/42"))
StatusCodes.METHOD_NOT_ALLOWED
```
"""
test_response(handler, method, target, body = ""; kw...) =
    test_response(handler, test_request(method, target, body; kw...))

test_response(handler, req::Request) = served(handler(test_request(req)))

served(s::AbstractString) = served(Response(StatusCodes.OK, String(s)))
served(u::WebSocketUpgrade) = u
served(x) = throw(ArgumentError("the handler returned a $(typeof(x)); it must return a Response or a String"))

function served(res::Response)
    b = body(res)
    b isa Union{AbstractString,AbstractVector{UInt8},Nothing} || return res
    b = body_bytes(b)
    hm = copy(headers(res))
    if bodyless(Int(UInt16(status(res))))
        delete!(hm, header.CONTENT_LENGTH)
        return Response(status(res), version(res), hm, extensions(res), nothing)
    end
    n = b === nothing ? 0 : sizeof(b)
    n == 0 || haskey(hm, header.CONTENT_TYPE) || insert!(hm, header.CONTENT_TYPE, HeaderValue(default_type(b)))
    insert!(hm, header.CONTENT_LENGTH, HeaderValue(string(n)))
    Response(status(res), version(res), hm, extensions(res), b)
end
