mutable struct RouteEntry
    method::Union{HTTPMethod,Nothing}
    handler::Any
    names::Vector{String}
end

# What a constrained parameter (`:id::Int`, `:slug([a-z]+)`) accepts.
struct SegmentCheck
    key::String
    kind::Int
    re::Union{Nothing,Regex}
end

const CHECK_INT, CHECK_UUID, CHECK_REGEX = 1, 2, 3

mutable struct RouteNode
    statics::Vector{Pair{String,RouteNode}}
    index::Union{Nothing,Dict{String,RouteNode}}
    checks::Union{Nothing,Vector{Pair{SegmentCheck,RouteNode}}}
    param::Union{Nothing,RouteNode}
    star::Union{Nothing,RouteNode}
    tail::Union{Nothing,RouteNode}
    entries::Vector{RouteEntry}
end
RouteNode() = RouteNode(Pair{String,RouteNode}[], nothing, nothing, nothing, nothing, nothing, RouteEntry[])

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
- `:name::Int` matches a segment that is a decimal integer that fits an
  `Int` (`42`, `-7`), and `:name::UUID` one that is a UUID
  (`123e4567-e89b-12d3-a456-426614174000`); a segment that is neither does
  not match, so the request falls through to another route or a `404`.
  [`route_param`](@ref)`(Int, req, "name")` reads the value parsed;
- `:name(regex)` matches a segment that the regular expression matches from
  its first to its last character, such as `:year([0-9]{4})` or
  `:file(.+\\.png)`. The expression sees the raw segment and cannot
  contain `/`;
- `*` matches any one non-empty segment and captures it as `"*"`;
- `**`, only as the last segment, matches the rest of the path, zero or more
  segments, and captures it as `"**"`.

When several patterns match a path, a literal segment wins over a typed or
regex parameter (the one added first, when several accept the segment),
which wins over `:name`, which wins over `*`, which wins over `**`, segment
by segment from the left. A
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
    routes::Vector{Tuple{Union{HTTPMethod,Nothing},String,Any}}
    middleware::Vector{Any}
    app::Any
    not_found::Any
    options::Bool
end

Router(; not_found = nothing, options::Bool = true) =
    Router(RouteNode(), Tuple{Union{HTTPMethod,Nothing},String,Any}[], Any[], nothing, not_found, options)

function Base.show(io::IO, r::Router)
    n, m = length(r.routes), length(r.middleware)
    print(io, "Router(", n, n == 1 ? " route" : " routes")
    m > 0 && print(io, ", ", m, " middleware")
    print(io, ")")
end

const RouteMethods = Union{AbstractString,HTTPMethod,AbstractVector,Tuple}

_route_methods(m::HTTPMethod) = (m,)
_route_methods(m::AbstractString) = m == "*" ? (nothing,) : (HTTPMethod(m),)
_route_methods(ms::Union{AbstractVector,Tuple}) = Tuple(Iterators.flatten(map(_route_methods, ms)))

"""
    route!(router, method, pattern, handler) -> router
    route!(handler, router, method, pattern) -> router

Call `handler(req)` for requests whose method is `method` and whose path
matches `pattern` (see [`Router`](@ref) for the pattern rules).

`method` is a string (`"GET"`), an [`HTTPMethod`](@ref HTTPTypes.HTTPMethod)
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
last segment, an empty `:` name, a parameter type other than `Int` and
`UUID`, an invalid regular expression or one with a `/`, or when the same
method and pattern were already added.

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
            name, check = _route_param_spec(s, pattern)
            if check === nothing
                node.param === nothing && (node.param = RouteNode())
                node = node.param
            else
                node.checks === nothing && (node.checks = Pair{SegmentCheck,RouteNode}[])
                i = findfirst(p -> p.first.key == check.key, node.checks)
                i === nothing && push!(node.checks, check => RouteNode())
                node = node.checks[something(i, length(node.checks))].second
            end
            push!(names, name)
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

# The name and the constraint of a `:name`, `:name::Type` or `:name(regex)` segment.
function _route_param_spec(s::AbstractString, pattern::String)
    bad(msg) = throw(ArgumentError("route!: $msg in $(repr(pattern))"))
    spec = SubString(s, 2)
    open, colons = findfirst('(', spec), findfirst("::", spec)
    if open !== nothing && (colons === nothing || open < first(colons))
        endswith(spec, ')') || bad("a parameter's regex must end its segment and cannot contain /")
        name, src = String(SubString(spec, 1, open - 1)), String(SubString(spec, open + 1, lastindex(spec) - 1))
        isempty(name) && bad("empty parameter name")
        re = try
            Regex("\\A(?:" * src * ")\\z")
        catch
            bad("invalid regex $(repr(src))")
        end
        return name, SegmentCheck("(" * src * ")", CHECK_REGEX, re)
    elseif colons !== nothing
        name, T = String(SubString(spec, 1, first(colons) - 1)), SubString(spec, last(colons) + 1)
        isempty(name) && bad("empty parameter name")
        T == "Int" && return name, SegmentCheck("::Int", CHECK_INT, nothing)
        T == "UUID" && return name, SegmentCheck("::UUID", CHECK_UUID, nothing)
        bad("unknown parameter type $(repr(String(T))) (Int and UUID are supported; use a regex for others)")
    end
    isempty(spec) && bad("empty parameter name")
    String(spec), nothing
end

@inline _digit(b::UInt8) = UInt8('0') <= b <= UInt8('9')
@inline _hexdigit(b::UInt8) = _digit(b) | (UInt8('a') <= b <= UInt8('f')) | (UInt8('A') <= b <= UInt8('F'))

# Whether bytes `i:j` of the path satisfy `c`.
function _segment_ok(c::SegmentCheck, cu, i::Int, j::Int)
    if c.kind == CHECK_INT
        a = @inbounds(cu[i]) == UInt8('-') ? i + 1 : i
        a > j && return false
        @inbounds for k in a:j
            _digit(cu[k]) || return false
        end
        return j - a < 18 || tryparse(Int, SubString(cu.s, i, j)) !== nothing
    elseif c.kind == CHECK_UUID
        j - i == 35 || return false
        @inbounds for k in 0:35
            b = cu[i+k]
            (k == 8 || k == 13 || k == 18 || k == 23) ? (b == UInt8('-') || return false) : (_hexdigit(b) || return false)
        end
        return true
    end
    occursin(c.re::Regex, SubString(cu.s, i, thisind(cu.s, j)))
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

"""
    group!(f, router, prefix, middleware...) -> router

Add a group of routes that share a path `prefix` and, optionally,
middleware. `f` gets a new [`Router`](@ref) to add the routes to, written
without the prefix; they are then mounted on `router` under `prefix` (see
[`mount!`](@ref)), each wrapped in `middleware`, first one outermost.

It is a shorter way to write a sub-router and mount it. Groups nest, and
inside `f` the group is a router like any other: [`use!`](@ref) on it adds
middleware for the group's routes only. `prefix` may have parameters.

As with `mount!`, the group's middleware wraps the group's routes: a request
under `prefix` that matches none of them is answered by `router` without it.

# Examples
```jldoctest
julia> app = Router();

julia> key(next) = req -> haskey(headers(req), "x-api-key") ? next(req) : Response(StatusCodes.UNAUTHORIZED);

julia> group!(app, "/api/v1", key) do api
           route!(api, "GET", "/users/:id::Int", req -> "user " * route_param(req, "id"))
           group!(api, "/admin") do admin
               route!(admin, "GET", "/stats", req -> "stats")
           end
       end;

julia> status(app(Request(Methods.GET, "/api/v1/users/7")))
StatusCodes.UNAUTHORIZED

julia> body(app(Request(; uri = "/api/v1/admin/stats", headers = HeaderMap("x-api-key" => "k"))))
"stats"
```
"""
function group!(f, r::Router, prefix::AbstractString, middleware...)
    g = Router()
    foreach(mw -> use!(g, mw), middleware)
    f(g)
    mount!(r, prefix, g)
end

(r::Router)(req::Request) = (app = r.app; app === nothing ? _dispatch(r, req) : app(req))

const _RouteCaps = Union{Nothing,Vector{UnitRange{Int}}}

@inline function _route_entry(node::RouteNode, m::HTTPMethod)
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
        return get(idx, SubString(cu.s, i, thisind(cu.s, j)), nothing)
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
function _route_find(node::RouteNode, cu, i::Int, n::Int, m::HTTPMethod, caps::_RouteCaps)::Union{Nothing,RouteEntry}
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
        checks = node.checks
        if checks !== nothing
            for (check, child) in checks
                _segment_ok(check, cu, i, j - 1) || continue
                e = _route_find(child, cu, next, n, m, caps)
                e === nothing || (caps === nothing || push!(caps, i:j-1); return e)
            end
        end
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
        if node.checks !== nothing
            for (check, child) in node.checks
                _segment_ok(check, cu, i, j - 1) && _route_allowed!(out, child, cu, next, n)
            end
        end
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

@noinline function _route_capture!(r::Router, req::Request, s, cu, n::Int, m::HTTPMethod, e::RouteEntry)
    caps = UnitRange{Int}[]
    _route_find(r.root, cu, 2, n, m, caps)
    insert!(extensions(req), RouteParams(s, e.names, reverse!(caps)))
    nothing
end

@noinline function _route_miss(r::Router, req::Request, cu, n::Int, m::HTTPMethod)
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
    str = rp.path.string
    percent_decode(SubString(str, rp.path.offset + first(rg), thisind(str, rp.path.offset + last(rg))))
end

"""
    route_param(T::Type, req, name; default = nothing) -> Union{T,typeof(default)}

The parameter `name` parsed as a `T` with `parse(T, value)`, or `default`
when the pattern has no such parameter. For a parameter the pattern declared
as `:name::Int` or `:name::UUID`, parsing as that type cannot fail: the
route only matched because the segment is one.

# Throws
What `parse` throws (an `ArgumentError`) when the value is not a `T`, which
can only happen for a parameter the pattern did not constrain.

# Examples
```jldoctest
julia> r = Router();

julia> route!(r, "GET", "/users/:id::Int", req -> "user number " * string(route_param(Int, req, "id") + 1));

julia> route!(r, "GET", "/users/:name", req -> "user named " * route_param(req, "name"));

julia> r(Request(Methods.GET, "/users/41")), r(Request(Methods.GET, "/users/ada"))
("user number 42", "user named ada")
```
"""
function route_param(::Type{T}, req::Request, name::Union{AbstractString,Symbol}; default = nothing) where {T}
    v = route_param(req, name)
    v === nothing ? default : parse(T, v)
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
            h = HTTPTypes.headers(req)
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
                rhs = HTTPTypes.headers(res)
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
precompile(_route_miss, (Router, Request{String}, Base.CodeUnits{UInt8,SubString{String}}, Int, HTTPMethod))
