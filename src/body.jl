# Request bodies: `before_body(head)` picks where a body goes as soon as its
# head is complete. Bodies that are still arriving are tracked here by id,
# from facil.io's on_headers until on_request (or on_abort).

"""
    Buffer()

A `before_body` result: read the whole request body into memory before the
handler is called. This is the default.

The handler gets the body as `body(req)`, a `String`. [`body_stream`](@ref)
gives an `IOBuffer` over the same bytes.

# Limits
A body larger than the server's `body_in_memory` (default 16 MiB) gets a `413`
and the handler is not called. For a body with a declared `content-length` the
check happens before any of it is read; for a chunked body, once the limit is
passed. `max_body_size` applies as well.

# Examples
```jldoctest
julia> using Facil

julia> import Downloads

julia> server = serve!(0; before_body = head -> Buffer()) do req
           Response(StatusCodes.OK, "got \$(sizeof(body(req))) bytes")
       end;

julia> out = IOBuffer();

julia> Downloads.request("http://127.0.0.1:\$(port(server))/"; method = "POST", input = IOBuffer("hello"), output = out);

julia> String(take!(out))
"got 5 bytes"

julia> close(server)
```

See also [`Stream`](@ref), [`Spool`](@ref), [`Reject`](@ref) and the
[request bodies guide](@ref bodies-guide).
"""
struct Buffer end

"""
    Stream(; on_chunk = nothing, high_water = 4 MiB)
    Stream(on_chunk)

A `before_body` result: do not keep the request body; hand it over in pieces
as it arrives.

# Arguments
- `on_chunk = nothing`: a function `on_chunk(bytes::Vector{UInt8})`, called on
  the reactor thread for each piece as it arrives. `bytes` is valid only during
  the call (copy it to keep it) and the function must not block. The handler
  runs once the body has ended; `body(req)` is `""`.
- `high_water::Integer = 4 MiB`: without `on_chunk`, reading from the socket
  pauses while more than this many bytes are waiting to be read by a task
  handler, and resumes when half of them are consumed.

# Reading the body without `on_chunk`
The handler reads the pieces from [`body_chunks(req)`](@ref) or the `IO`
[`body_stream(req)`](@ref):
- A task handler (`inline = false`) starts as soon as the request head has
  arrived and reads the body while the client is still sending it. Unread data
  beyond `high_water` holds the client back.
- An inline handler runs once the whole body has been received and queued in
  memory, so `Stream()` saves nothing there; use `on_chunk`.

# Notes
- `before_body` makes a new `Stream` for each request, so per-request state
  can live in the `on_chunk` closure.
- If `on_chunk` throws, the error is logged and the request gets a `500`.
- If the client disconnects mid-body, a read in a task handler throws
  [`Facil.BodyAborted`](@ref).
- Each chunk read by a task handler crosses from the reactor thread to the
  task. When the work per chunk does not block, `on_chunk` avoids that.

# Examples
Count the bytes of an upload without keeping them:

```jldoctest
julia> using Facil

julia> import Downloads

julia> server = serve!(0; before_body = head -> Stream()) do req
           n = 0
           for chunk in body_chunks(req)
               n += length(chunk)
           end
           Response(StatusCodes.OK, "streamed \$n bytes")
       end;

julia> out = IOBuffer();

julia> Downloads.request("http://127.0.0.1:\$(port(server))/"; method = "POST", input = IOBuffer("x"^100_000), output = out);

julia> String(take!(out))
"streamed 100000 bytes"

julia> close(server)
```

See also [`Buffer`](@ref), [`Spool`](@ref), [`BodyStream`](@ref).
"""
struct Stream{F}
    on_chunk::F
    high_water::Int
end
Stream(; on_chunk = nothing, high_water::Integer = 4 * 1024 * 1024) = Stream(on_chunk, Int(high_water))
Stream(on_chunk) = Stream(; on_chunk)

"""
    Spool()

A `before_body` result: write the request body to a temporary file as it
arrives, then call the handler.

The handler reads the file through [`body_stream(req)`](@ref), an `IOStream`
positioned at the start; `body(req)` is `""`. The file is already unlinked, so
it disappears when the stream is closed or collected, whatever happens to the
process. It is created in `tempdir()`.

Use it for uploads that are too large for memory and that the handler wants as
a seekable file. `max_body_size` still applies; raise it for large uploads.
If writing fails (a full disk), the error is logged and the request gets a `500`.

# Examples
```jldoctest
julia> using Facil

julia> import Downloads

julia> server = serve!(0; before_body = head -> Spool()) do req
           io = body_stream(req)
           Response(StatusCodes.OK, "first line: " * readline(io))
       end;

julia> out = IOBuffer();

julia> Downloads.request("http://127.0.0.1:\$(port(server))/"; method = "POST", input = IOBuffer("alpha\\nbeta\\n"), output = out);

julia> String(take!(out))
"first line: alpha"

julia> close(server)
```
"""
struct Spool end

"""
    Reject(status::Integer = 413)

A `before_body` result: answer `status` at once, without reading the request
body, and close the connection. The handler is not called.

# Arguments
- `status`: a 4xx or 5xx status code. The response body is the status text.

# Throws
- `ArgumentError` if `status` is outside `400:599`.

# Notes
A client that sent `Expect: 100-continue` gets the final status instead of
`100 Continue`, so it never sends the body. Other clients may see the
connection close while they are still sending.

# Examples
Refuse uploads from clients that did not authenticate, before reading them:

```jldoctest
julia> using Facil

julia> import Downloads

julia> check(head) = haskey(headers(head), "authorization") ? Buffer() : Reject(401);

julia> server = serve!(req -> "stored", 0; before_body = check);

julia> r = Downloads.request("http://127.0.0.1:\$(port(server))/"; method = "POST", input = IOBuffer("data"), output = devnull);

julia> r.status
401

julia> close(server)
```
"""
struct Reject
    status::Int
    function Reject(status::Integer = 413)
        400 <= status <= 599 || throw(ArgumentError("Reject needs a 4xx or 5xx status, got $status"))
        new(Int(status))
    end
end

"""
    RequestHead

What `before_body` receives: a request whose body has not been read yet.

Read it with the accessors of a request: `method(head)`, `uri(head)`,
`version(head)` and `headers(head)`.

# Fields
- `head.content_length::Int`: the declared `content-length`, or `-1` when the
  body is chunked and its length is not known yet
  ([`Facil.ischunked(head)`](@ref Facil.ischunked)).

`before_body` is called only for requests that have a body. It runs on the
reactor thread, so decide from the head alone and do not block.

# Examples
```jldoctest
julia> using Facil

julia> function choose(head::RequestHead)
           method(head) == Methods.PUT || return Reject(405)
           head.content_length > 1_000_000 && return Spool()
           Buffer()
       end;

julia> server = serve!(req -> "ok", 0; before_body = choose);

julia> close(server)
```
"""
struct RequestHead
    method::HTTPMethod
    uri::Uri
    version::Version
    headers::HeaderMap{HeaderValue}
    content_length::Int
end
HTTPTypes.method(h::RequestHead) = h.method
HTTPTypes.uri(h::RequestHead) = h.uri
HTTPTypes.version(h::RequestHead) = h.version
HTTPTypes.headers(h::RequestHead) = h.headers

"""
    Facil.ischunked(head::RequestHead) -> Bool

Whether the request body is sent with `transfer-encoding: chunked`, so its
length is not known when `before_body` runs (`head.content_length == -1`).
"""
ischunked(h::RequestHead) = h.content_length < 0

default_before_body(::RequestHead) = Buffer()

# ---- the body stream handed to handlers

"""
    Facil.BodyAborted <: Exception

Thrown by a read from a [`BodyStream`](@ref) when the client's connection
closed before the request body ended.

A task handler that lets it propagate is ended quietly: nothing is logged and
no response is sent, since nobody is left to read it. Catch it to clean up a
partial upload.
"""
struct BodyAborted <: Exception end
Base.showerror(io::IO, ::BodyAborted) = print(io, "the client's connection closed before the request body ended")

"""
    BodyStream <: IO

A request body read while it arrives. [`body_stream(req)`](@ref) returns one
when `before_body` chose [`Stream`](@ref)`()`.

It is a read-only `IO`: `read(io)`, `read(io, n)`, `read(io, UInt8)`,
`readbytes!`, `readavailable`, `readline`, `eof` and `bytesavailable` work as
on any stream. A read blocks the task until data arrives; `eof(io)` returns
`true` once the client has sent the whole body. `close(io)` discards what is
unread and lets the upload finish.

# Throws
Reads throw [`Facil.BodyAborted`](@ref) if the client disconnects mid-body,
and `EOFError` when asked for more bytes than the body has.

# Notes
- [`body_chunks(req)`](@ref) iterates the same data piece by piece without
  copying it into a buffer of your own.
- When the handler returns, whatever it did not read is discarded.
- Read it from one task at a time: a task that waits for data while another
  task already does gets an error.
"""
mutable struct BodyStream <: IO
    const lock::Threads.SpinLock
    waiter::Union{Nothing,Task}
    wake::Int
    const queue::Vector{Vector{UInt8}}
    head::Int
    queued::Int
    received::Int
    done::Bool
    aborted::Bool
    discard::Bool
    paused::Bool
    const pausable::Bool
    const high_water::Int
    const uuid::Int
    cur::Vector{UInt8}
    pos::Int
end

BodyStream(; pausable::Bool = false, high_water::Int = 4 << 20, uuid::Int = -1) =
    BodyStream(Threads.SpinLock(), nothing, WAKE_NONE, Vector{UInt8}[], 1, 0, 0, false, false, false,
               false, pausable, high_water, uuid, UInt8[], 1)

# The reading task waits in `waiter`. A wake-up moves `wake` from WAKE_WAITING
# to WAKE_SENT (a job for a worker is queued) to WAKE_DONE (the task is
# runnable); every change is made under `lock`.
const WAKE_NONE, WAKE_WAITING, WAKE_SENT, WAKE_DONE = 0, 1, 2, 3

# Lock held. True when the caller must call `send_wake` after unlocking.
@inline function claim_wake!(s::BodyStream)
    s.wake == WAKE_WAITING || return false
    s.wake = WAKE_SENT
    true
end

# Hands the reader to a worker that waits in C, so no other thread is woken;
# without one it is scheduled as any task.
function send_wake(s::BodyStream)
    submit_quiet(s) && return nothing
    lock(s.lock)
    t = s.wake == WAKE_SENT ? s.waiter : nothing
    t === nothing || (s.wake = WAKE_DONE)
    unlock(s.lock)
    t === nothing || schedule(t)
    nothing
end

quick_job(::BodyStream) = true

function run_job(s::BodyStream)
    lock(s.lock)
    t = s.wake == WAKE_SENT ? s.waiter : nothing
    t === nothing || (s.wake = WAKE_DONE)
    unlock(s.lock)
    t === nothing || run_here(t)
    nothing
end

# Lock held on entry and on return. Suspends the reading task until a wake-up.
function wait_reader!(s::BodyStream)
    t = current_task()
    s.waiter === nothing || error("a request body is read by one task at a time")
    s.waiter = t
    s.wake = WAKE_WAITING
    unlock(s.lock)
    try
        wait()
    finally
        lock(s.lock)
        s.waiter = nothing
        s.wake = WAKE_NONE
    end
    nothing
end

body_resume(uuid::Int) = @ccall LIBFJL.fjl_body_resume(uuid::Int)::Cvoid

# Reactor side. Returns 1 when reading should pause.
function push_chunk!(s::BodyStream, chunk::Vector{UInt8})
    pause = wake = false
    lock(s.lock)
    try
        s.received += length(chunk)
        if !s.discard
            push!(s.queue, chunk)
            s.queued += length(chunk)
            pause = s.pausable && s.queued > s.high_water
            s.paused |= pause
            wake = claim_wake!(s)
        end
    finally
        unlock(s.lock)
    end
    wake && send_wake(s)
    Cint(pause)
end

function finish!(s::BodyStream; aborted::Bool = false)
    lock(s.lock)
    s.done = true
    s.aborted |= aborted
    wake = claim_wake!(s)
    unlock(s.lock)
    wake && send_wake(s)
    nothing
end

# Drops everything unread, now and later, and lets the upload finish.
function discard!(s::BodyStream)
    lock(s.lock)
    s.discard = true
    empty!(s.queue)
    s.head = 1
    s.queued = 0
    resume = s.paused
    s.paused = false
    wake = claim_wake!(s)
    unlock(s.lock)
    wake && send_wake(s)
    resume && body_resume(s.uuid)
    s.cur = UInt8[]
    s.pos = 1
    nothing
end

function take_chunk!(s::BodyStream)
    resume = false
    lock(s.lock)
    local c
    try
        while s.head > length(s.queue) && !s.done && !s.discard
            wait_reader!(s)
        end
        if s.head > length(s.queue)
            s.aborted && !s.discard && throw(BodyAborted())
            return nothing
        end
        c = s.queue[s.head]
        s.queue[s.head] = UInt8[]
        s.head += 1
        if s.head > 64 && 2s.head > length(s.queue)
            deleteat!(s.queue, 1:s.head-1)
            s.head = 1
        end
        s.queued -= length(c)
        if s.paused && s.queued <= s.high_water ÷ 2
            s.paused = false
            resume = true
        end
    finally
        unlock(s.lock)
    end
    resume && body_resume(s.uuid)
    c
end

function fill_cur!(s::BodyStream)
    while s.pos > length(s.cur)
        c = take_chunk!(s)
        c === nothing && return false
        s.cur, s.pos = c, 1
    end
    true
end

Base.eof(s::BodyStream) = !fill_cur!(s)
Base.isopen(s::BodyStream) = !(s.discard || (s.done && s.pos > length(s.cur) && s.head > length(s.queue)))
Base.close(s::BodyStream) = discard!(s)
Base.bytesavailable(s::BodyStream) = length(s.cur) - s.pos + 1

function Base.read(s::BodyStream, ::Type{UInt8})
    fill_cur!(s) || throw(EOFError())
    b = @inbounds s.cur[s.pos]
    s.pos += 1
    b
end

function Base.unsafe_read(s::BodyStream, p::Ptr{UInt8}, n::UInt)
    while n > 0
        fill_cur!(s) || throw(EOFError())
        k = min(Int(n), length(s.cur) - s.pos + 1)
        GC.@preserve s unsafe_copyto!(p, pointer(s.cur, s.pos), k)
        s.pos += k
        p += k
        n -= k
    end
    nothing
end

function Base.readbytes!(s::BodyStream, b::AbstractVector{UInt8}, nb = length(b))
    n = 0
    while n < nb && fill_cur!(s)
        k = min(nb - n, length(s.cur) - s.pos + 1)
        n + k > length(b) && resize!(b, n + k)
        copyto!(b, n + 1, s.cur, s.pos, k)
        s.pos += k
        n += k
    end
    n
end

function Base.readavailable(s::BodyStream)
    fill_cur!(s) || return UInt8[]
    c = s.pos == 1 ? s.cur : s.cur[s.pos:end]
    s.cur, s.pos = UInt8[], 1
    c
end

function Base.read(s::BodyStream)
    out = IOBuffer()
    while fill_cur!(s)
        write(out, readavailable(s))
    end
    take!(out)
end

"""
`body_chunks(req)` iterates over the body as `Vector{UInt8}` pieces, in arrival order.
"""
struct BodyChunks
    io::IO
end
Base.IteratorSize(::Type{BodyChunks}) = Base.SizeUnknown()
Base.eltype(::Type{BodyChunks}) = Vector{UInt8}
function Base.iterate(c::BodyChunks, st = nothing)
    io = c.io
    if io isa BodyStream
        fill_cur!(io) || return nothing
        return (readavailable(io)::Vector{UInt8}, nothing)
    end
    eof(io) && return nothing
    (readavailable(io)::Vector{UInt8}, nothing)
end

# How a request's body can be read besides body(req); kept in its extensions.
struct BodyIO
    io::IO
end
# The handler task started at the head of a streamed request (task handlers).
# Whichever comes second of the handler returning (flag 1) and the request
# being paused at the end of its body (flag 2) hands the result to the reactor.
mutable struct StreamRun
    @atomic flags::Int
    res::Any
    a::Ptr{Cvoid}
    id::UInt64
    conn::Union{Nothing,Connection}
    req::Any
end

"""
    body_stream(req::Request) -> IO

The request body as a readable `IO`, whatever `before_body` chose.

| `before_body` result | `body_stream(req)` |
|:--|:--|
| [`Buffer`](@ref)`()` (default) | an `IOBuffer` over `body(req)` |
| [`Stream`](@ref)`()` | a [`BodyStream`](@ref) that yields data as it arrives |
| [`Stream`](@ref)`(on_chunk)` | an empty stream (`on_chunk` consumed the body) |
| [`Spool`](@ref)`()` | an `IOStream` on the temporary file, at position 0 |

Each call returns the same stream for `Stream` and `Spool`, and a new
`IOBuffer` for `Buffer`.

# Examples
```jldoctest
julia> using Facil

julia> req = Request(Methods.POST, "/upload", "line one\\nline two\\n");

julia> readline(body_stream(req))
"line one"
```
"""
function body_stream(req::Request)
    b = get(extensions(req), BodyIO, nothing)
    b === nothing ? IOBuffer(something(body(req), "")) : b.io
end

"""
    body_chunks(req::Request)

An iterator over the request body in pieces, each a `Vector{UInt8}`, in the
order they arrived.

With [`Stream`](@ref)`()` the pieces are what the socket delivered (no fixed
size) and iterating blocks until the next one arrives; the loop ends when the
body does. With other `before_body` results it iterates
[`body_stream(req)`](@ref) in whatever pieces that stream has ready.

# Throws
[`Facil.BodyAborted`](@ref) from the iteration if the client disconnects
mid-body.

# Examples
```jldoctest
julia> using Facil

julia> req = Request(Methods.POST, "/upload", "hello");

julia> sum(length, body_chunks(req))
5
```
"""
body_chunks(req::Request) = BodyChunks(body_stream(req))

# ---- C mirrors

const B_NONE, B_VIEW, B_MALLOC, B_EXTERN, B_STREAM, B_FILE = Int32.(0:5)

struct BodyPlanC
    mode::Int32
    status::Int32
    dest::Ptr{UInt8}
    udata::Ptr{Cvoid}
    mem_limit::Csize_t
end

struct BodyInfoC
    mode::Int32
    fd::Int32
    data::Ptr{UInt8}
    len::Csize_t
    udata::Ptr{Cvoid}
    path::Ptr{UInt8}
end

function body_info(h::Ptr{Cvoid})
    r = Ref{BodyInfoC}()
    @ccall LIBFJL.fjl_body_info(h::Ptr{Cvoid}, r::Ptr{BodyInfoC})::Cint
    r[]
end

reject_now(h::Ptr{Cvoid}, status::Integer) = (@ccall LIBFJL.fjl_body_reject(h::Ptr{Cvoid}, Cint(status)::Cint)::Cint; nothing)

# ---- bodies in flight

const K_FIXED, K_CHUNKED, K_CALLBACK, K_QUEUE, K_SPOOL = 0x01, 0x02, 0x03, 0x04, 0x05

mutable struct PendingBody
    const srv::Server
    const head::RequestHead
    const kind::UInt8
    vec::Vector{UInt8}
    blocks::Vector{Vector{UInt8}}
    file::Union{IOStream,Nothing}
    nbytes::Int
    over::Bool
    failed::Bool
    on_chunk::Any
    stream::Union{BodyStream,Nothing}
    run::Union{StreamRun,Nothing}
    lend::Ptr{UInt8}
    lend_class::Int
    lend_vec::Union{Nothing,Vector{UInt8}}
end

PendingBody(srv, head, kind) = PendingBody(srv, head, kind, UInt8[], Vector{UInt8}[], nothing, 0, false, false, nothing, nothing, nothing,
                                           Ptr{UInt8}(C_NULL), 0, nothing)

const BODY_SHARDS = 16
const PENDING = [Dict{UInt,PendingBody}() for _ in 1:BODY_SHARDS]
const PENDING_LOCKS = [Threads.SpinLock() for _ in 1:BODY_SHARDS]
const BODY_NEXT = Threads.Atomic{UInt}(0)
const BODY_ABORTS = Threads.Atomic{Int}(0)

@inline body_shard(id::UInt) = (id % BODY_SHARDS) % Int + 1

function put_pending!(st::PendingBody)
    id = Threads.atomic_add!(BODY_NEXT, UInt(1)) + UInt(1)
    i = body_shard(id)
    lock_sigatomic(@inbounds PENDING_LOCKS[i])
    @inbounds PENDING[i][id] = st
    unlock_sigatomic(@inbounds PENDING_LOCKS[i])
    id
end

function get_pending(id::UInt; remove::Bool = false)
    i = body_shard(id)
    l = @inbounds PENDING_LOCKS[i]
    lock_sigatomic(l)
    st = remove ? pop!(@inbounds(PENDING[i]), id, nothing) : get(@inbounds(PENDING[i]), id, nothing)
    unlock_sigatomic(l)
    st
end

"""
    Facil.pending_bodies() -> Int

The number of request bodies being received right now, across every server.
`0` once every upload has ended or been aborted.
"""
pending_bodies() = sum(i -> (lock(PENDING_LOCKS[i]); n = length(PENDING[i]); unlock(PENDING_LOCKS[i]); n), 1:BODY_SHARDS)

function read_head(h::Ptr{Cvoid}, content_length::Integer)
    r = unsafe_load(@ccall LIBFJL.fjl_req_read(h::Ptr{Cvoid})::Ptr{CRequest})
    m = HTTPMethod(r.method.ptr, r.method.len)
    u = HTTPTypes.uri_from_target(r.path.ptr, r.path.len, r.query.ptr, r.query.len)
    v = 1 <= r.version <= 5 ? @inbounds(VERSIONS[r.version]) : Versions.HTTP_11
    RequestHead(m, u, v, read_headers(r), Int(content_length))
end

new_request(head::RequestHead, body::String) =
    Request(head.method, head.uri, head.version, head.headers, Extensions(), body)

function decide(@nospecialize(srv::Server), head::RequestHead)
    f = srv.options.before_body
    f === default_before_body && return Buffer()
    d = f(head)
    d isa Union{Buffer,Stream,Spool,Reject} ||
        throw(ArgumentError("before_body returned a $(typeof(d)); expected Buffer(), Stream(), Spool() or Reject(status)"))
    d
end

note(@nospecialize(srv::Server), msg) = srv.options.verbose && log_line(msg)
log_line(msg::AbstractString) = (m = string("Facil: ", msg, "\n"); ccall(:write, Cssize_t, (Cint, Ptr{UInt8}, Csize_t), 2, m, sizeof(m)); nothing)

function body_server(h::Ptr{Cvoid})
    p = @ccall LIBFJL.fjl_body_server(h::Ptr{Cvoid}, ON_REQUEST[]::Ptr{Cvoid})::Ptr{Cvoid}
    p == C_NULL ? nothing : unsafe_pointer_to_objref(p)::Server
end

set_plan!(planp::Ptr{BodyPlanC}, mode::Int32, status::Integer = 0, dest::Ptr{UInt8} = Ptr{UInt8}(C_NULL),
          udata::UInt = UInt(0), mem_limit = typemax(Csize_t)) =
    unsafe_store!(planp, BodyPlanC(mode, Int32(status), dest, Ptr{Cvoid}(udata), mem_limit))

function on_body_headers(h::Ptr{Cvoid}, clen::Int64, planp::Ptr{BodyPlanC})
    try
        srv = body_server(h)
        srv === nothing || plan_body!(srv, h, clen, planp)
    catch e
        log_error("before_body", e, catch_backtrace())
        set_plan!(planp, B_MALLOC, 500)
    end
    nothing
end

function plan_body!(@nospecialize(srv::Server), h::Ptr{Cvoid}, clen::Int64, planp::Ptr{BodyPlanC})
    head = read_head(h, clen)
    d = decide(srv, head)
    if d isa Reject
        note(srv, "rejected $(head.method) $(head.uri) with $(d.status) before its body")
        set_plan!(planp, B_MALLOC, d.status)
    elseif d isa Buffer
        limit = srv.options.body_in_memory
        if clen > limit
            note(srv, "413 for $(head.method) $(head.uri): $clen bytes is over body_in_memory = $limit")
            set_plan!(planp, B_MALLOC, 413)
        elseif clen >= 0
            st = PendingBody(srv, head, K_FIXED)
            st.vec = Base.StringVector(clen)
            id = put_pending!(st)
            set_plan!(planp, B_EXTERN, 0, pointer(st.vec), id)
        else
            st = PendingBody(srv, head, K_CHUNKED)
            set_plan!(planp, B_STREAM, 0, Ptr{UInt8}(C_NULL), put_pending!(st))
        end
    elseif d isa Spool
        st = PendingBody(srv, head, K_SPOOL)
        st.file = unlinked_tempfile()
        set_plan!(planp, B_STREAM, 0, Ptr{UInt8}(C_NULL), put_pending!(st))
    else
        s = d::Stream
        if s.on_chunk !== nothing
            st = PendingBody(srv, head, K_CALLBACK)
            st.on_chunk = s.on_chunk
        else
            st = PendingBody(srv, head, K_QUEUE)
            early = !srv.options.inline
            uuid = Int(@ccall LIBFJL.fjl_body_uuid(h::Ptr{Cvoid})::Int)
            st.stream = BodyStream(; pausable = early, high_water = s.high_water, uuid)
            early && start_stream_handler!(srv, st, h)
        end
        set_plan!(planp, B_STREAM, 0, Ptr{UInt8}(C_NULL), put_pending!(st))
    end
    nothing
end

# Task handlers read a streamed body while it arrives: the handler starts now and
# its result is collected once the body has ended (see handle_stream_async). The
# request belongs to the handler from the spawn on.
function start_stream_handler!(@nospecialize(srv::Server), st::PendingBody, h::Ptr{Cvoid})
    req = new_request(st.head, "")
    s = st.stream::BodyStream
    insert!(extensions(req), BodyIO(s))
    c = read_connection(h, CONN_RUNNING)
    c === nothing || insert!(extensions(req), c)
    r = StreamRun(0, nothing, C_NULL, UInt64(0), c, req)
    st.run = r
    t = Task() do
        r.res = try
            srv.handler(req)
        catch e
            code = error_status(e)
            e isa BodyAborted || code != 500 || log_error("a request handler", e, catch_backtrace())
            HandlerFailed(code)
        finally
            discard!(s)
        end
        if c !== nothing
            conn_done!(c)
            keep_token!(c, r.res)
        end
        modifyfield!(r, :flags, |, 1, :acquire_release).first & 2 == 0 || finish_stream!(r)
    end
    t.sticky = false
    Threads._spawn_set_thrpool(t, :default)
    submit_quiet(t) || schedule(t)
    nothing
end

function finish_stream!(r::StreamRun)
    r.req = nothing
    put_result!(r.id, r.res)
    r.res = nothing
    async_done(r.a)
    nothing
end

function handle_stream_async(h::Ptr{Cvoid}, r::StreamRun)
    id = Threads.atomic_add!(NEXT_ID, UInt64(1)) + UInt64(1)
    a = async_pause(h, id)
    if a == C_NULL
        fail(h, 503)
        return nothing
    end
    r.id, r.a = id, a
    c = r.conn
    c === nothing || conn_paused!(c, r.req, a, id)
    modifyfield!(r, :flags, |, 2, :acquire_release).first & 1 == 0 || finish_stream!(r)
    nothing
end

function on_body_data(h::Ptr{Cvoid}, udata::Ptr{Cvoid}, p::Ptr{UInt8}, n::Csize_t)
    try
        st = get_pending(UInt(udata))
        st === nothing && return Cint(0)
        return feed!(st, p, Int(n))
    catch e
        callback_error("receiving a request body", e, catch_backtrace())
    end
    Cint(0)
end

function feed!(st::PendingBody, p::Ptr{UInt8}, n::Int)
    k = st.kind
    if k == K_CHUNKED
        st.over && return Cint(0)
        if st.nbytes + n > st.srv.options.body_in_memory
            st.over = true
            release_blocks!(st)
        else
            append_blocks!(st, p, n)
        end
    elseif k == K_QUEUE
        return push_chunk!(st.stream::BodyStream, lent_chunk!(st, p, n))
    elseif k == K_SPOOL
        st.failed && return Cint(0)
        try
            unsafe_write(st.file::IOStream, p, n)
        catch e
            st.failed = true
            log_error("spooling a request body", e, catch_backtrace())
        end
    elseif k == K_CALLBACK
        st.failed && return Cint(0)
        try
            st.on_chunk(unsafe_wrap(Array, p, n))
        catch e
            st.failed = true
            log_error("a Stream on_chunk callback", e, catch_backtrace())
        end
    end
    Cint(0)
end

# Streamed chunks of 32 KiB and more live in pooled blocks: allocating a fresh
# block per socket read, and freeing it in a collection, costs more than the
# copy. A block returns to the pool when its chunk is collected; while
# `CHUNK_MAX` bytes are out, chunks are plain arrays again. Up to `CHUNK_KEEP`
# bytes of each size stay pooled.
const CHUNK_MIN = 32 << 10
const CHUNK_CLASSES = 5
const CHUNK_MAX = 64 << 20
const CHUNK_KEEP = 32 << 20
const CHUNK_FREE = [Ptr{UInt8}[] for _ in 1:CHUNK_CLASSES]
const CHUNK_LOCK = Threads.SpinLock()
const CHUNK_BYTES = Ref(0)

chunk_class(n::Int) = n < CHUNK_MIN ? 0 : (c = 65 - leading_zeros(cld(n, CHUNK_MIN) - 1); c <= CHUNK_CLASSES ? c : 0)

@static if isdefined(Base, :Memory)
    chunk_owner(v::Vector{UInt8}) = v.ref.mem
else
    chunk_owner(v::Vector{UInt8}) = v
end

function new_chunk(n::Int)
    c = chunk_class(n)
    p = c == 0 ? Ptr{UInt8}(C_NULL) : take_chunk_block(c)
    p == C_NULL && return Vector{UInt8}(undef, n)
    wrap_chunk(p, n, c)
end

function wrap_chunk(p::Ptr{UInt8}, n::Int, c::Int)
    v = unsafe_wrap(Array, p, n; own = false)
    finalizer(_ -> give_back_chunk(p, c), chunk_owner(v))
    v
end

# A pooled block of class `c`, or C_NULL while `CHUNK_MAX` bytes are out.
function take_chunk_block(c::Int)
    size = CHUNK_MIN << (c - 1)
    fresh = false
    lock_sigatomic(CHUNK_LOCK)
    fl = @inbounds CHUNK_FREE[c]
    p = isempty(fl) ? Ptr{UInt8}(C_NULL) : pop!(fl)
    low = p == C_NULL && CHUNK_BYTES[] + size > CHUNK_MAX * 3 ÷ 4
    if p == C_NULL && CHUNK_BYTES[] + size <= CHUNK_MAX
        CHUNK_BYTES[] += size
        fresh = true
    end
    unlock_sigatomic(CHUNK_LOCK)
    if fresh
        p = Ptr{UInt8}(Libc.malloc(size))
        p == C_NULL && drop_chunk_bytes(size)
    end
    low && pool_low!(size)
    p
end

# Pooled blocks are invisible to the collector, so chunks that are garbage can
# hold the whole pool while no collection comes. While the pool is nearly all
# out, a young collection is asked for after every eighth of `CHUNK_MAX`.
const CHUNK_LOW = Threads.Atomic{Int}(0)
const CHUNK_GC_ASKED = Threads.Atomic{Bool}(false)

function pool_low!(size::Int)
    Threads.atomic_add!(CHUNK_LOW, size) + size >= CHUNK_MAX ÷ 8 || return nothing
    Threads.atomic_xchg!(CHUNK_GC_ASKED, true) && return nothing
    CHUNK_LOW[] = 0
    Threads.@spawn :default try
        GC.gc(false)
    finally
        CHUNK_GC_ASKED[] = false
    end
    nothing
end

# Socket reads of a streamed body ask for up to this much: fewer, larger chunks
# mean fewer hand-offs to the reading task.
const STREAM_READ = 512 << 10

# Streamed bodies of known length are read straight into the memory lent here
# (one block or vector per read); `lent_chunk!` turns what a read filled into
# the chunk, so the bytes are not copied again.
function on_stream_buf(udata::Ptr{Cvoid}, want::Csize_t, capp::Ptr{Csize_t})
    try
        st = get_pending(UInt(udata))
        st === nothing && return Ptr{UInt8}(C_NULL)
        if st.lend != C_NULL
            unsafe_store!(capp, CHUNK_MIN << (st.lend_class - 1))
            return st.lend
        end
        v = st.lend_vec
        if v === nothing
            n = min(Int(want), STREAM_READ)
            c = chunk_class(n)
            p = c == 0 ? Ptr{UInt8}(C_NULL) : take_chunk_block(c)
            if p != C_NULL
                st.lend, st.lend_class = p, c
                unsafe_store!(capp, CHUNK_MIN << (c - 1))
                return p
            end
            v = st.lend_vec = Vector{UInt8}(undef, n)
        end
        unsafe_store!(capp, length(v))
        return pointer(v)
    catch e
        callback_error("lending a read buffer", e, catch_backtrace())
    end
    Ptr{UInt8}(C_NULL)
end

function lent_chunk!(st::PendingBody, p::Ptr{UInt8}, n::Int)
    if p == st.lend && p != C_NULL
        st.lend = Ptr{UInt8}(C_NULL)
        return wrap_chunk(p, n, st.lend_class)
    end
    v = st.lend_vec
    if v !== nothing && p == pointer(v)
        st.lend_vec = nothing
        return resize!(v, n)
    end
    chunk = new_chunk(n)
    unsafe_copyto!(pointer(chunk), p, n)
    chunk
end

function return_lent!(st::PendingBody)
    st.lend == C_NULL || give_back_chunk(st.lend, st.lend_class)
    st.lend = Ptr{UInt8}(C_NULL)
    st.lend_vec = nothing
    nothing
end

drop_chunk_bytes(size) = (lock_sigatomic(CHUNK_LOCK); CHUNK_BYTES[] -= size; unlock_sigatomic(CHUNK_LOCK); nothing)

# Runs as a finalizer: no task switch, and no allocation while the lock is held.
function give_back_chunk(p::Ptr{UInt8}, c::Int)
    fl = @inbounds CHUNK_FREE[c]
    lock_sigatomic(CHUNK_LOCK)
    kept = length(fl) < CHUNK_KEEP ÷ (CHUNK_MIN << (c - 1))
    kept && push!(fl, p)
    kept || (CHUNK_BYTES[] -= CHUNK_MIN << (c - 1))
    unlock_sigatomic(CHUNK_LOCK)
    kept || Libc.free(p)
    nothing
end

# Chunked bodies of unknown length are collected in reused blocks and copied
# once into a string of the final size.
const BLOCK_SIZE = 1 << 20
const BLOCK_POOL_MAX = 128
const BLOCK_POOL = Vector{UInt8}[]
const BLOCK_POOL_LOCK = Threads.SpinLock()

function take_block()
    lock_sigatomic(BLOCK_POOL_LOCK)
    b = isempty(BLOCK_POOL) ? nothing : pop!(BLOCK_POOL)
    unlock_sigatomic(BLOCK_POOL_LOCK)
    b === nothing ? Vector{UInt8}(undef, BLOCK_SIZE) : b
end

function release_blocks!(st::PendingBody)
    isempty(st.blocks) && return nothing
    lock_sigatomic(BLOCK_POOL_LOCK)
    for b in st.blocks
        length(BLOCK_POOL) < BLOCK_POOL_MAX && push!(BLOCK_POOL, b)
    end
    unlock_sigatomic(BLOCK_POOL_LOCK)
    empty!(st.blocks)
    nothing
end

function append_blocks!(st::PendingBody, p::Ptr{UInt8}, n::Int)
    while n > 0
        off = st.nbytes % BLOCK_SIZE
        off == 0 && push!(st.blocks, take_block())
        k = min(n, BLOCK_SIZE - off)
        GC.@preserve st unsafe_copyto!(pointer(st.blocks[end], off + 1), p, k)
        st.nbytes += k
        p += k
        n -= k
    end
    nothing
end

function gather_blocks!(st::PendingBody)
    v = Base.StringVector(st.nbytes)
    left, at = st.nbytes, 1
    for b in st.blocks
        k = min(left, BLOCK_SIZE)
        copyto!(v, at, b, 1, k)
        at += k
        left -= k
    end
    release_blocks!(st)
    v
end

function on_body_abort(udata::Ptr{Cvoid}, mode::Int32)
    try
        Threads.atomic_add!(BODY_ABORTS, 1)
        st = get_pending(UInt(udata); remove = true)
        st === nothing && return nothing
        st.stream === nothing || finish!(st.stream; aborted = true)
        if st.run !== nothing && st.run.conn !== nothing
            conn_aborted!(st.run.conn)
        end
        st.file === nothing || close(st.file)
        release_blocks!(st)
        return_lent!(st)
    catch e
        callback_error("an aborted request body", e, catch_backtrace())
    end
    nothing
end

"""
    read_request(srv, h) -> Union{Request{String},StreamRun,Nothing}

The request on `h` with its body as `before_body` chose. `nothing` when the
request has already been answered (rejected, or over a limit); the
`StreamRun` of a task handler that started when the head arrived.
"""
function read_request(@nospecialize(srv::Server), h::Ptr{Cvoid})
    info = body_info(h)
    mode = info.mode
    if mode == B_NONE
        return read_request(h)
    elseif mode == B_VIEW
        if srv.options.before_body === default_before_body && Int(info.len) <= srv.options.body_in_memory
            req = read_request(h)
            req.body = unsafe_string(info.data, info.len)
            return req
        end
        return complete_view(srv, h, info)
    end
    st = info.udata == C_NULL ? nothing : get_pending(UInt(info.udata); remove = true)
    st === nothing && (fail(h, 500); return nothing)
    complete(st, h, info)
end

function complete(st::PendingBody, h::Ptr{Cvoid}, info::BodyInfoC)
    return_lent!(st)
    k = st.kind
    if k == K_FIXED
        v = st.vec
        length(v) == info.len || resize!(v, info.len)
        return new_request(st.head, String(v))
    elseif k == K_CHUNKED
        if st.over
            note(st.srv, "413 for $(st.head.method) $(st.head.uri): chunked body over body_in_memory = $(st.srv.options.body_in_memory)")
            reject_now(h, 413)
            return nothing
        end
        return new_request(st.head, String(gather_blocks!(st)))
    elseif k == K_CALLBACK
        st.failed && (reject_now(h, 500); return nothing)
        req = new_request(st.head, "")
        s = BodyStream()
        s.received = Int(info.len)
        finish!(s)
        insert!(extensions(req), BodyIO(s))
        return req
    elseif k == K_QUEUE
        s = st.stream::BodyStream
        finish!(s)
        st.run === nothing || return st.run
        req = new_request(st.head, "")
        insert!(extensions(req), BodyIO(s))
        return req
    end
    io = st.file::IOStream
    if st.failed
        close(io)
        reject_now(h, 500)
        return nothing
    end
    seekstart(io)
    req = new_request(st.head, "")
    insert!(extensions(req), BodyIO(io))
    req
end

function unlinked_tempfile()
    path, io = mktemp(; cleanup = false)
    rm(path)
    io
end

# The whole body arrived with its head, so before_body runs now.
function complete_view(@nospecialize(srv::Server), h::Ptr{Cvoid}, info::BodyInfoC)
    n = Int(info.len)
    head = read_head(h, n)
    d = try
        decide(srv, head)
    catch e
        log_error("before_body", e, catch_backtrace())
        reject_now(h, 500)
        return nothing
    end
    if d isa Reject
        note(srv, "rejected $(head.method) $(head.uri) with $(d.status)")
        reject_now(h, d.status)
        return nothing
    elseif d isa Buffer
        if n > srv.options.body_in_memory
            note(srv, "413 for $(head.method) $(head.uri): $n bytes is over body_in_memory")
            reject_now(h, 413)
            return nothing
        end
        return new_request(head, unsafe_string(info.data, n))
    elseif d isa Spool
        io = unlinked_tempfile()
        unsafe_write(io, info.data, n)
        seekstart(io)
        req = new_request(head, "")
        insert!(extensions(req), BodyIO(io))
        return req
    end
    s = d::Stream
    req = new_request(head, "")
    bs = BodyStream()
    if s.on_chunk !== nothing
        try
            s.on_chunk(unsafe_wrap(Array, info.data, n))
        catch e
            log_error("a Stream on_chunk callback", e, catch_backtrace())
            reject_now(h, 500)
            return nothing
        end
        bs.received = n
    else
        chunk = Vector{UInt8}(undef, n)
        unsafe_copyto!(pointer(chunk), info.data, n)
        push_chunk!(bs, chunk)
    end
    finish!(bs)
    insert!(extensions(req), BodyIO(bs))
    req
end

const ON_BODY_HEADERS = Ref{Ptr{Cvoid}}(C_NULL)
const ON_BODY_DATA = Ref{Ptr{Cvoid}}(C_NULL)
const ON_BODY_ABORT = Ref{Ptr{Cvoid}}(C_NULL)
const ON_STREAM_BUF = Ref{Ptr{Cvoid}}(C_NULL)

function init_body()
    for c in 1:CHUNK_CLASSES
        sizehint!(CHUNK_FREE[c], CHUNK_KEEP ÷ (CHUNK_MIN << (c - 1)))
    end
    (@ccall LIBFJL.fjl_sizeof_body_plan()::Csize_t) == sizeof(BodyPlanC) || error("Facil: http1_body_plan_s size mismatch")
    (@ccall LIBFJL.fjl_sizeof_body_info()::Csize_t) == sizeof(BodyInfoC) || error("Facil: http1_body_info_s size mismatch")
    ON_BODY_HEADERS[] = @cfunction(on_body_headers, Cvoid, (Ptr{Cvoid}, Int64, Ptr{BodyPlanC}))
    ON_BODY_DATA[] = @cfunction(on_body_data, Cint, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{UInt8}, Csize_t))
    ON_BODY_ABORT[] = @cfunction(on_body_abort, Cvoid, (Ptr{Cvoid}, Int32))
    ON_STREAM_BUF[] = @cfunction(on_stream_buf, Ptr{UInt8}, (Ptr{Cvoid}, Csize_t, Ptr{Csize_t}))
    @ccall LIBFJL.fjl_body_configure(ON_BODY_HEADERS[]::Ptr{Cvoid}, ON_BODY_DATA[]::Ptr{Cvoid}, ON_BODY_ABORT[]::Ptr{Cvoid},
                                     typemax(Csize_t)::Csize_t, 0::Csize_t,
                                     ON_STREAM_BUF[]::Ptr{Cvoid})::Cint
    nothing
end
