"""
    ServerOptions(; kw...)

The keywords of [`serve!`](@ref) and [`serve`](@ref), checked once.
"""
# Mutable so that reading it through an untyped `Server` does not copy it.
mutable struct ServerOptions
    const inline::Bool
    const reactors::Int
    const max_header_size::Int
    const max_body_size::Int
    const timeout::Int
    const verbose::Bool
    const body_in_memory::Int
    const before_body::Any
    const header_timeout::Int
    const max_pending_output::Int
    const shutdown_grace::Float64
    const http2::Bool
    const http2_max_concurrent_streams::Int
    const http2_max_frame_size::Int
    const http2_initial_window_size::Int
    const http2_connection_window_size::Int
    const http2_websockets::Bool
    const http3::Bool
    const http3_max_concurrent_streams::Int
    const http3_initial_window_size::Int
    const http3_connection_window_size::Int
    const http3_max_connections::Int
    const http3_retry::Symbol
    const alt_svc_max_age::Int
end

ServerOptions(; kw...) = (check_keywords(kw); server_options(Dict{Symbol,Any}(kw)))

# Reads the options from `serve!`'s keywords; the other keywords are ignored here.
function server_options(kw::Dict{Symbol,Any})
    verbose = get(kw, :verbose, false)::Bool
    inline = get(kw, :inline, false)::Bool
    inline = inline || run_inline_anyway(verbose)
    reactors = get(kw, :reactors, 1)::Integer
    max_header_size = get(kw, :max_header_size, 32 * 1024)::Integer
    max_body_size = get(kw, :max_body_size, 50 * 1024 * 1024)::Integer
    timeout = get(kw, :timeout, 40)::Integer
    body_in_memory = get(kw, :body_in_memory, 16 * 1024 * 1024)::Integer
    before_body = get(kw, :before_body, default_before_body)
    header_timeout = get(kw, :header_timeout, 30)::Integer
    max_pending_output = get(kw, :max_pending_output, 16 * 1024 * 1024)::Integer
    shutdown_grace = get(kw, :shutdown_grace, 10)::Real
    http2 = get(kw, :http2, true)::Bool
    h2_streams = get(kw, :http2_max_concurrent_streams, 100)::Integer
    h2_frame = get(kw, :http2_max_frame_size, 16384)::Integer
    h2_window = get(kw, :http2_initial_window_size, 1024 * 1024)::Integer
    h2_conn_window = get(kw, :http2_connection_window_size, 4 * 1024 * 1024)::Integer
    h2_websockets = get(kw, :http2_websockets, true)::Bool
    1 <= h2_streams <= 2^31 - 1 || throw(ArgumentError("http2_max_concurrent_streams must be between 1 and 2^31 - 1"))
    16384 <= h2_frame <= 16777215 || throw(ArgumentError("http2_max_frame_size must be between 16384 and 16777215 bytes"))
    1 <= h2_window <= 2^31 - 1 || throw(ArgumentError("http2_initial_window_size must be between 1 and 2^31 - 1 bytes"))
    65535 <= h2_conn_window <= 2^31 - 1 || throw(ArgumentError("http2_connection_window_size must be between 65535 and 2^31 - 1 bytes"))
    http3 = get(kw, :http3, false)::Bool
    h3_streams = get(kw, :http3_max_concurrent_streams, 100)::Integer
    h3_window = get(kw, :http3_initial_window_size, 1024 * 1024)::Integer
    h3_conn_window = get(kw, :http3_connection_window_size, 4 * 1024 * 1024)::Integer
    h3_conns = get(kw, :http3_max_connections, 10_000)::Integer
    h3_retry = http3_retry_mode(get(kw, :http3_retry, :auto))
    alt_svc_max_age = get(kw, :alt_svc_max_age, 86_400)::Integer
    1 <= h3_streams <= 2^31 - 1 || throw(ArgumentError("http3_max_concurrent_streams must be between 1 and 2^31 - 1"))
    1024 <= h3_window <= 2^31 - 1 || throw(ArgumentError("http3_initial_window_size must be between 1024 and 2^31 - 1 bytes"))
    h3_window <= h3_conn_window <= 2^31 - 1 || throw(ArgumentError("http3_connection_window_size must be between http3_initial_window_size and 2^31 - 1 bytes"))
    1 <= h3_conns <= 2^31 - 1 || throw(ArgumentError("http3_max_connections must be between 1 and 2^31 - 1"))
    0 <= alt_svc_max_age <= 2^31 - 1 || throw(ArgumentError("alt_svc_max_age must be between 0 (no Alt-Svc header) and 2^31 - 1 seconds"))
    reactors >= 1 || throw(ArgumentError("reactors must be at least 1"))
    max_header_size >= 1024 || throw(ArgumentError("max_header_size must be at least 1024 bytes"))
    max_body_size >= 0 || throw(ArgumentError("max_body_size must not be negative"))
    1 <= timeout <= 255 || throw(ArgumentError("timeout must be between 1 and 255 seconds"))
    body_in_memory >= 0 || throw(ArgumentError("body_in_memory must not be negative"))
    0 <= header_timeout <= 3600 || throw(ArgumentError("header_timeout must be between 0 (off) and 3600 seconds"))
    max_pending_output >= 0 || throw(ArgumentError("max_pending_output must not be negative"))
    shutdown_grace >= 0 || throw(ArgumentError("shutdown_grace must not be negative"))
    ServerOptions(inline, reactors, max_header_size, max_body_size, timeout, verbose,
                  body_in_memory, before_body, header_timeout, max_pending_output, shutdown_grace,
                  http2, h2_streams, h2_frame, h2_window, h2_conn_window, h2_websockets,
                  http3, h3_streams, h3_window, h3_conn_window, h3_conns, h3_retry, alt_svc_max_age)
end

function http3_retry_mode(x)
    x === :auto && return :auto
    x === true && return :always
    x === false && return :never
    throw(ArgumentError("http3_retry must be :auto, true or false"))
end

const SERVE_KEYWORDS = (fieldnames(ServerOptions)..., :tls, :public_folder, :dotfiles, :symlinks,
                        :static_cache_control, :compress, :gc_headroom, :listener)

function edit_distance(a::AbstractString, b::AbstractString)
    x, y = collect(a), collect(b)
    row = collect(0:length(y))
    for i in eachindex(x)
        prev, row[1] = row[1], i
        for j in eachindex(y)
            cur = min(row[j+1] + 1, row[j] + 1, prev + (x[i] != y[j]))
            prev, row[j+1] = row[j+1], cur
        end
    end
    row[end]
end

# Throws for a keyword that `serve!` does not take, naming the closest one.
function check_keywords(@nospecialize(kw))
    for k in keys(kw)
        k in SERVE_KEYWORDS && continue
        name = string(k)
        d, best = findmin(v -> edit_distance(name, string(v)), SERVE_KEYWORDS)
        hint = d <= max(2, length(name) ÷ 3) ? "; did you mean `$(SERVE_KEYWORDS[best])`?" : "."
        throw(ArgumentError("serve and serve! have no keyword `$name`$hint Valid keywords: " *
                            join(sort!(collect(string.(SERVE_KEYWORDS))), ", ") * "."))
    end
    nothing
end

const OPEN, CLOSING, CLOSED = 0, 1, 2

"""
    Server

A listening HTTP server, returned by [`serve!`](@ref).

A `Server` is not constructed directly. It supports:

| Call | Result |
|:--|:--|
| [`close(server; grace = 0)`](@ref Base.close(::Server)) | stop listening and close its connections |
| [`wait(server)`](@ref Base.wait(::Server)) | block until it has stopped |
| [`isopen(server)`](@ref Base.isopen(::Server)) | `true` until `close` is called |
| [`port(server)`](@ref HTTPTypes.port(::Server)) | the port it listens on |
| [`Facil.connections(server)`](@ref) | open connections |
| [`reload!(server; cert, key)`](@ref reload!) | replace an HTTPS server's certificate |

`show` prints the address and state, for example
`Facil.Server("127.0.0.1", 8080, open)`. The states are `open`, `closing`
(after `close`, while connections finish) and `closed`.

Every server in a process shares one reactor. A process may run several
servers, each with its own handler, limits and `inline` setting.

# Examples
```jldoctest
julia> using Facil

julia> server = serve!(req -> "ok", 0);

julia> isopen(server)
true

julia> close(server); wait(server)

julia> isopen(server)
false
```
"""
mutable struct Server{F}
    const handler::F
    const host::String
    const port::Int
    const options::ServerOptions
    @atomic cserver::Ptr{Cvoid}
    @atomic state::Int
    const closed::Base.Event
    @atomic users::Int
end

Server{F}(handler::F, host, port, options, cserver, state, closed) where {F} =
    Server{F}(handler, host, port, options, cserver, state, closed, 0)

# Calls f(cserver), or returns `released` once facil.io has released the C
# server. on_release clears the pointer and waits for calls in progress, so
# the C server outlives every call that saw it.
function with_cserver(f, s::Server, released)
    @atomic s.users += 1
    try
        cs = @atomic s.cserver
        cs == C_NULL ? released : f(cs)
    finally
        @atomic s.users -= 1
    end
end

const LIVE = Dict{Ptr{Cvoid},Server}()
const LIVE_LOCK = ReentrantLock()
const ON_REQUEST = Ref{Ptr{Cvoid}}(C_NULL)
const ON_UPGRADE = Ref{Ptr{Cvoid}}(C_NULL)
const ON_CLOSED = Ref{Ptr{Cvoid}}(C_NULL)
const ON_RELEASE = Ref{Ptr{Cvoid}}(C_NULL)

"""
    isopen(server::Server) -> Bool

Whether `server` is still accepting connections.

Returns `true` from [`serve!`](@ref) until [`close`](@ref Base.close(::Server))
is called on it (or the reactor stops), and `false` afterwards, including while
its last connections are still finishing. Use [`wait`](@ref Base.wait(::Server))
to learn when those are gone.
"""
Base.isopen(s::Server) = (@atomic s.state) == OPEN
"""
    port(server::Server) -> Int

The TCP port `server` listens on.

For a server started on port `0` this is the free port Facil picked, which is
how tests find their server.

# Examples
```jldoctest
julia> using Facil

julia> server = serve!(req -> "ok", 0);

julia> 1024 <= port(server) <= 65535
true

julia> close(server)
```
"""
HTTPTypes.port(s::Server) = s.port
"""
    wait(server::Server)

Block the calling task until `server` has stopped: it no longer listens and
every one of its connections is closed.

Returns `nothing`. Returns at once for a server that is already closed.
[`serve`](@ref) is `serve!` followed by `wait`. Pair it with
[`close`](@ref Base.close(::Server)) from another task, a timer or a signal;
on its own it blocks for as long as the server runs.
"""
Base.wait(s::Server) = (wait(s.closed); nothing)

function Base.show(io::IO, s::Server)
    st = ("open", "closing", "closed")[(@atomic s.state)+1]
    print(io, "Facil.Server(\"", s.host, "\", ", s.port, ", ", st, ")")
end

"""
    close(server::Server; grace = 0)

Stop `server`. Returns `nothing` at once; [`wait(server)`](@ref Base.wait(::Server))
blocks until it has stopped.

# Keywords
- `grace::Real = 0`: seconds that requests in progress get to finish.
  - `0`: stop listening and close every connection as soon as the output
    already queued for it is sent. A handler that is still running finishes,
    but its response is discarded.
  - `> 0`: stop listening, let each request in progress reply (the reply
    closes its connection), close idle connections within about 2 seconds
    and WebSockets at once, and close whatever is left after `grace` seconds. Other servers in the
    process are not affected.

# Notes
- Calling `close` again, or on a closed server, does nothing.
- The reactor keeps running for the life of the process; closing a server
  closes only its listener and its connections.
- Each WebSocket of the server gets its `on_shutdown` callback and a `1001`
  close frame, then `on_close`; with `grace`, as soon as the drain starts.
  Streamed responses and event streams are cut; their `isopen(io)` turns
  `false`. With `grace`, they keep the server open until `grace` runs out.
- [`serve`](@ref) calls `close` for you on Ctrl-C at the REPL, and
  `close(server; grace = shutdown_grace)` on SIGTERM.

# Examples
```jldoctest
julia> using Facil

julia> server = serve!(req -> "ok", 0);

julia> close(server; grace = 5)

julia> wait(server)

julia> occursin("closed", string(server))
true
```

See the [shutdown guide](@ref shutdown-guide).
"""
function Base.close(s::Server; grace::Real = 0)
    grace > 0 && return drain_server!(s, grace)
    _, ok = @atomicreplace s.state OPEN => CLOSING
    ok || return nothing
    if with_cserver(cs -> @ccall(LIBFJL.fjl_http_close(cs::Ptr{Cvoid})::Cint), s, Cint(-1)) != 0
        # The reactor stopped, and every listener and connection with it.
        @atomic s.state = CLOSED
        notify(s.closed)
    end
    nothing
end

"""
    Facil.connections(server::Server) -> Int

The number of connections `server` holds open right now: idle keep-alive
connections, requests in progress, streams, and WebSockets upgraded on it
(a WebSocket on an HTTP/2 stream counts as one more connection).
`0` for a closed server. Useful for a metrics endpoint or to watch a drain.
"""
connections(s::Server) = (@atomic s.state) == CLOSED ? 0 :
    with_cserver(cs -> Int(@ccall LIBFJL.fjl_http_connections(cs::Ptr{Cvoid})::Csize_t), s, 0)

"""
    Facil.http2_stats() -> NamedTuple

Counters of the HTTP/2 connections of every server in the process, since it
started:

| Field | Counts |
|:--|:--|
| `connections` | HTTP/2 connections accepted |
| `open` | HTTP/2 connections open now |
| `streams` | streams (requests) clients opened |
| `requests` | requests handed to a handler or answered from `public_folder` |
| `resets` | streams the client cancelled with `RST_STREAM` |
| `abuse` | connections ended for spending a frame budget (`ENHANCE_YOUR_CALM`) |
| `goaways` | `GOAWAY` frames sent |
| `refused` | streams refused because too many requests were in progress |
| `websockets` | WebSockets accepted on an HTTP/2 stream |

`streams - requests` is what never reached a handler: cancelled first,
malformed, refused or rejected. See the [HTTP/2 guide](@ref http2-guide).

# Examples
```jldoctest
julia> using Facil

julia> Facil.http2_stats().open >= 0
true
```
"""
function http2_stats()
    out = zeros(UInt64, 9)
    @ccall LIBFJL.fjl_h2_stats(out::Ptr{UInt64})::Cvoid
    (connections = Int(out[1]), open = Int(out[2]), streams = Int(out[3]), requests = Int(out[4]),
     resets = Int(out[5]), abuse = Int(out[6]), goaways = Int(out[7]), refused = Int(out[8]),
     websockets = Int(out[9]))
end

"""
    Facil.http3_available() -> Bool

Whether the C library was built with HTTP/3. It is when the OpenSSL that
Julia loads is 3.5 or newer; `serve!(...; http3 = true)` throws otherwise.

# Examples
```jldoctest
julia> using Facil

julia> Facil.http3_available() isa Bool
true
```
"""
http3_available() = (@ccall LIBFJL.fjl_h3_available()::Cint) != 0

"""
    Facil.http3_stats() -> NamedTuple

Counters of the HTTP/3 (QUIC) connections of every server in the process,
since it started:

| Field | Counts |
|:--|:--|
| `connections` | QUIC connections accepted (a handshake was started) |
| `open` | QUIC connections open now |
| `handshakes` | handshakes completed |
| `streams` | request streams clients opened |
| `requests` | requests handed to a handler or answered from `public_folder` |
| `resets` | request streams the client cancelled |
| `abuse` | connections ended for excessive load (`H3_EXCESSIVE_LOAD`) |
| `goaways` | `GOAWAY` frames sent |
| `retries` | Retry packets sent (address validation) |
| `stateless_resets` | stateless resets sent for packets of unknown connections |
| `version_negotiations` | Version Negotiation packets sent |
| `datagrams_in`, `datagrams_out` | UDP datagrams received and sent |
| `bytes_in`, `bytes_out` | UDP payload bytes received and sent |
| `send_blocked` | sends the socket refused for the moment and that were retried |

All zero when HTTP/3 was never enabled. See the [HTTP/3 guide](@ref http3-guide).

# Examples
```jldoctest
julia> using Facil

julia> Facil.http3_stats().open >= 0
true
```
"""
function http3_stats()
    out = zeros(UInt64, 16)
    @ccall LIBFJL.fjl_h3_stats(out::Ptr{UInt64})::Cvoid
    (connections = Int(out[1]), open = Int(out[2]), handshakes = Int(out[3]), streams = Int(out[4]),
     requests = Int(out[5]), resets = Int(out[6]), abuse = Int(out[7]), goaways = Int(out[8]),
     retries = Int(out[9]), stateless_resets = Int(out[10]), version_negotiations = Int(out[11]),
     datagrams_in = Int(out[12]), datagrams_out = Int(out[13]), bytes_in = Int(out[14]),
     bytes_out = Int(out[15]), send_blocked = Int(out[16]))
end

function on_request(h::Ptr{Cvoid})
    try
        srv = unsafe_pointer_to_objref(fjl_server_udata(h))::Server
        handle(srv, h)
    catch e
        callback_error("on_request", e, catch_backtrace())
    end
    nothing
end

function handle(@nospecialize(srv::Server), h::Ptr{Cvoid})
    req = try
        read_request(srv, h)
    catch
        fail(h, 400)
        return nothing
    end
    req === nothing && return nothing
    req isa StreamRun && return handle_stream_async(h, req)
    srv.options.inline || return handle_async(srv, h, req)
    inline_begin(req, h)
    res = try
        srv.handler(req)
    catch e
        inline_end()
        code = error_status(e)
        code == 500 && log_error("a request handler", e, catch_backtrace())
        fail(h, code)
        return nothing
    end
    res isa Response{String} || res isa Response{Nothing} || keep_connection!(req, res)
    inline_end()
    try
        res isa Response{String} ? respond(h, res) : respond(h, res)
    catch e
        log_error("a request handler's result", e, catch_backtrace())
        fail(h, 500)
    end
    nothing
end

# Upgrade requests (WebSocket, and SSE by Accept header) reach the same handler.
on_upgrade(h::Ptr{Cvoid}, ::Ptr{UInt8}, ::Csize_t) = on_request(h)

fail(h::Ptr{Cvoid}, status::Int) = (@ccall LIBFJL.fjl_resp_error(h::Ptr{Cvoid}, status::Cint)::Cint; nothing)

function on_closed(settings::Ptr{Cvoid})
    try
        srv = unsafe_pointer_to_objref(fjl_settings_udata(settings))::Server
        @atomic srv.state = CLOSED
        notify(srv.closed)
    catch e
        callback_error("closing a server", e, catch_backtrace())
    end
    nothing
end

function on_release(udata::Ptr{Cvoid})
    try
        srv = locked(() -> pop!(LIVE, udata, nothing), LIVE_LOCK)
        if srv !== nothing
            @atomic srv.cserver = C_NULL
            while (@atomic srv.users) != 0
                ccall(:jl_cpu_pause, Cvoid, ())
                GC.safepoint()
            end
        end
    catch e
        callback_error("releasing a server", e, catch_backtrace())
    end
    nothing
end

const EADDRINUSE = Sys.isapple() ? 48 : 98

function listen!(srv::Server, cs::Ptr{Cvoid}, host::String, port::String, fd::Int)
    call = GC.@preserve host port await_call(c -> @ccall LIBFJL.fjl_http_listen_async(
        cs::Ptr{Cvoid}, pointer(host)::Ptr{UInt8}, pointer(port)::Ptr{UInt8}, fd::Cint, c::Ptr{FjlCall})::Cint)
    call === nothing && error("Facil: the reactor is not running")
    call.result >= 0 ? 0 : Int(call.err)
end

"""
    serve!(handler, host = "127.0.0.1", port = 8080; kw...) -> Server
    serve!(handler, port::Integer; kw...) -> Server
    serve!(handler, listener::Facil.Listener; kw...) -> Server

Start an HTTP server and return it without blocking.

`handler` is called once per request with a [`Request`](@ref)`{String}` and
returns the response. It is the first argument, so `do` syntax works.

# Arguments
- `handler`: any callable `handler(req) -> result`. `result` is one of
  - a [`Response`](@ref) whose body is a `String`, a `Vector{UInt8}` or `nothing`;
  - a `String`, sent as `200` with `content-type: text/plain; charset=utf-8`;
  - what [`stream`](@ref), [`sse`](@ref), [`sendfile`](@ref) or [`websocket`](@ref) returns.
- `host::AbstractString = "127.0.0.1"`: the address to bind. `"0.0.0.0"` listens
  on every IPv4 interface, `"::1"` and `"::"` are the IPv6 forms, and a host
  name such as `"localhost"` is resolved.
- `port::Integer = 8080`: `0` to `65535`. `0` picks a free port; read it back
  with [`port(server)`](@ref HTTPTypes.port(::Server)).

# Keywords
Handlers and threads (see the [handlers guide](@ref handlers-guide)):
- `inline::Bool = false`: `false` runs the handler on a task of Facil's worker
  pool, so it may block (wait for I/O, take a lock, call [`Facil.sleep`](@ref)).
  `true` runs it on the reactor thread, inside the event loop: less work per
  request, but a handler that blocks stalls every connection on that thread.
  When Julia has one thread (`julia -t 1`) handlers always run inline.
- `reactors::Integer = 1`: reactor threads. Process-wide: the first server
  fixes the number and a later server asking for another throws.

Limits (see [Limits](@ref limits-reference)):
- `max_header_size::Integer = 32768`: bytes of request head; more gets a `431`. At least 1024.
- `max_body_size::Integer = 50 MiB`: bytes of request body; more gets a `413`.
- `body_in_memory::Integer = 16 MiB`: largest body [`Buffer`](@ref) keeps in memory; more gets a `413`.
- `timeout::Integer = 40`: seconds an idle connection is kept open, `1` to `255`.
- `header_timeout::Integer = 30`: seconds a client has to send a complete
  request head. A client still trickling its head after that gets a `408` and
  is disconnected; one that has gone silent is closed by `timeout` instead.
  `0` turns the check off, at most `3600`. Process-wide: the last server
  started sets it.
- `max_pending_output::Integer = 16 MiB`: a client with more unsent response
  bytes than this that stops reading for about 3 seconds is disconnected; `0`
  turns the check off.

Request bodies (see the [request bodies guide](@ref bodies-guide)):
- `before_body = head -> Buffer()`: called with a [`RequestHead`](@ref) when a
  request has a body, before the body is read. Returns [`Buffer`](@ref)`()`,
  [`Stream`](@ref)`()`, [`Spool`](@ref)`()` or [`Reject`](@ref)`(status)`. It
  runs on the reactor thread and must not block.

Responses:
- `compress = false`: `true` or a [`CompressOptions`](@ref) compresses handler
  results (zstd, brotli or gzip, chosen from `Accept-Encoding`), on the thread
  that ran the handler.
- `public_folder::Union{Nothing,AbstractString} = nothing`: a directory whose
  files are served for `GET`, `HEAD` and `OPTIONS` before the handler is
  called; requests that match no file reach the handler. See [`sendfile`](@ref)
  for the headers. A path with an encoded NUL (`%00`) gets a `400`. A
  directory asked for without its trailing slash gets a `301` to the path
  with the slash when it has an `index.html`.
- `dotfiles::Symbol = :deny`: does not serve a file whose path has a part
  that starts with a dot (`.env`, `.git/config`); such a request reaches the
  handler as if the file did not exist. A `.well-known` part (RFC 8615) is
  served all the same. `:serve` serves dotfiles too. Needs `public_folder`.
- `static_cache_control = "max-age=3600"`: the `cache-control` header sent
  with `public_folder` files, for example `"public, max-age=31536000,
  immutable"` for fingerprinted assets or `"no-cache"` to make clients
  revalidate every time; `nothing` sends none. Needs `public_folder`.
- `symlinks::Symbol = :follow`: `:inside` does not serve a file that resolves,
  through symbolic links, to a place outside `public_folder`; such a request
  reaches the handler. Needs `public_folder`.

HTTPS:
- `tls = nothing`: a [`TLSConfig`](@ref) makes this an HTTPS server.

HTTP/2 (see the [HTTP/2 guide](@ref http2-guide)):
- `http2::Bool = true`: answer HTTP/2 beside HTTP/1.1 on the same port, with
  the same handler. Clients reach it by ALPN on HTTPS, and on plain HTTP by
  prior knowledge or `Upgrade: h2c`. `false` leaves the server on HTTP/1.1.
- `http2_max_concurrent_streams::Integer = 100`: requests a client may have
  in progress on one connection; more are refused and the client retries.
- `http2_max_frame_size::Integer = 16384`: largest frame a client may send,
  `16384` to `16777215`.
- `http2_initial_window_size::Integer = 1 MiB`: bytes of request body a
  client may send on a stream before the server has taken them.
- `http2_connection_window_size::Integer = 4 MiB`: the same for all streams
  of a connection together, at least `65535`.
- `http2_websockets::Bool = true`: accept WebSockets on HTTP/2 streams
  (RFC 8441, what a browser uses once it has an HTTP/2 connection to the
  server). The handler sees such a request as the HTTP/1.1 upgrade it stands
  for. `false` stops announcing the feature, and clients open WebSockets
  over HTTP/1.1 instead.

HTTP/3 (see the [HTTP/3 guide](@ref http3-guide)):
- `http3::Bool = false`: also serve HTTP/3 (QUIC) on a UDP socket of the
  listener's port number. Needs `tls`, TLS 1.3 and OpenSSL 3.5 or newer
  ([`Facil.http3_available`](@ref)).
- `http3_max_concurrent_streams::Integer = 100`: requests a client may have
  in progress on one QUIC connection.
- `http3_initial_window_size::Integer = 1 MiB`, `http3_connection_window_size::Integer = 4 MiB`:
  bytes of request body a client may send, on one stream and on all streams
  of a connection, before the server has taken them.
- `http3_max_connections::Integer = 10000`: QUIC connections the server holds.
- `http3_retry = :auto`: make a client prove its address with a Retry packet
  first: `:auto` under load, `true` always, `false` never.
- `alt_svc_max_age::Integer = 86400`: lifetime, in seconds, of the `alt-svc`
  header that tells HTTP/1.1 and HTTP/2 clients about HTTP/3; `0` sends none.

Several processes on one port (see the [several processes guide](@ref cluster-guide)):
- `listener = nothing`: a [`Facil.Listener`](@ref), a socket that is already
  listening, to serve on instead of binding `host` and `port`, which are
  then ignored. `listener = Facil.inherited_listener()` serves the socket a
  [`Facil.cluster`](@ref) launcher handed to this process, and binds `host`
  and `port` as usual when the program was started by hand.

Operation:
- `shutdown_grace::Real = 10`: seconds [`serve`](@ref) gives requests in
  progress when the process gets SIGTERM. See [`serve`](@ref) for what
  differs on Julia 1.10 and 1.11.
- `verbose::Bool = false`: write one line to stderr at start-up (address,
  threads, limits), one for each request that `before_body` rejects or that
  is over `body_in_memory`, and one when the server starts to drain.
- `gc_headroom::Integer = 0`: bytes of heap headroom; see [`Facil.gc_headroom!`](@ref).

# Returns
The running [`Server`](@ref). The listener is bound when `serve!` returns, so a
client may connect at once.

# Throws
- `ArgumentError`: an unknown keyword (the message names the closest valid
  one), a keyword out of range, `port` outside `0:65535`, a NUL in
  `host`, `public_folder` that is not a directory, `dotfiles`, `symlinks`
  or `static_cache_control` with another value or without `public_folder`,
  `tls` that is not a
  `TLSConfig`, `reactors` different from the
  reactor already running, or a `listener` that is not a `Facil.Listener`
  or already serves a server.
- `SystemError`: the address could not be bound, for example
  `Address already in use` when another process holds the port.

# What Facil does around the handler
- A handler that throws, or returns anything not listed above, gives a `500`
  with the body `Internal Server Error`. The error and its stack trace are
  written to stderr, at most once per error type and call site every 10
  seconds. A [`MultipartError`](@ref) is answered with its own status
  instead and is not logged.
- A request whose target or header names HTTPTypes rejects gets a `400`
  without reaching the handler. So does a request without a `Host` header,
  and one whose request line has a space inside the target. (An HTTP/2
  request without `:authority` or `host` has its stream reset instead.)
- The status line carries the status you return, with
  `canonical_reason(status)` as its phrase, or `Unknown` when it has none.
  A `1xx`, `204` or `304` response is sent without its body and without
  `content-length`.
- `content-length` (or chunked framing) is always set by Facil; a
  `content-length` or `transfer-encoding` you set is ignored. Over HTTP/2
  `connection`, `keep-alive`, `transfer-encoding` and `upgrade` are not sent. A non-empty body
  without `content-type` gets `text/plain; charset=utf-8` (a `String`) or
  `application/octet-stream` (bytes). facil.io adds `date`, `last-modified`
  and `connection` when you did not set them.
- A response body is sent without a copy. Do not change a `Vector{UInt8}`
  after returning it.
- A `HEAD` request gets the head your handler produced, without the body.
- A client that disconnects while its handler runs does not stop the
  handler: it finishes and its result is discarded. A handler can ask with
  [`isconnected`](@ref) or [`cancel_token`](@ref) and stop itself.
- [`client_address`](@ref) and [`client_certificate`](@ref) tell who sent
  the request.

# Examples
```jldoctest
julia> using Facil

julia> import Downloads

julia> server = serve!(0) do req
           if path(uri(req)) == "/"
               Response(StatusCodes.OK, "home")
           else
               Response(StatusCodes.NOT_FOUND, "no such page")
           end
       end;

julia> base = "http://127.0.0.1:\$(port(server))";

julia> String(take!(Downloads.download(base * "/", IOBuffer())))
"home"

julia> Downloads.request(base * "/nope").status
404

julia> close(server)
```

`serve!` with options, as a server meant for short non-blocking handlers:

```jldoctest
julia> using Facil

julia> server = serve!(req -> "pong", "127.0.0.1", 0; inline = true, max_body_size = 1024, timeout = 10);

julia> isopen(server)
true

julia> close(server)
```

See also [`serve`](@ref), [`Server`](@ref), and the
[configuration reference](@ref configuration-reference).
"""
serve!(handler, port::Integer; kw...) = serve!(handler, "127.0.0.1", port; kw...)
serve!(handler, listener::Listener; kw...) = serve!(handler, listener.host, listener.port; kw..., listener)

function serve!(handler, host::AbstractString = "127.0.0.1", port::Integer = 8080; kw...)
    check_keywords(kw)
    start_server(handler, String(host), 0 <= port <= 65535 ? Int(port) : -1, Dict{Symbol,Any}(kw))
end

# The work of `serve!`, compiled once in the package image instead of for every
# handler and keyword combination a script passes.
function start_server(@nospecialize(handler), h::String, port::Int, kw::Dict{Symbol,Any})
    public_folder = get(kw, :public_folder, nothing)::Union{Nothing,AbstractString}
    dotfiles = get(kw, :dotfiles, :deny)::Symbol
    symlinks = get(kw, :symlinks, :follow)::Symbol
    check_static_keywords(public_folder, kw)
    cache_control = static_cache_control(get(kw, :static_cache_control, DEFAULT_CACHE_CONTROL))
    gc_headroom = get(kw, :gc_headroom, 0)::Integer
    tls = get(kw, :tls, nothing)
    opts = server_options(kw)
    gc_headroom > 0 && gc_headroom!(gc_headroom)
    handler = wrap_handler(handler, compress_options(get(kw, :compress, false)))
    folder = static_folder(public_folder, symlinks)
    folder_flags = static_flags(dotfiles, symlinks) |
                   (cache_control === nothing ? PUBLIC_NO_CACHE_CONTROL : 0x00)
    tls === nothing || check_tls_options(tls, opts)
    listener = get(kw, :listener, nothing)
    listener isa Union{Nothing,Listener} ||
        throw(ArgumentError("listener must be a Facil.Listener or nothing, got $(typeof(listener))"))
    listener === nothing || ((h, port) = (listener.host, listener.port))
    opts.http3 && check_http3(tls)
    opts.http3 && listener !== nothing &&
        throw(ArgumentError("http3 = true cannot be combined with listener: the processes of a cluster would each need the UDP port, and QUIC packets of one connection would reach different processes"))
    0 <= port <= 65535 || throw(ArgumentError("port must be in 0:65535"))
    occursin('\0', h) && throw(ArgumentError("host must not contain NUL"))
    ensure_reactor(; threads = opts.reactors)
    n = fjl_reactor_threads()
    n == opts.reactors || throw(ArgumentError("the reactor is already running with $n thread(s); every server shares it, so reactors = $(opts.reactors) cannot be honoured"))
    attempts = port == 0 ? 20 : 1
    listener === nothing || take_listener!(listener)
    for _ in 1:attempts
        p = port == 0 ? Int(@ccall LIBFJL.fjl_http_free_port(h::Cstring)::Cint) : Int(port)
        p == 0 && error("Facil: no free port on $(repr(h))")
        srv::Server = Server{typeof(handler)}(handler, h, p, opts, C_NULL, OPEN, Base.Event())
        key = pointer_from_objref(srv)
        ctls = tls === nothing ? C_NULL : tls_object(tls)
        lo = ListenOptions(ON_REQUEST[]; on_upgrade = ON_UPGRADE[], on_finish = ON_CLOSED[], udata = key,
                           max_header_size = opts.max_header_size, max_body_size = opts.max_body_size,
                           timeout = opts.timeout, log = false, tls = ctls, http2 = opts.http2,
                           h2_max_concurrent_streams = opts.http2_max_concurrent_streams,
                           h2_max_frame_size = opts.http2_max_frame_size,
                           h2_initial_window_size = opts.http2_initial_window_size,
                           h2_connection_window_size = opts.http2_connection_window_size,
                           h2_websockets = opts.http2_websockets,
                           http3 = opts.http3,
                           h3_max_concurrent_streams = opts.http3_max_concurrent_streams,
                           h3_initial_window_size = opts.http3_initial_window_size,
                           h3_connection_window_size = opts.http3_connection_window_size,
                           h3_max_connections = opts.http3_max_connections,
                           h3_retry = opts.http3_retry === :always ? 1 : opts.http3_retry === :never ? 2 : 0,
                           alt_svc_max_age = opts.alt_svc_max_age,
                           public_folder = folder === nothing ? Ptr{UInt8}(C_NULL) : pointer(folder),
                           public_folder_flags = folder_flags,
                           cache_control = cache_control isa String ? pointer(cache_control) : Ptr{UInt8}(C_NULL))
        cs = GC.@preserve folder cache_control @ccall LIBFJL.fjl_http_server_new(Ref(lo)::Ptr{ListenOptions}, ON_RELEASE[]::Ptr{Cvoid})::Ptr{Cvoid}
        cs == C_NULL && (ctls == C_NULL || tls_free(ctls); error("Facil: could not allocate a server"))
        @atomic srv.cserver = cs
        apply_limits(cs, opts)
        locked(() -> (LIVE[key] = srv), LIVE_LOCK)
        err = listen!(srv, cs, h, string(p), listener === nothing ? 0 : listener.fd)
        if err == 0
            listener === nothing || listener_adopted(listener)
            return started(srv)
        end
        locked(() -> delete!(LIVE, key), LIVE_LOCK)
        @atomic srv.cserver = C_NULL
        @ccall LIBFJL.fjl_http_server_free(cs::Ptr{Cvoid})::Cvoid
        listener === nothing || release_listener!(listener)
        (port == 0 && err == EADDRINUSE) && continue
        throw(SystemError("Facil: listening on $h:$p", err))
    end
    error("Facil: no free port on $(repr(h)) after $attempts attempts")
end

function check_http3(tls)
    tls === nothing && throw(ArgumentError("http3 = true needs tls: HTTP/3 has no unencrypted form"))
    http3_available() || throw(ArgumentError("http3 = true needs OpenSSL 3.5 or newer; this Julia loads an older one, so Facil's C library was built without HTTP/3"))
    http3_tls_ok(tls) || throw(ArgumentError("http3 = true needs TLS 1.3; this TLSConfig allows nothing newer than TLS 1.2"))
    nothing
end

const GC_HEADROOM = Ref{Vector{UInt8}}(UInt8[])
const GC_HEADROOM_LOCK = ReentrantLock()

"""
    Facil.gc_headroom!(bytes::Integer) -> Int

Keep `bytes` of heap headroom so Julia's garbage collector runs less often.

Facil holds a block of `bytes` that is allocated but never written. The
collector sizes its heap from what is live, so it behaves as if that much more
were in use: fewer collections when handlers allocate large temporaries. The
block costs address space, not resident memory.

# Arguments
- `bytes`: the headroom wanted, `>= 0`.

# Returns
The headroom now held, in bytes. Headroom only grows: a smaller `bytes` than
before changes nothing, and `gc_headroom!(0)` just reports the current value.

# Throws
- `ArgumentError` if `bytes` is negative.

# Notes
Process-wide. `serve!(...; gc_headroom = n)` calls this. It does not help every
load: measure before keeping it (see the [performance guide](@ref performance-guide)).

# Examples
```jldoctest
julia> using Facil

julia> Facil.gc_headroom!(0) >= 0
true
```
"""
function gc_headroom!(bytes::Integer)
    bytes >= 0 || throw(ArgumentError("gc_headroom must not be negative"))
    lock(GC_HEADROOM_LOCK) do
        bytes > length(GC_HEADROOM[]) && (GC_HEADROOM[] = Vector{UInt8}(undef, bytes))
        length(GC_HEADROOM[])
    end
end

"""
    serve(handler, host = "127.0.0.1", port = 8080; kw...)
    serve(handler, port::Integer; kw...)

Start an HTTP server and block until it is closed.

Takes the arguments and keywords of [`serve!`](@ref) and throws what it throws.
Use `serve` as the last line of a server program and `serve!` when the program
has more to do (tests, several servers, a REPL session).

# Returns
`nothing`, once the server has stopped.

# Stopping
- At the REPL, Ctrl-C closes the server and `serve` returns.
- SIGTERM (`kill <pid>`, `systemctl stop`, `docker stop`) drains: a task
  calls `close(server; grace = shutdown_grace)` for every open server of the
  process (default 10 seconds), and the process exits with status 143. Julia
  prints its own `signal 15: Terminated` report to stderr first; that is not
  an error.
  On Julia 1.12 and later every handler can finish during the drain: the
  first `serve` moves Julia's event loop to a thread of its own
  (`Base.Experimental.make_io_thread`), because the thread that normally
  runs it is the one a signal interrupts. Julia 1.10 and 1.11 cannot do
  that: there a handler waiting on a socket, a file, a process or
  `Base.sleep` never returns and its client is cut off when the grace period
  ends. To drain those, call `close(server; grace)` yourself before the
  process is stopped; see the [shutdown guide](@ref shutdown-guide).
- In a script (`julia server.jl`), Ctrl-C ends the process the way Julia ends
  any script on SIGINT: Julia prints its `signal 2: Interrupt` report, then
  the same drain runs and the process exits.
- Under `julia -e`, or after `Base.exit_on_sigint(false)`, Ctrl-C does not
  stop `serve`. Send SIGTERM.
- Another task may call `close(server)`; `serve` does not hand you the server,
  so use [`serve!`](@ref) and [`wait`](@ref Base.wait(::Server)) for that.

# Examples
A complete program. Save it as `hello.jl`, run `julia -t 4 hello.jl`, then
open `http://127.0.0.1:8080/`:

```julia
using Facil

serve("127.0.0.1", 8080) do req
    Response(StatusCodes.OK, "hello")
end
```

This is `docs/examples/hello.jl`, which the documentation build starts and
requests. See the [shutdown guide](@ref shutdown-guide) for signals.
"""
function serve(handler, args...; kw...)
    srv = serve!(handler, args...; kw...)
    foreground!(srv, 1)
    try
        wait(srv)
    catch e
        e isa InterruptException || rethrow()
    finally
        foreground!(srv, -1)
        close(srv)
    end
    wait(srv)
    nothing
end

function init_server()
    init_http_tables()
    ON_REQUEST[] = @cfunction(on_request, Cvoid, (Ptr{Cvoid},))
    ON_UPGRADE[] = @cfunction(on_upgrade, Cvoid, (Ptr{Cvoid}, Ptr{UInt8}, Csize_t))
    ON_CLOSED[] = @cfunction(on_closed, Cvoid, (Ptr{Cvoid},))
    ON_RELEASE[] = @cfunction(on_release, Cvoid, (Ptr{Cvoid},))
    BODY_DEALLOC[] = @cfunction(body_released, Cvoid, (Ptr{Cvoid},))
    nothing
end
