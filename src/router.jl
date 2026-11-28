mutable struct RouteEntry
    method::Union{HttpMethod,Nothing}
    handler::Any
    names::Vector{String}
end

mutable struct RouteNode
    statics::Vector{Pair{String,RouteNode}}
    index::Union{Nothing,Dict{String,RouteNode}}
    param::Union{Nothing,RouteNode}
    star::Union{Nothing,RouteNode}
    tail::Union{Nothing,RouteNode}
    entries::Vector{RouteEntry}
end
RouteNode() = RouteNode(Pair{String,RouteNode}[], nothing, nothing, nothing, nothing, RouteEntry[])

"""
    Router(; not_found = nothing, options = true)

A request router. It is a handler: call it with a [`Request`](@ref), or give it
to [`serve`](@ref) or [`serve!`](@ref) as it is.

Add routes with [`route!`](@ref), middleware with [`use!`](@ref) and other
routers or handlers under a prefix with [`mount!`](@ref). A handler reads the
parameters of its pattern with [`route_param`](@ref) and [`route_params`](@ref).

For each request the router:

- finds the route whose pattern matches the path and that has a handler for
  the method, and calls that handler with the request;
- answers `HEAD` with the `GET` handler when the route has no `HEAD` handler
  (Facil drops the body);
- answers `OPTIONS` with `204` and an `allow` header when the route has no
  `OPTIONS` handler, unless `options = false`;
- answers `405` with an `allow` header when the path matches a route but no
  handler takes the method;
- calls `not_found(req)` when no route matches the path, or answers `404`
  with the body `Not Found` when `not_found` is `nothing`.

# Patterns
A pattern is a path whose segments are matched one by one against the raw
(still percent-encoded) path of the request target:

- a literal segment (`users`) matches itself;
- `:name` matches any one non-empty segment and captures it as `name`;
- `*` matches any one non-empty segment and captures it as `"*"`;
- `**`, only as the last segment, matches the rest of the path, zero or more
  segments, and captures it as `"**"`.

When several patterns match a path, a literal segment wins over `:name`, which
wins over `*`, which wins over `**`, segment by segment from the left. A
pattern that matches but has no handler for the method gives way to the next
one that has. One trailing slash is ignored: `/users/` matches `/users`. Empty
segments are not: `//users` matches no pattern but `/**`. The query string
plays no part.

Change a router before it serves requests; it is not safe to add routes while
requests are being routed.

# Examples
```jldoctest
julia> r = Router();

julia> route!(r, "GET", "/users/:id") do req
           "user " * route_param(req, "id")
       end;

julia> r(Request(Methods.GET, "/users/42"))
"user 42"

julia> status(r(Request(Methods.POST, "/users/42"))), status(r(Request(Methods.GET, "/nope")))
(StatusCodes.METHOD_NOT_ALLOWED, StatusCodes.NOT_FOUND)
```

See also the [routing guide](@ref routing-guide).
"""
mutable struct Router
    root::RouteNode
    routes::Vector{Tuple{Union{HttpMethod,Nothing},String,Any}}
    middleware::Vector{Any}
    app::Any
    not_found::Any
    options::Bool
end

Router(; not_found = nothing, options::Bool = true) =
    Router(RouteNode(), Tuple{Union{HttpMethod,Nothing},String,Any}[], Any[], nothing, not_found, options)

function Base.show(io::IO, r::Router)
    n, m = length(r.routes), length(r.middleware)
    print(io, "Router(", n, n == 1 ? " route" : " routes")
    m > 0 && print(io, ", ", m, " middleware")
    print(io, ")")
end

const RouteMethods = Union{AbstractString,HttpMethod,AbstractVector,Tuple}

_route_methods(m::HttpMethod) = (m,)
_route_methods(m::AbstractString) = m == "*" ? (nothing,) : (HttpMethod(m),)
_route_methods(ms::Union{AbstractVector,Tuple}) = Tuple(Iterators.flatten(map(_route_methods, ms)))

"""
    route!(router, method, pattern, handler) -> router
    route!(handler, router, method, pattern) -> router

Call `handler(req)` for requests whose method is `method` and whose path
matches `pattern` (see [`Router`](@ref) for the pattern rules).

`method` is a string (`"GET"`), an [`HttpMethod`](@ref HttpTypes.HttpMethod)
(`Methods.GET`), a vector or tuple of them, or `"*"` for every method. The
second form puts the handler first, for `do` syntax.

`handler` returns anything a Facil handler may return: a [`Response`](@ref), a
`String`, or what [`stream`](@ref), [`sse`](@ref), [`sendfile`](@ref) or
[`websocket`](@ref) returns.

Literal segments are compared with the raw path, so write them as clients
send them: non-ASCII characters in a literal segment are percent-encoded here
(`/café` is stored as `/caf%C3%A9`).

# Throws
`ArgumentError` when the pattern does not start with `/`, has `**` before its
last segment, an empty `:` name, or when the same method and pattern were
already added.

# Examples
```jldoctest
julia> r = Router();

julia> route!(r, "GET", "/", req -> "home");

julia> route!(r, ["PUT", "PATCH"], "/items/:id") do req
           Response(StatusCodes.NO_CONTENT)
       end;

julia> r(Request(Methods.GET, "/")), status(r(Request(Methods.PATCH, "/items/3")))
("home", StatusCodes.NO_CONTENT)
```
"""
function route!(r::Router, method::RouteMethods, pattern::AbstractString, handler)
    ms = _route_methods(method)
    isempty(ms) && throw(ArgumentError("route!: no method given for $(repr(pattern))"))
    node, names = _route_node!(r.root, String(pattern))
    for m in ms
        any(e -> e.method == m, node.entries) &&
            throw(ArgumentError("route!: $(m === nothing ? "*" : m) $(pattern) is already routed"))
    end
    for m in ms
        push!(node.entries, RouteEntry(m, handler, names))
        push!(r.routes, (m, String(pattern), handler))
    end
    r
end
route!(handler, r::Router, method::RouteMethods, pattern::AbstractString) = route!(r, method, pattern, handler)

function _route_node!(root::RouteNode, pattern::String)
    startswith(pattern, '/') || throw(ArgumentError("route!: pattern $(repr(pattern)) must start with /"))
    segs = split(pattern, '/')[2:end]
    !isempty(segs) && isempty(last(segs)) && pop!(segs)
    node, names = root, String[]
    for (k, s) in enumerate(segs)
        if s == "**"
            k == length(segs) || throw(ArgumentError("route!: ** must be the last segment of $(repr(pattern))"))
            node.tail === nothing && (node.tail = RouteNode())
            node = node.tail
            push!(names, "**")
        elseif s == "*"
            node.star === nothing && (node.star = RouteNode())
            node = node.star
            push!(names, "*")
        elseif startswith(s, ':')
            length(s) > 1 || throw(ArgumentError("route!: empty parameter name in $(repr(pattern))"))
            node.param === nothing && (node.param = RouteNode())
            node = node.param
            push!(names, String(s[2:end]))
        else
            key = _encode_literal(s)
            i = findfirst(p -> p.first == key, node.statics)
            if i === nothing
                child = RouteNode()
                push!(node.statics, key => child)
                length(node.statics) > 8 && (node.index = Dict(node.statics))
                node = child
            else
                node = node.statics[i].second
            end
        end
    end
    node, names
end

function _encode_literal(s::AbstractString)
    all(isascii, s) && return String(s)
    io = IOBuffer()
    for b in codeunits(s)
        b < 0x80 ? write(io, b) : print(io, '%', uppercase(string(b; base = 16, pad = 2)))
    end
    String(take!(io))
end

"""
    use!(router, middleware) -> router

Wrap every request `router` handles in `middleware`, a function that takes a
handler and returns a handler:

```julia
function middleware(next)
    return function (req)
        # before
        res = next(req)
        # after
        res
    end
end
```

Middleware added first runs first, outermost. It sees every request the
router gets, including those answered `404`, `405` or by the automatic
`OPTIONS` and `HEAD` handling. A route handler's `String` result reaches it
as a `Response` (`200`, `text/plain`), so middleware can set headers on any
result; other results (streams, files, WebSockets) are `Response`s already. For middleware on a single route, wrap its
handler: `route!(r, "GET", "/admin", auth(admin))`; `∘` composes several,
`(auth ∘ cors())(admin)`.

# Examples
```jldoctest
julia> r = Router();

julia> route!(r, "GET", "/", req -> Response(StatusCodes.OK, "home"));

julia> use!(r, next -> req -> (res = next(req); insert!(headers(res), "x-frame-options", "DENY"); res));

julia> headers(r(Request(Methods.GET, "/nope")))["x-frame-options"]
hv"DENY"
```
"""
function use!(r::Router, mw)
    push!(r.middleware, mw)
    r.app = foldr((m, h) -> m(h), r.middleware; init = req -> _as_response(_dispatch(r, req)))
    r
end

_as_response(res) = res isa AbstractString ? Response(StatusCodes.OK, String(res)) : res

"""
    mount!(router, prefix, sub::Router) -> router
    mount!(router, prefix, handler) -> router

Route requests under `prefix` to `sub` or `handler`.

With a [`Router`](@ref), each route of `sub` is added to `router` with
`prefix` in front of its pattern, its handler wrapped in the middleware of
`sub` (which see `String` results as `Response`s, as with [`use!`](@ref)).
The routes are copied: finish `sub` before mounting it. A request
under `prefix` that matches none of them is answered as `router` answers any
unmatched request, without the middleware of `sub`.

With any other handler, every request whose path is `prefix` or starts with
`prefix/`, whatever the method, is passed to `handler(req)` unchanged; the
rest of the path is [`route_param`](@ref)`(req, "**")`.

`prefix` may have parameters (`/users/:id`); it must start with `/`.

# Examples
```jldoctest
julia> api = Router();

julia> route!(api, "GET", "/users/:id", req -> "user " * route_param(req, "id"));

julia> app = Router();

julia> mount!(app, "/api/v1", api);

julia> app(Request(Methods.GET, "/api/v1/users/7"))
"user 7"
```
"""
function mount!(r::Router, prefix::AbstractString, sub::Router)
    p = rstrip(String(prefix), '/')
    for (m, pattern, h) in sub.routes
        wrapped = isempty(sub.middleware) ? h : foldr((mw, f) -> mw(f), sub.middleware; init = req -> _as_response(h(req)))
        route!(r, m === nothing ? "*" : m, pattern == "/" ? (isempty(p) ? "/" : p) : p * pattern, wrapped)
    end
    r
end
mount!(r::Router, prefix::AbstractString, handler) = route!(r, "*", rstrip(String(prefix), '/') * "/**", handler)

(r::Router)(req::Request) = (app = r.app; app === nothing ? _dispatch(r, req) : app(req))

const _RouteCaps = Union{Nothing,Vector{UnitRange{Int}}}

@inline function _route_entry(node::RouteNode, m::HttpMethod)
    any = nothing
    for e in node.entries
        em = e.method
        em === nothing ? (any === nothing && (any = e)) : (em == m && return e)
    end
    any
end

function _route_static(node::RouteNode, cu, i::Int, j::Int)
    n = j - i + 1
    idx = node.index
    if idx !== nothing
        return get(idx, SubString(cu.s, i, j), nothing)
    end
    for (k, child) in node.statics
        ncodeunits(k) == n || continue
        GC.@preserve k cu (ccall(:memcmp, Cint, (Ptr{UInt8}, Ptr{UInt8}, Csize_t), pointer(k), pointer(cu.s, i), n) == 0) &&
            return child
    end
    nothing
end

# The entry for method `m` of the best pattern matching the path from byte `i`
# (just after a '/'). When `caps` is a vector, the byte ranges the pattern
# captured are pushed to it, deepest first.
function _route_find(node::RouteNode, cu, i::Int, n::Int, m::HttpMethod, caps::_RouteCaps)::Union{Nothing,RouteEntry}
    if i > n
        e = _route_entry(node, m)
        e === nothing || return e
        t = node.tail
        t === nothing && return nothing
        e = _route_entry(t, m)
        e === nothing || caps === nothing || push!(caps, i:i-1)
        return e
    end
    j = i
    @inbounds while j <= n && cu[j] != UInt8('/')
        j += 1
    end
    next = j < n ? j + 1 : n + 1
    child = _route_static(node, cu, i, j - 1)
    if child !== nothing
        e = _route_find(child, cu, next, n, m, caps)
        e === nothing || return e
    end
    if j > i
        child = node.param
        if child !== nothing
            e = _route_find(child, cu, next, n, m, caps)
            e === nothing || (caps === nothing || push!(caps, i:j-1); return e)
        end
        child = node.star
        if child !== nothing
            e = _route_find(child, cu, next, n, m, caps)
            e === nothing || (caps === nothing || push!(caps, i:j-1); return e)
        end
    end
    t = node.tail
    t === nothing && return nothing
    e = _route_entry(t, m)
    e === nothing || caps === nothing || push!(caps, i:n)
    e
end

_route_methods!(out::Vector{String}, node::RouteNode) =
    foreach(e -> push!(out, e.method === nothing ? "*" : as_str(e.method)), node.entries)

function _route_allowed!(out::Vector{String}, node::RouteNode, cu, i::Int, n::Int)
    node.tail === nothing || _route_methods!(out, node.tail)
    i > n && return _route_methods!(out, node)
    j = something(findnext(==(UInt8('/')), cu, i), n + 1)
    next = j < n ? j + 1 : n + 1
    child = _route_static(node, cu, i, j - 1)
    child === nothing || _route_allowed!(out, child, cu, next, n)
    if j > i
        node.param === nothing || _route_allowed!(out, node.param, cu, next, n)
        node.star === nothing || _route_allowed!(out, node.star, cu, next, n)
    end
    out
end

struct RouteParams
    path::SubString{String}
    names::Vector{String}
    ranges::Vector{UnitRange{Int}}
end

function _dispatch(r::Router, req::Request)
    p = path(uri(req))
    s = p isa SubString{String} ? p : SubString(String(p))
    cu = codeunits(s)
    n = length(cu)
    m = method(req)
    if n == 0 || @inbounds(cu[1]) != UInt8('/')
        return _route_not_found(r, req)
    end
    e = _route_find(r.root, cu, 2, n, m, nothing)
    if e === nothing && m == Methods.HEAD
        m = Methods.GET
        e = _route_find(r.root, cu, 2, n, m, nothing)
    end
    e === nothing && return _route_miss(r, req, cu, n, method(req))
    isempty(e.names) || _route_capture!(r, req, s, cu, n, m, e)
    e.handler(req)
end

@noinline function _route_capture!(r::Router, req::Request, s, cu, n::Int, m::HttpMethod, e::RouteEntry)
    caps = UnitRange{Int}[]
    _route_find(r.root, cu, 2, n, m, caps)
    insert!(extensions(req), RouteParams(s, e.names, reverse!(caps)))
    nothing
end

@noinline function _route_miss(r::Router, req::Request, cu, n::Int, m::HttpMethod)
    found = unique!(_route_allowed!(String[], r.root, cu, 2, n))
    isempty(found) && return _route_not_found(r, req)
    "GET" in found && !("HEAD" in found) && push!(found, "HEAD")
    r.options && !("OPTIONS" in found) && push!(found, "OPTIONS")
    allow = join(sort!(filter!(!=("*"), found)), ", ")
    if r.options && m == Methods.OPTIONS
        return Response(StatusCodes.NO_CONTENT; headers = HeaderMap(header.ALLOW => allow))
    end
    Response(StatusCodes.METHOD_NOT_ALLOWED, "Method Not Allowed"; headers = HeaderMap(header.ALLOW => allow))
end

function _route_not_found(r::Router, req::Request)
    f = r.not_found
    f === nothing ? Response(StatusCodes.NOT_FOUND, "Not Found") : f(req)
end

"""
    route_param(req, name; default = nothing) -> Union{String,typeof(default)}

The value captured as `name` (a string or symbol) by the pattern of the
[`Router`](@ref) route that matched `req`, percent-decoded, or `default` when
the pattern has no such parameter. Wildcards are captured as `"*"` and `"**"`.

Decoding is [`percent_decode`](@ref): lenient and never throwing; `+` stays
`+`. An encoded `/` (`%2F`) becomes `/`, so a decoded `**` value may hold
`..` or `/` that were not path separators in the request: check it before
using it as a file path.

# Examples
```jldoctest
julia> r = Router();

julia> route!(r, "GET", "/files/:dir/**") do req
           route_param(req, :dir) * " | " * route_param(req, "**")
       end;

julia> r(Request(Methods.GET, "/files/my%20docs/a/b%2Fc.txt"))
"my docs | a/b/c.txt"
```
"""
function route_param(req::Request, name::Union{AbstractString,Symbol}; default = nothing)
    rp = get(extensions(req), RouteParams, nothing)
    rp === nothing && return default
    key = string(name)
    i = findlast(==(key), rp.names)
    i === nothing && return default
    rg = rp.ranges[i]
    percent_decode(SubString(rp.path.string, rp.path.offset + first(rg), rp.path.offset + last(rg)))
end

"""
    route_params(req) -> Dict{String,String}

Every parameter captured by the [`Router`](@ref) route that matched `req`,
percent-decoded as by [`route_param`](@ref). Empty when the route has none or
the request did not go through a router.

# Examples
```jldoctest
julia> r = Router();

julia> route!(r, "GET", "/users/:id/posts/:post", route_params);

julia> sort(collect(r(Request(Methods.GET, "/users/7/posts/caf%C3%A9"))))
2-element Vector{Pair{String, String}}:
   "id" => "7"
 "post" => "café"
```
"""
function route_params(req::Request)
    out = Dict{String,String}()
    rp = get(extensions(req), RouteParams, nothing)
    rp === nothing && return out
    for name in rp.names
        out[name] = route_param(req, name)
    end
    out
end

"""
    cors(; origin = "*", methods = nothing, headers = nothing, expose = nothing,
         credentials = false, max_age = 600)

Middleware (for [`use!`](@ref)) that adds CORS headers and answers preflight
requests.

- `origin`: `"*"` allows any origin; a string or a collection of strings
  allows those origins only (exact match with the `origin` request header),
  and the allowed origin is echoed back with `vary: origin`.
- `methods`, `headers`: what a preflight answer allows, as strings or
  collections of strings. `nothing` echoes what the preflight asks for.
- `expose`: response headers the browser lets scripts read.
- `credentials`: sends `access-control-allow-credentials: true`; with
  `origin = "*"` the request's origin is echoed instead of `*`, as the
  standard requires.
- `max_age`: seconds a browser may cache a preflight answer.

A preflight (`OPTIONS` with `origin` and `access-control-request-method`) is
answered `204` without calling the handler. Other requests are passed on, and
the headers are added to the response when it is a [`Response`](@ref); a
`String` result is turned into one first. A request from an origin that is
not allowed is passed on without CORS headers, so the browser blocks it.

# Examples
```jldoctest
julia> r = Router();

julia> route!(r, "GET", "/data", req -> "data");

julia> use!(r, cors(origin = "https://app.example"));

julia> res = r(Request(; uri = "/data", headers = HeaderMap("origin" => "https://app.example")));

julia> headers(res)["access-control-allow-origin"]
hv"https://app.example"
```
"""
function cors(; origin = "*", methods = nothing, headers = nothing, expose = nothing,
              credentials::Bool = false, max_age::Integer = 600)
    anyorigin = origin == "*"
    allowed = anyorigin ? Set{String}() : Set{String}(origin isa AbstractString ? (origin,) : origin)
    list(x) = x === nothing ? nothing : x isa AbstractString ? String(x) : join(x, ", ")
    allow_methods, allow_headers, expose_headers = list(methods), list(headers), list(expose)
    function (next)
        function (req)
            h = HttpTypes.headers(req)
            o = get(h, "origin", nothing)
            o === nothing && return next(req)
            os = String(as_str(o))
            anyorigin || os in allowed || return next(req)
            echo = !anyorigin || credentials
            out = HeaderMap(header.ACCESS_CONTROL_ALLOW_ORIGIN => echo ? os : "*")
            echo && append!(out, header.VARY, "origin")
            credentials && append!(out, header.ACCESS_CONTROL_ALLOW_CREDENTIALS, "true")
            rm = get(h, "access-control-request-method", nothing)
            if method(req) == Methods.OPTIONS && rm !== nothing
                append!(out, header.ACCESS_CONTROL_ALLOW_METHODS, something(allow_methods, String(as_str(rm))))
                rh = something(allow_headers, Some(get(h, "access-control-request-headers", nothing)))
                rh === nothing || append!(out, header.ACCESS_CONTROL_ALLOW_HEADERS, rh isa String ? rh : String(as_str(rh)))
                append!(out, header.ACCESS_CONTROL_MAX_AGE, string(max_age))
                return Response(StatusCodes.NO_CONTENT; headers = out)
            end
            expose_headers === nothing || append!(out, header.ACCESS_CONTROL_EXPOSE_HEADERS, expose_headers)
            res = next(req)
            res isa AbstractString && (res = Response(StatusCodes.OK, String(res)))
            if res isa Response
                rhs = HttpTypes.headers(res)
                for (k, v) in out
                    append!(rhs, k, v)
                end
            end
            res
        end
    end
end

"""
    access_log(io::IO = stderr)

Middleware (for [`use!`](@ref)) that writes one line per request to `io`
after the handler returns: client address, method, target, status and the
time the handler took.

```
127.0.0.1 GET /users/7 200 0.08ms
```

A handler that throws is logged with status `500` and the error is passed
on. The line is written with one `write` call, so lines from different
threads do not mix.
"""
function access_log(io::IO = stderr)
    function (next)
        function (req)
            t0 = time_ns()
            code = 500
            try
                res = next(req)
                code = res isa Response ? Int(status(res).code) : 200
                return res
            finally
                ms = (time_ns() - t0) / 1e6
                a = client_address(req)
                line = string(a === nothing ? "-" : a.ip, ' ', as_str(method(req)), ' ', uri(req), ' ', code, ' ',
                              round(ms; digits = 2), "ms\n")
                write(io, line)
            end
        end
    end
end

precompile(_dispatch, (Router, Request{String}))
precompile(_route_miss, (Router, Request{String}, Base.CodeUnits{UInt8,SubString{String}}, Int, HttpMethod))
