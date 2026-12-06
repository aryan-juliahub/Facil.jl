# Listening sockets a server adopts instead of binding its own address.

const LISTENER_FREE, LISTENER_TAKEN = 0, 1

"""
    Facil.Listener(fd::Integer)

A TCP socket that is already bound and listening, for [`serve!`](@ref) to
serve on instead of binding an address itself.

The socket usually comes from another process: [`Facil.cluster`](@ref) hands
one to each worker (read it with [`Facil.inherited_listener`](@ref)), and
systemd socket activation passes one as descriptor `3`. Several processes that
serve the same listening socket share one port, and connections waiting on it
survive the exit of any one of them.

    serve(app; listener = Facil.Listener(3))
    serve(app, Facil.Listener(3))

`port(listener)` is the port it is bound to. A `Listener` serves one server:
`serve!` takes the descriptor over and closes it when that server stops
listening. `close(listener)` closes one that no server took.

# Throws
- `ArgumentError`: `fd` is not a listening TCP socket (IPv4 or IPv6) of this
  process, or is below `1`. Descriptor `0` is refused because Julia changes
  the blocking mode of its standard streams, and that mode is shared by every
  process holding the socket.

# Examples
```jldoctest
julia> using Facil

julia> l = Facil.open_listener("127.0.0.1", 0);

julia> server = serve!(req -> "ok", l);

julia> port(server) == port(l)
true

julia> close(server)
```

See also [`Facil.open_listener`](@ref), [`Facil.inherited_listener`](@ref),
and the [several processes guide](@ref cluster-guide).
"""
mutable struct Listener
    const fd::Int
    const host::String
    const port::Int
    const ready::String
    @atomic state::Int
end

function Listener(fd::Integer; ready::AbstractString = "")
    fd >= 1 || throw(ArgumentError("a Listener needs a descriptor of 1 or more, got $fd"))
    host = Vector{UInt8}(undef, 64)
    p = @ccall LIBFJL.fjl_listener_info(fd::Cint, host::Ptr{UInt8}, length(host)::Csize_t)::Cint
    p >= 0 || throw(ArgumentError("descriptor $fd is not a listening TCP socket ($(Libc.strerror(-p)))"))
    Listener(Int(fd), unsafe_string(pointer(host)), Int(p), String(ready), LISTENER_FREE)
end

HTTPTypes.port(l::Listener) = l.port
Base.isopen(l::Listener) = (@atomic l.state) == LISTENER_FREE
Base.show(io::IO, l::Listener) = print(io, "Facil.Listener(\"", l.host, "\", ", l.port, ", fd ", l.fd, ")")

function Base.close(l::Listener)
    _, ok = @atomicreplace l.state LISTENER_FREE => LISTENER_TAKEN
    ok && @ccall LIBFJL.fjl_listener_close(l.fd::Cint)::Cint
    nothing
end

"""
    Facil.open_listener(host = "127.0.0.1", port = 8080; reuse_port = false, backlog = 0) -> Listener

Bind `host:port` and start listening, without serving: no connection is
accepted until a server adopts the [`Facil.Listener`](@ref).

A launcher opens the socket once and hands it to its workers; this is what
[`Facil.cluster`](@ref) does. Connections that arrive before a worker serves
wait in the socket's queue.

# Arguments
- `host`, `port`: as for [`serve!`](@ref); port `0` picks a free port.

# Keywords
- `reuse_port::Bool = false`: set `SO_REUSEPORT`, so that other processes can
  bind the same address with the same option. On Linux the kernel then spreads
  new connections over the listening sockets; on macOS it gives them all to
  the socket bound last.
- `backlog::Integer = 0`: length of the queue of connections not yet
  accepted; `0` takes the system maximum (`SOMAXCONN`).

# Throws
- `ArgumentError`: `port` outside `0:65535`, a NUL in `host`.
- `SystemError`: the address could not be bound.

# Examples
```jldoctest
julia> using Facil

julia> l = Facil.open_listener("127.0.0.1", 0);

julia> 1024 <= port(l) <= 65535
true

julia> close(l)
```
"""
function open_listener(host::AbstractString = "127.0.0.1", port::Integer = 8080;
                       reuse_port::Bool = false, backlog::Integer = 0, ready::AbstractString = "")
    0 <= port <= 65535 || throw(ArgumentError("port must be in 0:65535"))
    occursin('\0', host) && throw(ArgumentError("host must not contain NUL"))
    fd = @ccall LIBFJL.fjl_listener_open(String(host)::Cstring, string(port)::Cstring, reuse_port::Cint, backlog::Cint)::Cint
    fd >= 0 || throw(SystemError("Facil: listening on $host:$port", -fd))
    try
        Listener(fd; ready)
    catch
        @ccall LIBFJL.fjl_listener_close(fd::Cint)::Cint
        rethrow()
    end
end

function take_listener!(l::Listener)
    _, ok = @atomicreplace l.state LISTENER_FREE => LISTENER_TAKEN
    ok || throw(ArgumentError("this Listener already serves a server, or was closed; a Listener serves one server"))
    nothing
end

release_listener!(l::Listener) = (@atomic l.state = LISTENER_FREE; nothing)

function listener_adopted(l::Listener)
    isempty(l.ready) || @ccall LIBFJL.fjl_fd_request(l.ready::Cstring, "ready $(getpid())\n"::Cstring, 0::Cint, 2000::Cint)::Cint
    nothing
end
