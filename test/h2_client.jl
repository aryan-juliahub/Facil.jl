# A small HTTP/2 client for the tests: prior knowledge on a plain socket, any
# number of streams, both flow-control windows, and the extended CONNECT of
# RFC 8441. A stream is an `IO`: WebSocket tests read and write frames on it
# as they do on a TCP socket. Response heads are decoded by nghttp2.
module H2Client

using Sockets
import Facil

export H2Conn, H2Stream, h2_connect, h2_request, ws_connect, wait_head, wait_closed, close_state, ended_cleanly,
       reset!, end_stream!,
       hold_window!, release_window!, MALFORMED_ENDS_CONNECTION

const LIB = Facil.nghttp2_jll.libnghttp2
const PREFACE = Vector{UInt8}("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
const DATA, HEADERS, RST, SETTINGS, PING, GOAWAY, WINDOW, CONT = 0x0, 0x1, 0x3, 0x4, 0x6, 0x7, 0x8, 0x9
const ENABLE_CONNECT_PROTOCOL = 8
# nghttp2 1.67.0 to 1.68.1 (Julia 1.13.0 and 1.13.1) answer a malformed request with
# GOAWAY(PROTOCOL_ERROR) and end the connection; every other release resets the stream only.
const MALFORMED_ENDS_CONNECTION = 0x014300 <= (@ccall Facil.LIBFJL.fjl_h2_nghttp2_version()::Cint) < 0x014500

u32(x) = UInt8[(x >> 24) & 0xff, (x >> 16) & 0xff, (x >> 8) & 0xff, x & 0xff]
get32(v, i) = (UInt32(v[i]) << 24) | (UInt32(v[i+1]) << 16) | (UInt32(v[i+2]) << 8) | v[i+3]
frame(t, flags, sid, payload = UInt8[]) = vcat(u32(length(payload))[2:4], UInt8[t, flags], u32(sid), payload)
function hpack_len(n)
    n < 127 && return UInt8[n]
    out = UInt8[127]
    n -= 127
    while n >= 128
        push!(out, (n & 0x7f) | 0x80)
        n >>= 7
    end
    push!(out, n)
    out
end
lit(name, value) = vcat(0x00, hpack_len(sizeof(name)), codeunits(name), hpack_len(sizeof(value)), codeunits(value))

mutable struct H2Conn
    sock::TCPSocket
    wlock::ReentrantLock
    cond::Threads.Condition
    streams::Dict{Int,Any}
    next_id::Int
    settings::Dict{Int,Int}
    got_settings::Bool
    window::Int
    goaway::Union{Nothing,NamedTuple{(:last, :code),Tuple{Int,Int}}}
    closed::Bool
    frames::Vector{Tuple{UInt8,UInt8,Int,Int}}
    inflater::Ptr{Cvoid}
    reader::Task
    H2Conn(sock) = new(sock, ReentrantLock(), Threads.Condition(), Dict{Int,Any}(), 1, Dict{Int,Int}(), false, 65535,
                       nothing, false, Tuple{UInt8,UInt8,Int,Int}[], C_NULL)
end

mutable struct H2Stream <: IO
    conn::H2Conn
    id::Int
    inbuf::Base.BufferStream
    status::Int
    headers::Dict{String,String}
    got_head::Bool
    window::Int
    rst::Union{Nothing,Int}
    remote_end::Bool
    local_end::Bool
    hold::Bool
    held::Int
    received::Int
end

struct Nv
    name::Ptr{UInt8}
    value::Ptr{UInt8}
    namelen::Csize_t
    valuelen::Csize_t
    flags::UInt8
end

function inflate(c::H2Conn, block::Vector{UInt8})
    out = Pair{String,String}[]
    if c.inflater == C_NULL
        p = Ref{Ptr{Cvoid}}(C_NULL)
        ccall((:nghttp2_hd_inflate_new, LIB), Cint, (Ptr{Ptr{Cvoid}},), p)
        c.inflater = p[]
    end
    off = 0
    nv, flags = Ref(Nv(C_NULL, C_NULL, 0, 0, 0)), Ref{Cint}(0)
    GC.@preserve block while true
        rv = ccall((:nghttp2_hd_inflate_hd2, LIB), Cssize_t, (Ptr{Cvoid}, Ptr{Nv}, Ptr{Cint}, Ptr{UInt8}, Csize_t, Cint),
                   c.inflater, nv, flags, pointer(block) + off, length(block) - off, 1)
        rv < 0 && error("HPACK: nghttp2 error $rv")
        off += rv
        if flags[] & 0x02 != 0
            push!(out, unsafe_string(nv[].name, nv[].namelen) => unsafe_string(nv[].value, nv[].valuelen))
        end
        if flags[] & 0x01 != 0
            ccall((:nghttp2_hd_inflate_end_headers, LIB), Cint, (Ptr{Cvoid},), c.inflater)
            break
        end
        off >= length(block) && flags[] & 0x02 == 0 && break
    end
    out
end

send_raw(c::H2Conn, bytes) = lock(c.wlock) do
    try
        write(c.sock, bytes)
        true
    catch
        false
    end
end

function end_all!(c::H2Conn)
    lock(c.cond) do
        c.closed = true
        for s in values(c.streams)
            s.remote_end || (s.rst === nothing && (s.rst = -1))
            close(s.inbuf)
        end
        notify(c.cond)
    end
end

function read_loop(c::H2Conn)
    pending = UInt8[]
    pending_sid, pending_flags = 0, 0x00
    try
        while true
            hd = read(c.sock, 9)
            length(hd) == 9 || break
            n = (Int(hd[1]) << 16) | (Int(hd[2]) << 8) | hd[3]
            t, flags = hd[4], hd[5]
            sid = Int(get32(hd, 6) & 0x7fffffff)
            payload = n == 0 ? UInt8[] : read(c.sock, n)
            length(payload) == n || break
            lock(c.cond) do
                push!(c.frames, (t, flags, sid, n))
            end
            if t == SETTINGS
                flags & 0x1 != 0 && continue
                lock(c.cond) do
                    for i in 1:6:n
                        id, v = (Int(payload[i]) << 8) | payload[i+1], Int(get32(payload, i + 2))
                        if id == 4
                            delta = v - get(c.settings, 4, 65535)
                            for s in values(c.streams)
                                s.window += delta
                            end
                        end
                        c.settings[id] = v
                    end
                    c.got_settings = true
                    notify(c.cond)
                end
                send_raw(c, frame(SETTINGS, 0x1, 0))
            elseif t == PING
                flags & 0x1 == 0 && send_raw(c, frame(PING, 0x1, 0, payload))
            elseif t == WINDOW
                lock(c.cond) do
                    inc = Int(get32(payload, 1) & 0x7fffffff)
                    sid == 0 ? (c.window += inc) : haskey(c.streams, sid) && (c.streams[sid].window += inc)
                    notify(c.cond)
                end
            elseif t == GOAWAY
                lock(c.cond) do
                    c.goaway = (last = Int(get32(payload, 1) & 0x7fffffff), code = Int(get32(payload, 5)))
                    notify(c.cond)
                end
            elseif t == HEADERS || t == CONT
                t == HEADERS && (pending = UInt8[]; pending_sid = sid; pending_flags = flags)
                append!(pending, payload)
                if flags & 0x4 != 0
                    fields = inflate(c, pending)
                    lock(c.cond) do
                        s = get(c.streams, pending_sid, nothing)
                        if s !== nothing
                            for (k, v) in fields
                                k == ":status" ? (s.status = parse(Int, v)) : (s.headers[k] = v)
                            end
                            s.status >= 200 && (s.got_head = true)
                            if pending_flags & 0x1 != 0
                                s.remote_end = true
                                close(s.inbuf)
                            end
                        end
                        notify(c.cond)
                    end
                end
            elseif t == DATA
                s = lock(() -> get(c.streams, sid, nothing), c.cond)
                n > 0 && send_raw(c, frame(WINDOW, 0, 0, u32(n)))
                s === nothing && continue
                s.received += n
                n > 0 && write(s.inbuf, payload)
                credit = lock(c.cond) do
                    s.hold ? (s.held += n; 0) : n
                end
                credit > 0 && flags & 0x1 == 0 && send_raw(c, frame(WINDOW, 0, sid, u32(credit)))
                if flags & 0x1 != 0
                    lock(c.cond) do
                        s.remote_end = true
                        notify(c.cond)
                    end
                    close(s.inbuf)
                end
            elseif t == RST
                lock(c.cond) do
                    s = get(c.streams, sid, nothing)
                    if s !== nothing
                        s.rst = Int(get32(payload, 1))
                        close(s.inbuf)
                    end
                    notify(c.cond)
                end
            end
        end
    catch
    finally
        end_all!(c)
    end
end

"Opens a connection and waits for the server's SETTINGS. `settings` are (id, value) pairs to send."
function h2_connect(port; settings = Pair{Int,Int}[], host = "127.0.0.1")
    c = H2Conn(connect(host, port))
    payload = reduce(vcat, [vcat(UInt8[(k >> 8) & 0xff, k & 0xff], u32(v)) for (k, v) in settings]; init = UInt8[])
    write(c.sock, PREFACE, frame(SETTINGS, 0, 0, payload))
    c.reader = Threads.@spawn read_loop(c)
    wait_for(c, () -> c.got_settings || c.closed; timeout = 10)
    c
end

function wait_for(c::H2Conn, f; timeout = 10)
    deadline = time() + timeout
    lock(c.cond) do
        while !f()
            left = deadline - time()
            left <= 0 && return false
            t = Timer(_ -> lock(() -> notify(c.cond), c.cond), left)
            wait(c.cond)
            close(t)
        end
        true
    end
end

Base.close(c::H2Conn) = close(c.sock)
Base.isopen(c::H2Conn) = !c.closed

"Starts a request: `fields` are the header fields in order, pseudo-headers first."
function h2_request(c::H2Conn, fields; end_stream = false, window = nothing)
    lock(c.cond) do
        id = c.next_id
        c.next_id += 2
        s = H2Stream(c, id, Base.BufferStream(), 0, Dict{String,String}(), false, get(c.settings, 4, 65535), nothing,
                     false, end_stream, false, 0, 0)
        c.streams[id] = s
        block = reduce(vcat, [lit(k, v) for (k, v) in fields])
        # a stream opened on a connection that has ended is over at once, so no read waits on it
        if c.closed || !send_raw(c, frame(HEADERS, end_stream ? 0x5 : 0x4, id, block))
            s.rst = -1
            close(s.inbuf)
        end
        s
    end
end

"An extended CONNECT for a WebSocket on `path`; waits for the response head."
function ws_connect(c::H2Conn, path = "/ws"; protocol = "websocket", version = "13", extensions = nothing,
                    subprotocol = nothing, origin = nothing, method = "CONNECT", extra = Pair{String,String}[], timeout = 10)
    fields = Pair{String,String}[":method" => method, ":scheme" => "http", ":path" => path, ":authority" => "127.0.0.1"]
    protocol === nothing || insert!(fields, 2, ":protocol" => protocol)
    version === nothing || push!(fields, "sec-websocket-version" => version)
    extensions === nothing || push!(fields, "sec-websocket-extensions" => extensions)
    subprotocol === nothing || push!(fields, "sec-websocket-protocol" => subprotocol)
    origin === nothing || push!(fields, "origin" => origin)
    append!(fields, extra)
    s = h2_request(c, fields)
    wait_head(s; timeout)
    s
end

wait_head(s::H2Stream; timeout = 10) = wait_for(s.conn, () -> s.got_head || s.rst !== nothing || s.conn.closed; timeout)
"Waits until the server ended or reset the stream, or the connection closed."
wait_closed(s::H2Stream; timeout = 10) = wait_for(s.conn, () -> s.remote_end || s.rst !== nothing || s.conn.closed; timeout)

"""
Waits as `wait_closed` does, then tells what ended the stream: END_STREAM, the
reset code, the end of the connection, the seconds waited and the frames the
stream received as (type, flags, length).
"""
function close_state(s::H2Stream; timeout = 10)
    t0 = time()
    ended = wait_closed(s; timeout)
    # Under the lock: the reset code is stored right behind END_STREAM, and an
    # unlocked read of a Union field can see the new type with the old bits.
    lock(s.conn.cond) do
        (; ended, seconds = round(time() - t0; digits = 3), end_stream = s.remote_end, reset = s.rst,
           conn_closed = s.conn.closed, frames = [(t, f, n) for (t, f, sid, n) in s.conn.frames if sid == s.id])
    end
end

"""
True when the server ended the stream with END_STREAM and reset it with
NO_ERROR at most; otherwise prints `close_state` for the failed test.
"""
function ended_cleanly(s::H2Stream; timeout = 10)
    st = close_state(s; timeout)
    ok = st.ended && st.end_stream && something(st.reset, 0) == 0
    ok || println(stderr, "stream $(s.id) did not end cleanly: ", st)
    ok
end

# Sends DATA within both windows and the server's frame size.
function Base.unsafe_write(s::H2Stream, p::Ptr{UInt8}, n::UInt)
    c = s.conn
    data = unsafe_wrap(Vector{UInt8}, p, n)
    off = 0
    while off < n
        k = lock(c.cond) do
            while true
                (c.closed || s.rst !== nothing) && return -1
                room = min(c.window, s.window, get(c.settings, 5, 16384), Int(n) - off)
                if room > 0
                    c.window -= room
                    s.window -= room
                    return room
                end
                wait(c.cond)
            end
        end
        k < 0 && throw(Base.IOError("stream closed", 0))
        send_raw(c, frame(DATA, 0, s.id, data[off+1:off+k])) || throw(Base.IOError("connection closed", 0))
        off += k
    end
    Int(n)
end
Base.write(s::H2Stream, b::UInt8) = write(s, UInt8[b])
# Every read goes through BufferStream's `unsafe_read`, which holds its lock. Its
# single-byte `read`, and the generic `read(io, n)` built on that, do not, and
# lose bytes while the reader task is writing.
Base.unsafe_read(s::H2Stream, p::Ptr{UInt8}, n::UInt) = unsafe_read(s.inbuf, p, n)
function Base.read(s::H2Stream, n::Integer)
    b = Vector{UInt8}(undef, n)
    n > 0 && GC.@preserve b unsafe_read(s.inbuf, pointer(b), UInt(n))
    b
end
Base.read(s::H2Stream, ::Type{UInt8}) = read(s, 1)[1]
Base.readavailable(s::H2Stream) = readavailable(s.inbuf)
Base.bytesavailable(s::H2Stream) = bytesavailable(s.inbuf)
Base.eof(s::H2Stream) = eof(s.inbuf)
Base.isopen(s::H2Stream) = isopen(s.inbuf)
"Closing a stream stands for closing the socket of an HTTP/1.1 WebSocket: the connection goes."
Base.close(s::H2Stream) = close(s.conn)

"Ends the client's side of the stream (END_STREAM), as a TCP half-close would."
function end_stream!(s::H2Stream)
    s.local_end = true
    send_raw(s.conn, frame(DATA, 0x1, s.id))
end
reset!(s::H2Stream, code = 8) = send_raw(s.conn, frame(RST, 0, s.id, u32(code)))

"Stops giving the stream's window back, as a client that does not read."
hold_window!(s::H2Stream) = lock(() -> (s.hold = true), s.conn.cond)
function release_window!(s::H2Stream)
    n = lock(s.conn.cond) do
        s.hold = false
        k = s.held
        s.held = 0
        k
    end
    n > 0 && send_raw(s.conn, frame(WINDOW, 0, s.id, u32(n)))
end

end
