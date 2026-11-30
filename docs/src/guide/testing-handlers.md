# [Testing handlers](@id testing-handlers-guide)

This page shows how to test a handler or a [`Router`](@ref) without starting a
server: build the request the server would pass with
[`Facil.test_request`](@ref), or call the handler and get the response a
client would see with [`Facil.test_response`](@ref). For tests against a real
server see [Testing a Facil app](testing.md).

| You want | Call |
|---|---|
| the response of a handler or router | `Facil.test_response(app, "POST", "/users/7?x=1", "body"; headers, cookies)` |
| a request to pass to one handler | `Facil.test_request("POST", "/users/7", "body"; headers, cookies, route_params)` |
| the server's kind of request from one you built | `Facil.test_request(req)` |

Neither function is exported; write the `Facil.` prefix.

## The handler under test

```@eval
Main.example("testing_handlers.jl", "app")
```

## Why not `Request(...)` alone

A handler on a server always receives a `Request{String}`: the body is `""`
when the client sent none. The `Request` constructor is more general (it comes
from HTTPTypes, which describes any HTTP message), so a request built by hand
differs in three ways:

| Built by hand | What the handler sees | On a server |
|---|---|---|
| `Request(Methods.GET, "/x")` | a `Request{Nothing}`, `body(req) === nothing` | `Request{String}`, `body(req) == ""` |
| `Request("POST", "/x", bytes)` | a `Request{Vector{UInt8}}` | `Request{String}` |
| any request passed straight to a route's handler | [`route_param`](@ref) returns `nothing` | the router set the parameters |

```@eval
Main.example("testing_handlers.jl", "friction")
```

Query parameters, cookies and headers are read from the request itself, so
[`query_param`](@ref), [`cookies`](@ref) and `headers(req)` work on any
request.

## Test through the router

`Facil.test_response(app, method, target, body = ""; headers, cookies)` builds
the request, calls `app` with it, and returns a [`Response`](@ref). `app` is
whatever you give to [`serve`](@ref). With a router, the whole of it runs:
matching, path parameters, middleware, and its own `404` and `405` answers.

```@eval
Main.example("testing_handlers.jl", "router")
```

The response is the one a client would get:

- a handler that returns a `String` gives a `200` response;
- `content-length` is set, and `content-type` when a non-empty body has none,
  as the server sets them;
- `body(res)` is what the handler put in: a `String`, or a `Vector{UInt8}`
  from [`json_response`](@ref) (hence `String(copy(body(res)))` above).

An exception in the handler is not turned into a `500`: it propagates, so the
test fails with the handler's own stack trace.

## Test one handler

To call a route's handler directly, build the request with
`Facil.test_request` and give the parameters the router would have captured
as `route_params`:

```@eval
Main.example("testing_handlers.jl", "direct")
```

`cookies = ["sid" => "abc"]` is short for the header `"cookie" => "sid=abc"`.
The body may be a string, a byte vector or `nothing`; the request always
carries a `String`.

## Requests you already have

`Facil.test_request(req)` converts a request built with the `Request`
constructor, and `Facil.test_response(app, req)` does that before the call:

```@eval
Main.example("testing_handlers.jl", "convert")
```

## What this does not cover

No server runs, so nothing the server does is tested:

- limits (`max_body_size`, `max_header_size`), time-outs and `before_body`;
- compression, `HEAD` answered without a body, the `date` header;
- the content of [`stream`](@ref), [`sse`](@ref) and [`sendfile`](@ref)
  responses and WebSocket upgrades. `test_response` returns these results
  unchanged; their bytes are produced by the server;
- the connection: [`client_address`](@ref) and
  [`client_certificate`](@ref) return `nothing`, [`isconnected`](@ref) is
  `true`.

Test those against a real server on port `0`, as
[Testing a Facil app](testing.md#End-to-end-tests:-a-real-server) shows.

## See also

- [Testing a Facil app](testing.md): end-to-end tests and WebSocket code.
- [Routing](routing.md).
- API: [`Facil.test_request`](@ref), [`Facil.test_response`](@ref).
