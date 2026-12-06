# Cancel tokens: a flag a handler can check, wait on or hang a callback on,
# set when the client it works for goes away. Setting it never runs user code
# on the calling thread, so the reactor may do it.

"""
    CancelToken

Tells a handler that its client has gone away, so it can stop work nobody
waits for. [`cancel_token`](@ref) returns the token of a request, a
[`ResponseStream`](@ref) or an [`SSEStream`](@ref).

| Call | Effect |
|:--|:--|
| [`iscancelled(token)`](@ref iscancelled) | `true` once the client is gone |
| [`wait(token; timeout)`](@ref Base.wait(::CancelToken)) | block until then, or until `timeout` seconds passed |
| [`on_cancel(f, token)`](@ref on_cancel) | run `f()` once when it happens |

Cancellation is cooperative: the token is only a signal, and the handler
decides where it is safe to stop. Facil never interrupts a handler's task. A
token is set at most once and never reset; one whose request was answered
normally is never set. Any task or thread may use it.

`CancelToken()` makes a token that nothing sets, for calling code that takes
one from a test.

See the [cancellation guide](@ref cancellation-guide).
"""
mutable struct CancelToken
    @atomic cancelled::Bool
    const cond::Threads.Condition
    callbacks::Union{Nothing,Vector{Any}}
    # the request of an inline handler, whose connection each check looks at
    poll::Any
end

CancelToken() = CancelToken(false, Threads.Condition(), nothing, nothing)
polling_token(req) = CancelToken(false, Threads.Condition(), nothing, req)

Base.show(io::IO, t::CancelToken) = print(io, "Facil.CancelToken(", (@atomic t.cancelled) ? "cancelled" : "active", ")")

function run_cancel_callback(f)
    try
        f()
    catch e
        log_error("an on_cancel callback", e, catch_backtrace())
    end
    nothing
end

function finish_cancel(t::CancelToken)
    lock(t.cond)
    cbs = t.callbacks
    t.callbacks = nothing
    notify(t.cond)
    unlock(t.cond)
    cbs === nothing && return nothing
    for f in cbs
        Threads.@spawn :default run_cancel_callback(f)
    end
    nothing
end

# Sets the token. Waiters and callbacks are served by a task of their own.
function cancel!(t::CancelToken)
    (@atomicreplace t.cancelled false => true).success || return nothing
    Threads.@spawn :default finish_cancel(t)
    nothing
end

"""
    iscancelled(token::CancelToken) -> Bool

Whether the client `token` belongs to has gone away. Costs one atomic read
in a task handler, so it can sit in a hot loop.

In an inline handler nothing can set the token while the handler holds the
reactor thread, so each call looks at the connection itself, as
[`isconnected`](@ref) does (one system call).

# Examples
```julia
serve!(8080) do req
    token = cancel_token(req)
    for step in 1:100
        iscancelled(token) && return Response(StatusCodes.SERVICE_UNAVAILABLE)
        do_work(step)
    end
    "done"
end
```
"""
function iscancelled(t::CancelToken)
    GC.safepoint()
    (@atomic t.cancelled) && return true
    req = t.poll
    (req === nothing || isconnected(req::Request)) && return false
    cancel!(t)
    true
end

"""
    wait(token::CancelToken; timeout = nothing) -> Bool

Block the calling task until `token` is cancelled, or until `timeout` seconds
have passed when one is given. Returns [`iscancelled(token)`](@ref iscancelled):
`true` when the client went away, `false` when the time ran out first.

With a `timeout` it is a sleep that ends early when the client leaves, for a
handler that polls something or waits between retries.

# Throws
`ArgumentError` in an inline handler: waiting there would stop the reactor
thread, and with it the only thing that could notice the client leaving.

# Examples
```julia
serve!(8080) do req
    token = cancel_token(req)
    while !job_finished()
        wait(token; timeout = 0.5) && return Response(StatusCodes.SERVICE_UNAVAILABLE)
    end
    job_result()
end
```
"""
function Base.wait(t::CancelToken; timeout::Union{Nothing,Real} = nothing)
    (@atomic t.cancelled) && return true
    fjl_on_reactor() && throw(ArgumentError("wait(::CancelToken) would block the reactor thread; in an inline handler use iscancelled(token)"))
    if timeout === nothing
        lock(t.cond)
        try
            while !(@atomic t.cancelled)
                wait(t.cond)
            end
        finally
            unlock(t.cond)
        end
        return true
    end
    timeout > 0 || return iscancelled(t)
    deadline = time_ns() + round(UInt64, timeout * 1e9)
    timer = Base.Timer(_ -> (lock(t.cond); notify(t.cond); unlock(t.cond)), timeout)
    lock(t.cond)
    try
        while !(@atomic t.cancelled) && time_ns() < deadline
            wait(t.cond)
        end
    finally
        unlock(t.cond)
        close(timer)
    end
    @atomic t.cancelled
end

"""
    on_cancel(f, token::CancelToken)

Run `f()` once when `token` is cancelled; at once if it already is.

`f` runs on a Julia task of its own, never on the reactor thread, so it may
block. Typical uses: close a `Channel` the handler reads, kill a child
process, cancel a database query. An error thrown by `f` is logged to stderr.

If the request is answered while its client is still there, `f` never runs.
In an inline handler the token is only set by a call to
[`iscancelled`](@ref), so `f` runs after the check that found the client gone.

# Examples
```julia
serve!(8080) do req
    proc = run(`slow-report`; wait = false)
    on_cancel(() -> kill(proc), cancel_token(req))
    wait(proc)
    success(proc) ? "done" : Response(StatusCodes.SERVICE_UNAVAILABLE)
end
```
"""
function on_cancel(f, t::CancelToken)
    lock(t.cond)
    queued = !(@atomic t.cancelled)
    if queued
        t.callbacks === nothing && (t.callbacks = Any[])
        push!(t.callbacks, f)
    end
    unlock(t.cond)
    queued || Threads.@spawn :default run_cancel_callback(f)
    nothing
end

"""
    cancel_token(req::Request) -> CancelToken
    cancel_token(io::ResponseStream) -> CancelToken
    cancel_token(s::SSEStream) -> CancelToken

The [`CancelToken`](@ref) that is set when the client being answered goes
away. Every call for the same request or stream returns the same token.

# What sets it
- **A request in a task handler:** what turns [`isconnected`](@ref) `false`:
  the client closed or reset its connection, or the server closed it, while
  the handler runs. Within about half a second.
- **A request in an inline handler:** the same, noticed by
  [`iscancelled`](@ref) when the handler asks.
- **HTTP/2:** a stream the client reset cancels the token of that request
  only; a dropped connection cancels the tokens of all its requests. An
  inline handler sees the dropped connection but not a reset of its stream.
- **A streamed response or event stream:** the client went away before the
  body ended; at once.

A request's token carries over to the [`stream`](@ref) or [`sse`](@ref) body
its handler returns, so code that took the token from the request keeps
working inside the body function.

# Returns
The token. For a request Facil did not receive (built by hand, or by
[`Facil.test_request`](@ref)) it is a token that nothing sets.

# Examples
```julia
serve!(8080) do req
    token = cancel_token(req)
    rows = fetch_rows(; stop = () -> iscancelled(token))
    iscancelled(token) ? Response(StatusCodes.SERVICE_UNAVAILABLE) : json_response(rows)
end
```

See also [`on_disconnect`](@ref), [`isconnected`](@ref).
"""
function cancel_token end
