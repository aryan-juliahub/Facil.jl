# [Routing](@id routing-guide)

This page shows how to send requests to different code by method and path
with Facil's [`Router`](@ref): routes with path parameters (plain, typed or
matched by a regular expression), what the router answers on its own (`404`,
`405`, `HEAD`, `OPTIONS`), middleware, route groups, and mounting one router
inside another. It ends with routing by hand, for a
handful of routes, and with what is known about router packages.

## A router

A [`Router`](@ref) is a handler, so it goes to [`serve`](@ref) as it is. Add
routes with [`route!`](@ref)`(router, method, pattern, handler)`; a handler
reads the parameters of its pattern with [`route_param`](@ref):

```@eval
Main.example("routing_router.jl", "routes")
```

```sh
$ curl http://127.0.0.1:8080/users/1
ada
$ curl http://127.0.0.1:8080/users/2/posts/5
post 5 of user 2
$ curl -i -X PUT http://127.0.0.1:8080/users/2 | grep -i -e '^HTTP' -e allow
HTTP/1.1 405 Method Not Allowed
allow:DELETE, GET, HEAD, OPTIONS
```

Route handlers are ordinary Facil handlers: they take the request and return a
[`Response`](@ref), a `String`, or what [`stream`](@ref), [`sse`](@ref),
[`sendfile`](@ref) or [`websocket`](@ref) returns. One that throws gives a
`500`, as anywhere else. The `do` form puts the handler first, and the method
may be a vector (`["PUT", "PATCH"]`) or `"*"` for every method.

### Patterns

| Pattern | Matches | Captures |
|:--|:--|:--|
| `/users` | `/users`, `/users/` | |
| `/users/:id` | `/users/7`, `/users/ada` | `route_param(req, "id")` |
| `/users/:id::Int` | `/users/7`, `/users/-3`, not `/users/ada` | `route_param(Int, req, "id")` |
| `/items/:id::UUID` | `/items/123e4567-e89b-12d3-a456-426614174000` | `route_param(Base.UUID, req, "id")` |
| `/archive/:year([0-9]{4})` | `/archive/2026`, not `/archive/26` | `route_param(req, "year")` |
| `/users/*/posts` | `/users/7/posts` | `route_param(req, "*")` |
| `/files/**` | `/files`, `/files/a`, `/files/a/b.txt` | `route_param(req, "**")`, the rest of the path |

- **Precedence.** When several patterns match, a literal segment wins over a
  typed or regex parameter, which wins over `:name`, which wins over `*`,
  which wins over `**`, segment by segment from the left. Registration order
  does not matter: `/users/me` beats `/users/:id` whichever was added first.
  The one exception is between typed and regex parameters at the same
  place, where the one added first is tried first. A pattern without a handler for the
  method gives way to the next one that has one, so `GET /users/new` and
  `DELETE /users/:id` both work for `/users/new`.
- **Raw path.** Patterns are matched against `path(uri(req))`, before
  percent-decoding, without the query. `/users/%37` is the parameter `"7"`,
  but it does not match a literal `/users/7`. Non-ASCII characters in a
  literal segment are stored percent-encoded, as browsers send them.
- **Slashes.** One trailing slash is ignored (`/users/` is `/users`). Empty
  segments are not: `//users` and `/users//7` match only a `**` pattern.
- **Parameters are decoded** by [`percent_decode`](@ref) when you read them,
  and are always strings: parse and validate them in the route
  (`tryparse(Int, route_param(req, "id"))`). [`route_params`](@ref) gives
  them all as a `Dict`. A decoded `**` value can hold `..` or a `/` that was
  `%2F`; check it before you use it as a file path.
- **Mistakes throw.** Adding the same method and pattern twice is an
  `ArgumentError`, as are a pattern without a leading `/`, `**` before the
  last segment, an unknown parameter type and an invalid regular expression.

### Typed and regex parameters

A parameter can say what it accepts. A segment that does not fit is not an
error: the route simply does not match, and the request goes to the next
route that does, or gets a `404`.

```@eval
Main.example("routing_groups.jl", "typed")
```

```sh
$ curl http://127.0.0.1:8080/users/42
user number 42
$ curl http://127.0.0.1:8080/users/ada
user named ada
$ curl http://127.0.0.1:8080/archive/2026/12
posts of 2026-12
$ curl -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/archive/2026/13
404
```

- `:name::Int` accepts a decimal integer that fits an `Int`: digits with an
  optional `-`. `:name::UUID` accepts the 36-character form of a UUID.
  These are the two types; for anything else there is a regex.
- [`route_param`](@ref)`(Int, req, "id")` returns the value parsed. For a
  parameter declared `::Int` it cannot fail, so the handler needs no check.
  It works for any type with a `parse` method, on any parameter:
  `route_param(Float64, req, "lat")` throws for a value that is not a number.
- `:name(regex)` accepts a segment the regular expression matches from start
  to end. It is matched against the raw segment, before percent-decoding,
  and cannot contain `/`, because a pattern is split into segments first.
- Keep the expressions simple. They run on input clients choose, and an
  expression with nested repetition (`(a+)+`) can be made to take a very
  long time.

### What the router answers itself

| Request | Answer |
|:--|:--|
| no pattern matches the path | `404` with the body `Not Found`, or `not_found(req)` if you passed `Router(; not_found)` |
| a pattern matches, none for this method | `405` with an `allow` header listing the methods that would work |
| `HEAD`, and the route has no `HEAD` handler | the `GET` handler; Facil sends the head without the body |
| `OPTIONS`, and the route has no `OPTIONS` handler | `204` with an `allow` header; `Router(; options = false)` turns this off |

A router also routes requests you call it with directly, which is how you
test one (see [Testing handlers](testing-handlers.md)):

```@example routing
using Facil

r = Router()
route!(r, "GET", "/users/:id", req -> "user " * route_param(req, "id"))
r(Request(Methods.GET, "/users/42")), status(r(Request(Methods.POST, "/users/42")))
```

Change a router before it serves requests. Adding routes while it routes
requests on other threads is not safe.

## Middleware

Middleware is a function that takes a handler and returns a handler. It can
answer the request itself, change it before the route sees it, or change the
response after:

```@eval
Main.example("routing_middleware.jl", "auth")
```

```@eval
Main.example("routing_middleware.jl", "timing")
```

Wrap one route by calling the middleware on its handler, as the `/admin`
route below does; `∘` composes several (`(auth ∘ audit)(handler)`). Add
middleware for every route of a router with [`use!`](@ref):

```@eval
Main.example("routing_middleware.jl", "app")
```

```sh
$ curl -i -H 'Authorization: Bearer secret' http://127.0.0.1:8080/admin
HTTP/1.1 200 OK
connection:keep-alive
server-timing:app;dur=0.011
content-type:text/plain; charset=utf-8
...

admin area
```

- Middleware added first runs first: here `access_log` sees the request
  before `cors` does, and the response after it.
- Router middleware sees every request the router gets, `404`s and `405`s
  included.
- Inside a router with middleware, a route's `String` result reaches the
  middleware as a `Response`, so `insert!(headers(res), ...)` works on any
  result. Middleware you put on one route by hand gets what the handler
  returned; check `res isa Response` there.

Two are built in. [`cors`](@ref) answers CORS preflight requests and adds
`access-control-*` headers for the origins you allow. [`access_log`](@ref)
writes one line per request to stderr:

```text
127.0.0.1 GET /admin 401 0.02ms
```

## Groups

[`group!`](@ref) adds routes that share a prefix and, optionally,
middleware. Its block gets a router to add the group's routes to, written
without the prefix; groups nest:

```@eval
Main.example("routing_groups.jl", "groups")
```

```sh
$ curl http://127.0.0.1:8080/api/v1/orders/7
key required
$ curl -H 'X-API-Key: k-123' http://127.0.0.1:8080/api/v1/admin/stats
42 orders
```

A group is a sub-router that is mounted when the block ends, so the rules
of [Mounting](#Mounting) apply: the group's middleware wraps its routes
only, and a path under the prefix that matches none of them is answered by
the outer router.

## Mounting

[`mount!`](@ref) puts the routes of another router under a prefix. The
prefix may have parameters, and the mounted routes read them like their own:

```@eval
Main.example("routing_mount.jl", "mount")
```

```sh
$ curl http://127.0.0.1:8080/orgs/acme/users/7
user 7 of acme
$ curl http://127.0.0.1:8080/orgs/umbrella/users/7
no such org
$ curl http://127.0.0.1:8080/assets/css/site.css
asset css/site.css
```

- The routes are copied into the outer router when you mount, each wrapped
  in the middleware of the mounted router. Finish a router before you mount
  it.
- The middleware of the mounted router runs only for its routes. A path under
  the prefix that matches none of them is answered by the outer router
  (`404`).
- Mounting a handler that is not a `Router` passes every request under the
  prefix to it, whatever the method, with the rest of the path in
  `route_param(req, "**")`.

## Streams, events and WebSockets

A route may return any Facil response: what [`stream`](@ref), [`sse`](@ref),
[`sendfile`](@ref) and [`websocket`](@ref) return are values like any other,
and middleware may add headers to them before they are sent:

```julia
route!(app, "GET", "/events/:topic") do req
    topic = route_param(req, "topic")
    sse(req) do s
        write_event(s, "subscribed to $topic")
    end
end
route!(app, "GET", "/ws", req -> websocket(req; on_message = (ws, msg) -> send(ws, msg)))
```

## Cost

Routes are kept in a tree with one level per path segment, and a lookup walks
the raw path once, trying literal children before parameters. With 50 routes,
on the Apple M-series machine of the [benchmarks](../reference/benchmarks.md),
a literal route is found and called in about 40 ns without allocating; a route
with parameters takes about 100 ns and allocates the captured ranges, which
[`route_param`](@ref) decodes only when called. `bench/router/lookup.jl`
measures it on your machine.
In the tiny-reply server benchmark (one thread, inline handlers,
`bench/router/run.sh`), a 20-route router served as many requests per second
as a bare handler, on a literal route and on a route with a parameter: the
medians of three runs were within 0.5% of each other, less than the
run-to-run noise.

## Routing by hand

For a handful of routes, a handler can compare [`method`](@ref)`(req)` and
[`path`](@ref)`(uri(req))` itself:

```@eval
Main.example("routing_branch.jl")
```

What to keep in mind when you route by hand:

- `path(uri(req))` has no query string, so `/?x=1` matches `"/"`. It is **not
  percent-decoded** and not normalised: `/users/7/`, `//users/7` and
  `/users/%37` are three different strings, none equal to `/users/7`.
- `HEAD` is its own method: the app above answers `HEAD /` with 405. Accept it
  wherever you accept `GET` if you want it answered.
- Tell "no such path" (404) from "wrong method for this path" (405 with an
  `allow` header). Clients and proxies treat them differently.

For exact paths only, a `Dict` keyed by method and path is a constant-time
router:

```@example routing
const ROUTES = Dict(
    (Methods.GET, "/health") => req -> Response(StatusCodes.OK, "ok\n"),
    (Methods.POST, "/jobs") => req -> Response(StatusCodes.ACCEPTED),
)

function app(req)
    handler = get(ROUTES, (method(req), path(uri(req))), nothing)
    handler === nothing ? Response(StatusCodes.NOT_FOUND, "not found\n") : handler(req)
end

status(app(Request(Methods.GET, "/health"))), status(app(Request(Methods.GET, "/nope")))
```

## Router packages

Facil handlers take an HTTPTypes [`Request`](@ref), not an `HTTP.Request`, and
no registered router package is built on HTTPTypes yet. The web frameworks and
routers in Julia's General registry that we looked at (Oxygen, Genie, Mux,
Bukdu, Bonsai, Merly, Dance, Pages and Toolips, in November 2026) all depend on
HTTP.jl and route `HTTP.Request` values through HTTP.jl's server, as does
`HTTP.Router` itself. None of them works as a Facil handler today.

If you are moving an application from HTTP.jl, see
[Coming from HTTP.jl](from-http-jl.md): `HTTP.register!` maps to
[`route!`](@ref) and `HTTP.getparams` to [`route_params`](@ref).

## See also

- [Reading requests](requests.md) for paths, queries and headers.
- [JSON](json.md) and the [tutorial](../getting-started/tutorial.md) for a
  JSON API.
- [Testing handlers](testing-handlers.md) for calling handlers and routers without a server.
- API: [Routing](../api/router.md), [`method`](@ref), [`path`](@ref),
  [`Methods`](@ref), [`StatusCodes`](@ref).
