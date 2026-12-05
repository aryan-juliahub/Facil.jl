# [Stopping work when the client leaves](@id cancellation-guide)

A client can give up before its answer is ready: a browser tab is closed, a
proxy times out, a script is interrupted. This page shows how a handler
learns of it and stops: [`isconnected`](@ref), [`cancel_token`](@ref) with
[`iscancelled`](@ref), [`wait`](@ref Base.wait(::CancelToken)) and
[`on_cancel`](@ref), and [`on_disconnect`](@ref).

Facil never stops a handler for you. It only tells: the handler decides
where stopping is safe. A handler that does not ask runs to its end and its
response is discarded.

## Which call to use

| You want to | Use | Works in |
|:--|:--|:--|
| ask once in a while, between pieces of work | [`isconnected`](@ref)`(req)` | task and inline handlers |
| check in a hot loop, or pass "should I stop?" down to other code | `token = `[`cancel_token`](@ref)`(req)`, then [`iscancelled`](@ref)`(token)` | task and inline handlers |
| sleep, but wake when the client leaves | [`wait`](@ref Base.wait(::CancelToken))`(token; timeout = seconds)` | task handlers |
| run cleanup the moment it happens (kill a process, close a channel) | [`on_cancel`](@ref)`(f, token)` or [`on_disconnect`](@ref)`(f, req)` | task handlers |
| the same inside a streamed response or event stream | [`cancel_token`](@ref)`(io)` | `stream` and `sse` bodies |

## A complete program

```@eval
Main.example("cancellation_report.jl")
```

```sh
$ curl --max-time 0.5 http://127.0.0.1:8080/report
$ curl http://127.0.0.1:8080/stopped
1 report(s) stopped
$ curl http://127.0.0.1:8080/wait
waited
```

- `build_report` knows nothing about HTTP. It takes the token and asks
  [`iscancelled`](@ref) between steps, which costs one atomic read.
- [`on_cancel`](@ref) runs its function on a task of its own, once, when the
  client goes away. It never runs for a request that was answered while the
  client was still there.
- `wait(token; timeout = 5)` returns `true` as soon as the client leaves and
  `false` after five seconds otherwise.
- The response returned for a client that left is discarded. Any response
  will do; `503` keeps access logs honest.

## The token

[`cancel_token`](@ref)`(req)` returns the request's [`CancelToken`](@ref);
every call for the same request returns the same one. It is set at most once
and never reset, and any task or thread may read it, so it can be handed to
worker tasks, stored in a job record, or closed over.

A token is a plain Julia value. Code that takes one can be tested without a
server: `CancelToken()` makes a token that nothing sets, and the token of a
request built with [`Facil.test_request`](@ref) is never set either.

To stop something that cannot poll, hang a callback on the token:

```julia
serve!(8080) do req
    rows = Channel{String}(64)
    on_cancel(() -> close(rows), cancel_token(req))   # unblocks the producer
    Threads.@spawn produce_rows!(rows)
    collect_report(rows)
end
```

## What counts as gone

- The client **reset** its connection, or the server closed it
  ([`close(server)`](@ref Base.close(::Server)) included).
- The client **closed** its connection. TCP cannot tell that from a client
  that only finished sending (a half-close) and still waits for the answer,
  so for an HTTP/1.1 request Facil sends one `100 Continue` interim
  response, which every HTTP/1.1 client skips. A client that closed answers
  it with a reset; one that half-closed stays connected and gets its reply.
  HTTP/1.0 and upgrade requests cannot be sent an interim response: for
  them only a reset counts.
- Over **HTTP/2**, the client reset the request's stream (browsers do this
  when a page is left), or the connection ended. A reset stream sets only
  the token of its own request; the other requests of the connection go on.
  A connection that ends sets them all.

A task handler's connection is checked every 200 ms once something watches
it, so the token is set, and `isconnected` turns `false`, within about half
a second. A request nobody asks about is not watched and costs nothing.

## Inline handlers

An inline handler holds the reactor thread, so nothing can run beside it: no
callback, no timer. It can still ask. [`isconnected`](@ref)`(req)` and
[`iscancelled`](@ref) of the request's token look at the connection
themselves, with one system call per check:

```julia
serve!(8080; inline = true) do req
    token = cancel_token(req)
    total = 0
    for chunk in 1:1_000
        iscancelled(token) && return Response(StatusCodes.SERVICE_UNAVAILABLE)
        total += crunch(chunk)
    end
    string(total)
end
```

- Check between pieces of work, not on every iteration of a tight loop: a
  check there is a system call (about a microsecond), not an atomic read.
- `wait(token)` throws an `ArgumentError` on the reactor thread, since
  waiting there would stop the server. [`on_cancel`](@ref) callbacks run
  after the `iscancelled` call that found the client gone;
  [`on_disconnect`](@ref) does nothing.
- Over HTTP/2 an inline handler sees its connection end, but not a reset of
  its own stream: the reset is a frame the occupied reactor thread has not
  read yet.
- Long work belongs in a task handler anyway. See
  [Handlers and concurrency](handlers.md).

## Streamed responses and event streams

Inside [`stream`](@ref) and [`sse`](@ref), [`cancel_token`](@ref)`(io)` is
set the moment the client goes away, without the half-second delay: the
connection is being read and written. It is the same signal as
`isopen(io) == false`, in a form that can be waited on:

```julia
sse(req) do s
    token = cancel_token(s)
    while !wait(token; timeout = 15)      # true once the client left
        write_event(s; data = snapshot())
    end
end
```

A token taken from the request stays valid in the body: the handler's
`cancel_token(req)` and the body's `cancel_token(io)` are the same token. A
body that ends by itself does not set it.

This holds for a body function that runs on a task, which is the default
except on a server with inline handlers. There, pass `spawn = true` to
[`stream`](@ref): a body function on the reactor thread learns of a gone
client only from a failing `write` over HTTP/1.1, and over HTTP/2 not before
it returns.

## Why handlers are not interrupted

Julia can throw an exception into a running task, and Facil does not use it.
A task interrupted at an arbitrary point can leave a lock's data half
updated, a file half written or a database transaction open, and a task that
is running on another thread cannot be interrupted reliably at all. With a
token, work stops only where the handler checks, which is where the handler
knows it is safe.

## See also

- [Handlers and concurrency](handlers.md) for task and inline handlers.
- [Streaming responses](streaming.md) and [Server-sent events](sse.md).
- [Limits](../reference/limits.md) for what is not detected.
- [Coming from Node.js and Express](from-node.md) for `req.on('close')` and
  `AbortSignal`.
