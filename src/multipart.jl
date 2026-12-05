# multipart/form-data bodies (RFC 7578), buffered and streamed. Pure Julia.

"""
    MultipartError <: Exception

What [`multipart`](@ref) and [`multipart_parts`](@ref) throw for a body they
refuse. `status` is the answer the client should get and `message` says why:

| `status` | When |
|:--|:--|
| `415 Unsupported Media Type` | the `content-type` is not `multipart/form-data` |
| `400 Bad Request` | no or an invalid `boundary`, malformed part headers, a part without a `content-disposition: form-data` name, a body that ends before its closing boundary |
| `413 Payload Too Large` | one of the limits (`max_parts`, `max_files`, `max_field_size`, `max_file_size`, `max_header_size`) was passed |

A `MultipartError` that leaves a handler is answered with its `status`
instead of a `500`, and is not logged as an error. Catch it to send a body
of your own.

# Examples
```jldoctest
julia> req = Facil.test_request("POST", "/upload", "a=1"; headers = ["content-type" => "application/x-www-form-urlencoded"]);

julia> try
           multipart(req)
       catch e
           e isa MultipartError ? (e.status, e.message) : rethrow()
       end
(StatusCodes.UNSUPPORTED_MEDIA_TYPE, "the content-type is not multipart/form-data")
```
"""
struct MultipartError <: Exception
    status::StatusCode
    message::String
end

Base.showerror(io::IO, e::MultipartError) =
    print(io, "MultipartError (", Int(e.status.code), "): ", e.message)

@noinline _mp_bad(msg) = throw(MultipartError(StatusCodes.BAD_REQUEST, msg))
@noinline _mp_big(msg) = throw(MultipartError(StatusCodes.PAYLOAD_TOO_LARGE, msg))

# The status a handler's exception is answered with.
error_status(@nospecialize(e)) = e isa MultipartError ? Int(e.status.code) : 500

struct MultipartLimits
    max_parts::Int
    max_files::Int
    max_field_size::Int
    max_file_size::Int
    max_header_size::Int
end

function MultipartLimits(; max_parts::Integer = 1000, max_files::Integer = max_parts,
                         max_field_size::Integer = 1024 * 1024, max_file_size::Integer = typemax(Int),
                         max_header_size::Integer = 8 * 1024)
    for (k, v) in ((:max_parts, max_parts), (:max_files, max_files), (:max_field_size, max_field_size),
                   (:max_file_size, max_file_size), (:max_header_size, max_header_size))
        v >= 0 || throw(ArgumentError("$k must not be negative, got $v"))
    end
    MultipartLimits(max_parts, max_files, max_field_size, max_file_size, max_header_size)
end

# ---- header parameters

_bchar(b::UInt8) = (UInt8('a') <= b <= UInt8('z')) | (UInt8('A') <= b <= UInt8('Z')) |
    (UInt8('0') <= b <= UInt8('9')) | (b in codeunits("'()+_,-./:=? "))

# The `; name=value` parameters of a header value from byte `i` on, names
# lower-cased; `nothing` when they are malformed. In a quoted value `\"` and
# `\\` are unescaped and any other backslash is kept.
function _header_params(s::String, i::Int)
    out = Pair{String,String}[]
    cu = codeunits(s)
    n = length(cu)
    @inbounds while true
        while i <= n && _ows(cu[i])
            i += 1
        end
        i > n && return out
        cu[i] == UInt8(';') || return nothing
        i += 1
        while i <= n && _ows(cu[i])
            i += 1
        end
        i > n && return out
        a = i
        while i <= n && _tchar(cu[i])
            i += 1
        end
        (i > a && i <= n && cu[i] == UInt8('=')) || return nothing
        name = _lower(view(cu, a:i-1))
        i += 1
        if i <= n && cu[i] == UInt8('"')
            i += 1
            v = UInt8[]
            closed = false
            while i <= n
                b = cu[i]
                if b == UInt8('\\') && i < n && (cu[i+1] == UInt8('"') || cu[i+1] == UInt8('\\'))
                    push!(v, cu[i+1])
                    i += 2
                elseif b == UInt8('"')
                    closed = true
                    i += 1
                    break
                else
                    push!(v, b)
                    i += 1
                end
            end
            closed || return nothing
            push!(out, name => String(v))
        else
            a = i
            while i <= n && cu[i] != UInt8(';') && !_ows(cu[i])
                i += 1
            end
            push!(out, name => String(cu[a:i-1]))
        end
    end
end

# ASCII letters lower-cased; other bytes, valid UTF-8 or not, are kept.
_lower(s::AbstractString) = _lower(codeunits(s))
_lower(b::AbstractVector{UInt8}) = String(UInt8[UInt8('A') <= c <= UInt8('Z') ? c + 0x20 : c for c in b])

# The media type of a header value, lower-cased, and the index after it.
function _media_type(s::String)
    cu = codeunits(s)
    stop = something(findfirst(==(UInt8(';')), cu), length(cu) + 1)
    a, b = _trim(cu, 1, stop - 1)
    _lower(view(cu, a:b)), stop
end

function _multipart_boundary(ct::Union{Nothing,AbstractString})
    unsupported() = throw(MultipartError(StatusCodes.UNSUPPORTED_MEDIA_TYPE, "the content-type is not multipart/form-data"))
    ct === nothing && unsupported()
    s = String(ct)
    mt, i = _media_type(s)
    mt == "multipart/form-data" || unsupported()
    params = _header_params(s, i)
    params === nothing && _mp_bad("malformed content-type parameters")
    k = findfirst(p -> p.first == "boundary", params)
    k === nothing && _mp_bad("the content-type has no boundary")
    b = params[k].second
    (1 <= ncodeunits(b) <= 70 && all(_bchar, codeunits(b)) && !endswith(b, ' ')) ||
        _mp_bad("invalid multipart boundary")
    b
end

_latin1(bytes) = String(Char.(bytes))

# Text as UTF-8: bytes that are not valid UTF-8 are read as ISO-8859-1.
_utf8(s::String) = isvalid(s) ? s : _latin1(codeunits(s))

function _strip_path(s::String)
    k = findlast(c -> c == '/' || c == '\\', s)
    k === nothing ? s : String(SubString(s, nextind(s, k)))
end

# `s` with its `%XX` escapes decoded, as bytes; `nothing` for a bad escape.
function _percent_bytes(s::AbstractString)
    cu = codeunits(s)
    n = length(cu)
    out = UInt8[]
    i = 1
    while i <= n
        c = cu[i]
        if c == UInt8('%')
            i + 2 <= n || return nothing
            hi, lo = _hexval(cu[i+1]), _hexval(cu[i+2])
            (hi | lo) == 0xff && return nothing
            push!(out, (hi << 4) | lo)
            i += 3
        else
            push!(out, c)
            i += 1
        end
    end
    out
end

# The value of an RFC 5987 `filename*` parameter (charset'language'escaped),
# or `nothing` when it is malformed or in another charset than UTF-8 or
# ISO-8859-1.
function _ext_value(v::String)
    a = findfirst('\'', v)
    a === nothing && return nothing
    b = findnext('\'', v, a + 1)
    b === nothing && return nothing
    charset = _lower(SubString(v, 1, a - 1))
    out = _percent_bytes(SubString(v, b + 1))
    out === nothing && return nothing
    if charset == "utf-8"
        s = String(out)
        return isvalid(s) ? s : nothing
    end
    charset == "iso-8859-1" ? _latin1(out) : nothing
end

_has_ctl(s::String) = any(b -> b < 0x20 || b == 0x7f, codeunits(s))

# ---- the reader

const MP_START, MP_PART, MP_DONE, MP_FAILED = 0, 1, 2, 3

mutable struct MultipartReader
    const src::Union{Nothing,IO}
    const keep::Any
    buf::Vector{UInt8}
    pos::Int
    scanned::Int
    data_end::Int
    at_delim::Bool
    const delim::Vector{UInt8}
    const shift::Vector{Int}
    const limits::MultipartLimits
    const tmp::Vector{UInt8}
    state::Int
    nparts::Int
    nfiles::Int
    part_read::Int
    part_max::Int
    part_file::Bool
end

function MultipartReader(src, keep, buf::Vector{UInt8}, boundary::String, limits::MultipartLimits)
    delim = Vector{UInt8}(codeunits("\r\n--" * boundary))
    m = length(delim)
    shift = fill(m, 256)
    for k in 1:m-1
        shift[delim[k]+1] = m - k
    end
    MultipartReader(src, keep, buf, 1, 0, 0, false, delim, shift, limits,
                    src === nothing || src isa BodyStream ? UInt8[] : Vector{UInt8}(undef, 64 * 1024),
                    MP_START, 0, 0, 0, 0, false)
end

Base.IteratorSize(::Type{MultipartReader}) = Base.SizeUnknown()
Base.eltype(::Type{MultipartReader}) = FormPart
Base.show(io::IO, r::MultipartReader) =
    print(io, "multipart_parts(…) at part ", r.nparts, r.state == MP_DONE ? ", done" : "")

# Drops what was consumed and appends the next piece of the body. False at
# the end of the body.
function _mp_fill!(r::MultipartReader)
    src = r.src
    src === nothing && return false
    buf = r.buf
    if r.pos > 1
        k = r.pos - 1
        n = length(buf) - k
        n > 0 && copyto!(buf, 1, buf, r.pos, n)
        resize!(buf, n)
        r.pos = 1
        r.scanned -= k
        r.data_end -= k
    end
    if src isa BodyStream
        c = readavailable(src)
        isempty(c) && return false
        append!(buf, c)
    else
        eof(src) && return false
        n = readbytes!(src, r.tmp, length(r.tmp))
        n == 0 && return false
        append!(buf, view(r.tmp, 1:n))
    end
    true
end

@noinline _mp_truncated() = _mp_bad("the body ended before the closing boundary")

# True once `n` unread bytes are buffered; false when the body ends first.
function _mp_need!(r::MultipartReader, n::Int)
    while length(r.buf) - r.pos + 1 < n
        _mp_fill!(r) || return false
    end
    true
end

# The index at or after `from` where the delimiter starts, or 0. The last
# byte of each window picks the skip; a window is then compared from its
# first byte, which keeps the scan linear whatever the data and boundary.
function _mp_find(r::MultipartReader, from::Int)
    hay, pat, shift = r.buf, r.delim, r.shift
    m, n = length(pat), length(hay)
    last = @inbounds pat[m]
    i = from + m - 1
    @inbounds while i <= n
        b = hay[i]
        if b == last
            s = i - m
            j = 1
            while j < m && hay[s+j] == pat[j]
                j += 1
            end
            j == m && return s + 1
        end
        i += shift[b+1]
    end
    0
end

# True when part data is ready at `pos:data_end`; false at the end of the
# part, with `pos` on its closing delimiter.
function _mp_data!(r::MultipartReader)
    m = length(r.delim)
    while true
        r.pos <= r.data_end && return true
        r.at_delim && return false
        k = _mp_find(r, max(r.pos, r.scanned + 1))
        if k > 0
            r.data_end = k - 1
            r.at_delim = true
        else
            r.scanned = max(r.scanned, length(r.buf) - m + 1)
            r.data_end = max(r.data_end, r.scanned)
            r.data_end >= r.pos || _mp_fill!(r) || _mp_truncated()
        end
        if r.part_read + (r.data_end - r.pos + 1) > r.part_max
            r.part_file ? _mp_big("a file is larger than max_file_size") :
                          _mp_big("a field is larger than max_field_size")
        end
    end
end

function _mp_skip_part!(r::MultipartReader)
    r.part_max = typemax(Int)
    while _mp_data!(r)
        r.part_read += r.data_end - r.pos + 1
        r.pos = r.data_end + 1
    end
    r.pos += length(r.delim)
    nothing
end

# Moves past the first delimiter, which needs no line break before it when
# the body starts with it.
function _mp_first!(r::MultipartReader)
    m = length(r.delim)
    _mp_need!(r, m - 2)
    buf = r.buf
    if length(buf) - r.pos + 1 >= m - 2 && all(j -> @inbounds(buf[r.pos+j-1] == r.delim[j+2]), 1:m-2)
        r.pos += m - 2
        return nothing
    end
    while true
        k = _mp_find(r, r.pos)
        if k > 0
            r.pos = k + m
            return nothing
        end
        r.pos = max(r.pos, length(r.buf) - m + 2)
        _mp_fill!(r) || _mp_bad("the body has no multipart boundary")
    end
end

function _mp_crlfcrlf(buf::Vector{UInt8}, from::Int)
    n = length(buf)
    i = from
    while true
        k = findnext(==(0x0d), buf, i)
        (k === nothing || k + 3 > n) && return 0
        @inbounds buf[k+1] == 0x0a && buf[k+2] == 0x0d && buf[k+3] == 0x0a && return k
        i = k + 1
    end
end

# After a delimiter: false at the closing one, else the next part's headers
# are read and `pos` is left on the first byte of its data.
function _mp_head!(r::MultipartReader)
    _mp_need!(r, 2) || _mp_truncated()
    if r.buf[r.pos] == UInt8('-') && r.buf[r.pos+1] == UInt8('-')
        r.state = MP_DONE
        return nothing
    end
    pad = 0
    while true
        _mp_need!(r, pad + 1) || _mp_truncated()
        _ows(r.buf[r.pos+pad]) || break
        pad += 1
        pad > r.limits.max_header_size && _mp_big("part headers are larger than max_header_size")
    end
    r.pos += pad
    _mp_need!(r, 2) || _mp_truncated()
    (r.buf[r.pos] == 0x0d && r.buf[r.pos+1] == 0x0a) || _mp_bad("malformed multipart boundary line")
    off = 0
    k = 0
    while true
        k = _mp_crlfcrlf(r.buf, r.pos + off)
        k > 0 && break
        length(r.buf) - r.pos - 1 > r.limits.max_header_size &&
            _mp_big("part headers are larger than max_header_size")
        off = max(0, length(r.buf) - r.pos - 2)
        _mp_fill!(r) || _mp_truncated()
    end
    k - r.pos - 2 > r.limits.max_header_size && _mp_big("part headers are larger than max_header_size")
    a, b = r.pos + 2, k - 1
    r.pos = k + 4
    _mp_headers(r.buf, a, b)
end

function _mp_headers(buf::Vector{UInt8}, a::Int, b::Int)
    out = Pair{String,String}[]
    i = a
    while i <= b
        e = i
        while e <= b && !(buf[e] == 0x0d && e < b && buf[e+1] == 0x0a)
            c = buf[e]
            ((c < 0x20 && c != 0x09) || c == 0x7f) && _mp_bad("control character in a part header")
            e += 1
        end
        colon = findnext(==(UInt8(':')), buf, i)
        (colon === nothing || colon >= e || colon == i) && _mp_bad("malformed part header")
        all(_tchar, view(buf, i:colon-1)) || _mp_bad("malformed part header name")
        va, vb = _trim(buf, colon + 1, e - 1)
        push!(out, _lower(view(buf, i:colon-1)) => String(buf[va:vb]))
        i = e + 2
    end
    out
end

function _mp_only(headers::Vector{Pair{String,String}}, name::String)
    found = nothing
    for (k, v) in headers
        k == name || continue
        found === nothing || _mp_bad("a part has more than one $name header")
        found = v
    end
    found
end

function _mp_param(params::Vector{Pair{String,String}}, name::String)
    found = nothing
    for (k, v) in params
        k == name || continue
        found === nothing || _mp_bad("a part's content-disposition repeats $name")
        found = v
    end
    found
end

function Base.iterate(r::MultipartReader, _ = nothing)
    r.state == MP_DONE && return nothing
    r.state == MP_FAILED && _mp_bad("the multipart body could not be parsed")
    try
        return _mp_next!(r)
    catch
        r.state = MP_FAILED
        rethrow()
    end
end

function _mp_next!(r::MultipartReader)
    r.state == MP_START ? _mp_first!(r) : _mp_skip_part!(r)
    r.state = MP_PART
    headers = _mp_head!(r)
    headers === nothing && return nothing
    cd = _mp_only(headers, "content-disposition")
    cd === nothing && _mp_bad("a part has no content-disposition header")
    kind, i = _media_type(cd)
    kind == "form-data" || _mp_bad("a part's content-disposition is not form-data")
    params = _header_params(cd, i)
    params === nothing && _mp_bad("malformed content-disposition parameters")
    name = _mp_param(params, "name")
    name === nothing && _mp_bad("a part has no name")
    filename = _mp_param(params, "filename")
    ext = _mp_param(params, "filename*")
    if ext !== nothing
        decoded = _ext_value(ext)
        decoded === nothing || (filename = decoded)
    end
    if filename !== nothing
        filename = _strip_path(_utf8(filename))
        _has_ctl(filename) && _mp_bad("control character in a file name")
    end
    lim = r.limits
    r.nparts += 1
    r.nparts > lim.max_parts && _mp_big("more than max_parts parts")
    if filename !== nothing
        r.nfiles += 1
        r.nfiles > lim.max_files && _mp_big("more than max_files files")
    end
    r.part_file = filename !== nothing
    r.part_max = r.part_file ? lim.max_file_size : lim.max_field_size
    r.part_read = 0
    r.scanned = r.pos - 1
    r.data_end = r.pos - 1
    r.at_delim = false
    FormPart(_utf8(name), filename, _mp_only(headers, "content-type"), headers, r, r.nparts), nothing
end

"""
    FormPart <: IO

One part of a `multipart/form-data` body, as [`multipart_parts`](@ref) yields
it: its headers are parsed, its data is read from the request as you ask for
it.

| Property | |
|:--|:--|
| `name` | the form field's name |
| `filename` | the client's file name without any directory, or `nothing` for a part that is not a file |
| `content_type` | the part's `content-type` as sent, or `nothing` |
| `headers` | every header of the part, as `name => value` pairs with lower-case names |

It is a read-only `IO`: `read(part)`, `read(part, String)`, `readavailable`,
`readbytes!`, `eof` and `write(io, part)` work as on any stream, and a read
waits for the upload when the request body is streamed. A part can be read
until the iteration moves on; what was not read is skipped, and after that
the part is at its end.

# Throws
Reads throw [`MultipartError`](@ref) when the part passes `max_field_size` or
`max_file_size`, or when the body ends inside it, and
[`Facil.BodyAborted`](@ref) when the client of a streamed body disconnects.

`filename` is what the client chose to send: do not use it as a path (see
[`Facil.safe_filename`](@ref)).

# Examples
```jldoctest
julia> form = Facil.multipart_body(["cv" => FormFile("cv.txt", "text/plain", "first line\\nsecond line\\n")]);

julia> part = first(multipart_parts(form.body, form.content_type))
FormPart("cv", filename = "cv.txt", content_type = "text/plain")

julia> readline(part), eof(part)
("first line", false)

julia> read(part, String), eof(part)
("second line\\n", true)
```
"""
struct FormPart <: IO
    name::String
    filename::Union{Nothing,String}
    content_type::Union{Nothing,String}
    headers::Vector{Pair{String,String}}
    reader::MultipartReader
    seq::Int
end

function Base.show(io::IO, p::FormPart)
    print(io, "FormPart(", repr(p.name))
    p.filename === nothing || print(io, ", filename = ", repr(p.filename))
    p.content_type === nothing || print(io, ", content_type = ", repr(p.content_type))
    print(io, ")")
end

@inline _mp_live(p::FormPart) = (r = p.reader; r.nparts == p.seq && r.state == MP_PART)

Base.eof(p::FormPart) = !(_mp_live(p) && _mp_data!(p.reader))
Base.isopen(p::FormPart) = _mp_live(p)
Base.isreadable(p::FormPart) = _mp_live(p)
Base.iswritable(::FormPart) = false
Base.bytesavailable(p::FormPart) = _mp_live(p) ? max(0, p.reader.data_end - p.reader.pos + 1) : 0

function Base.close(p::FormPart)
    r = p.reader
    if _mp_live(p)
        r.part_max = typemax(Int)
        while _mp_data!(r)
            r.pos = r.data_end + 1
        end
    end
    nothing
end

function Base.read(p::FormPart, ::Type{UInt8})
    eof(p) && throw(EOFError())
    r = p.reader
    b = @inbounds r.buf[r.pos]
    r.pos += 1
    r.part_read += 1
    b
end

function Base.unsafe_read(p::FormPart, dst::Ptr{UInt8}, n::UInt)
    r = p.reader
    while n > 0
        eof(p) && throw(EOFError())
        k = min(Int(n), r.data_end - r.pos + 1)
        GC.@preserve r unsafe_copyto!(dst, pointer(r.buf, r.pos), k)
        r.pos += k
        r.part_read += k
        dst += k
        n -= k
    end
    nothing
end

function Base.readbytes!(p::FormPart, b::AbstractVector{UInt8}, nb = length(b))
    r = p.reader
    n = 0
    while n < nb && !eof(p)
        k = min(nb - n, r.data_end - r.pos + 1)
        n + k > length(b) && resize!(b, n + k)
        copyto!(b, n + 1, r.buf, r.pos, k)
        r.pos += k
        r.part_read += k
        n += k
    end
    n
end

function Base.readavailable(p::FormPart)
    eof(p) && return UInt8[]
    r = p.reader
    out = r.buf[r.pos:r.data_end]
    r.part_read += length(out)
    r.pos = r.data_end + 1
    out
end

function Base.read(p::FormPart)
    out = UInt8[]
    r = p.reader
    while !eof(p)
        append!(out, view(r.buf, r.pos:r.data_end))
        r.part_read += r.data_end - r.pos + 1
        r.pos = r.data_end + 1
    end
    out
end

function Base.write(to::IO, p::FormPart)
    r = p.reader
    n = 0
    while !eof(p)
        n += write(to, view(r.buf, r.pos:r.data_end))
        r.part_read += r.data_end - r.pos + 1
        r.pos = r.data_end + 1
    end
    n
end

# ---- sources

_mp_reader(body::String, boundary::String, limits::MultipartLimits) =
    MultipartReader(nothing, body, unsafe_wrap(Vector{UInt8}, body), boundary, limits)
_mp_reader(body::AbstractString, boundary::String, limits::MultipartLimits) = _mp_reader(String(body), boundary, limits)
_mp_reader(body::AbstractVector{UInt8}, boundary::String, limits::MultipartLimits) =
    MultipartReader(nothing, nothing, Vector{UInt8}(body), boundary, limits)
_mp_reader(::Nothing, boundary::String, limits::MultipartLimits) = _mp_reader("", boundary, limits)
_mp_reader(io::IO, boundary::String, limits::MultipartLimits) =
    MultipartReader(io, nothing, UInt8[], boundary, limits)

function _mp_reader(req::Request, limits::MultipartLimits)
    ct = get(headers(req), header.CONTENT_TYPE, nothing)
    boundary = _multipart_boundary(ct === nothing ? nothing : as_str(ct))
    b = get(extensions(req), BodyIO, nothing)
    _mp_reader(b === nothing ? body(req) : b.io, boundary, limits)
end

"""
    multipart_parts(req::Request; limits...)
    multipart_parts(body, content_type; limits...)

An iterator over the parts of a `multipart/form-data` body, each a
[`FormPart`](@ref) to read from. Nothing is collected: with a streamed
request body (`before_body = head -> Stream()`) a part's data is read from
the connection while the client still sends it, so an upload of any size
passes through in pieces.

```julia
for part in multipart_parts(req)
    if part.filename === nothing
        fields[part.name] = read(part, String)
    else
        open(io -> write(io, part), joinpath(dir, Facil.safe_filename(part.filename)), "w")
    end
end
```

Parts come in the order of the body. A part's data must be read before the
loop moves on; what is left unread is skipped. Leaving the loop early leaves
the rest of the body unread, which the server then discards.

The second form parses `body` (a `String`, bytes or any readable `IO`) under
the `content-type` header value `content_type`.

# Keywords
- `max_parts = 1000`: parts in the body.
- `max_files = max_parts`: parts with a file name.
- `max_field_size = 1 MiB`: bytes of data in a part without a file name.
- `max_file_size = typemax(Int)`: bytes of data in a part with a file name.
- `max_header_size = 8 KiB`: bytes of headers of one part.

The body as a whole is limited by the server (`max_body_size`).

# Throws
[`MultipartError`](@ref), from this call when the `content-type` is not
`multipart/form-data` with a valid boundary, and from the iteration or a read
when the body is malformed, ends early or passes a limit.
[`Facil.BodyAborted`](@ref) when the client of a streamed body disconnects.
`ArgumentError` for a negative limit.

# Examples
```jldoctest
julia> form = Facil.multipart_body(["title" => "report", "doc" => FormFile("q3.txt", "text/plain", "numbers")]);

julia> req = Facil.test_request("POST", "/upload", form.body; headers = ["content-type" => form.content_type]);

julia> for part in multipart_parts(req)
           println(part.name, " ", part.filename, " ", read(part, String))
       end
title nothing report
doc q3.txt numbers
```

See also [`multipart`](@ref), which collects the parts, and the
[uploads guide](@ref uploads-guide).
"""
multipart_parts(req::Request; kw...) = _mp_reader(req, MultipartLimits(; kw...))
multipart_parts(body, content_type::AbstractString; kw...) =
    _mp_reader(body, _multipart_boundary(content_type), MultipartLimits(; kw...))

"""
    FormFile(filename, content_type, data)

An uploaded file of a [`MultipartForm`](@ref).

| Property | |
|:--|:--|
| `filename` | the client's file name, without any directory (`"C:\\docs\\a.txt"` and `"../a.txt"` are `"a.txt"`) |
| `content_type` | the part's `content-type` as the client declared it; `"text/plain"` when it sent none |
| `data` | the content, a `Vector{UInt8}` |

`sizeof(file)` is the number of bytes of `data`. Both `filename` and
`content_type` are the client's claims: do not use the name as a path (see
[`Facil.safe_filename`](@ref)) and do not trust the type.

Constructing one, with `data` as bytes or a string, is for
[`Facil.multipart_body`](@ref).

# Examples
```jldoctest
julia> f = FormFile("notes.txt", "text/plain", "hello")
FormFile("notes.txt", "text/plain", 5 bytes)

julia> String(copy(f.data)), sizeof(f)
("hello", 5)
```
"""
struct FormFile
    filename::String
    content_type::String
    data::Vector{UInt8}
end
FormFile(filename::AbstractString, content_type::AbstractString, data::AbstractString) =
    FormFile(String(filename), String(content_type), Vector{UInt8}(codeunits(String(data))))

Base.sizeof(f::FormFile) = length(f.data)
Base.:(==)(a::FormFile, b::FormFile) =
    a.filename == b.filename && a.content_type == b.content_type && a.data == b.data
Base.hash(f::FormFile, h::UInt) = hash(f.data, hash(f.content_type, hash(f.filename, hash(:FormFile, h))))
Base.show(io::IO, f::FormFile) =
    print(io, "FormFile(", repr(f.filename), ", ", repr(f.content_type), ", ", length(f.data), length(f.data) == 1 ? " byte)" : " bytes)")

"""
    MultipartForm

A parsed `multipart/form-data` body, as [`multipart`](@ref) returns it.

| Property | |
|:--|:--|
| `fields` | the parts without a file name, as `name => value` pairs in body order (the shape [`parse_form`](@ref) returns) |
| `files` | the parts with a file name, as `name => `[`FormFile`](@ref) pairs in body order |

`form[name]` is the value of the first field called `name`, or else the first
file called `name`; it throws a `KeyError` when there is neither.
`get(form, name, default)` and `haskey(form, name)` follow the same rule. A
name that repeats (several files in one input) has one pair per occurrence:
`[f for (k, f) in form.files if k == "photos"]`.

# Examples
```jldoctest
julia> sent = Facil.multipart_body(["tag" => "sea", "tag" => "sun", "photo" => FormFile("a.jpg", "image/jpeg", "...")]);

julia> form = multipart(sent.body, sent.content_type)
MultipartForm(2 fields, 1 file)

julia> form["tag"], [v for (k, v) in form.fields if k == "tag"], get(form, "caption", "none")
("sea", ["sea", "sun"], "none")

julia> form["photo"].filename, haskey(form, "photo"), haskey(form, "video")
("a.jpg", true, false)
```
"""
struct MultipartForm
    fields::Vector{Pair{String,String}}
    files::Vector{Pair{String,FormFile}}
end

function Base.get(f::MultipartForm, name::AbstractString, default)
    for (k, v) in f.fields
        k == name && return v
    end
    for (k, v) in f.files
        k == name && return v
    end
    default
end
Base.haskey(f::MultipartForm, name::AbstractString) =
    any(p -> p.first == name, f.fields) || any(p -> p.first == name, f.files)
function Base.getindex(f::MultipartForm, name::AbstractString)
    v = get(f, name, nothing)
    v === nothing ? throw(KeyError(name)) : v
end
Base.show(io::IO, f::MultipartForm) =
    print(io, "MultipartForm(", length(f.fields), length(f.fields) == 1 ? " field, " : " fields, ",
          length(f.files), length(f.files) == 1 ? " file)" : " files)")

function _mp_charset(ct::Union{Nothing,String})
    ct === nothing && return nothing
    params = _header_params(ct, _media_type(ct)[2])
    params === nothing && return nothing
    k = findfirst(p -> p.first == "charset", params)
    k === nothing ? nothing : _lower(params[k].second)
end

_mp_text(bytes::Vector{UInt8}, charset) =
    charset in ("iso-8859-1", "latin1", "us-ascii") ? _latin1(bytes) : String(bytes)

function _mp_collect(r::MultipartReader)
    raw = Tuple{String,Vector{UInt8},Union{Nothing,String}}[]
    files = Pair{String,FormFile}[]
    default = nothing
    for part in r
        if part.filename === nothing
            bytes = read(part)
            push!(raw, (part.name, bytes, _mp_charset(part.content_type)))
            part.name == "_charset_" && default === nothing && (default = _lower(view(bytes, range(_trim(bytes, 1, length(bytes))...))))
        else
            push!(files, part.name => FormFile(part.filename, something(part.content_type, "text/plain"), read(part)))
        end
    end
    fields = Pair{String,String}[name => _mp_text(bytes, something(cs, default, "utf-8")) for (name, bytes, cs) in raw]
    MultipartForm(fields, files)
end

"""
    multipart(req::Request; limits...) -> MultipartForm
    multipart(body, content_type; limits...) -> MultipartForm

Parse a `multipart/form-data` body, the format of an HTML form with
`enctype="multipart/form-data"` and of `curl -F`, into a
[`MultipartForm`](@ref): `form.fields` holds the text fields and `form.files`
the uploaded files.

Everything is held in memory, so this is for bodies of modest size. It works
whatever `before_body` chose; with the default [`Buffer`](@ref)`()` the body
is at most `body_in_memory` (16 MiB). For large uploads read the parts one by
one with [`multipart_parts`](@ref).

The second form parses `body` (a `String`, bytes or any readable `IO`) under
the `content-type` header value `content_type`.

# What is accepted
- The boundary comes from the `content-type` header: 1 to 70 characters of
  the set RFC 2046 allows.
- Lines end in CRLF. Text before the first boundary and after the closing
  one is ignored. A body without the closing boundary is refused.
- Every part needs `content-disposition: form-data` with a `name`. Other
  part headers are kept but not interpreted.
- A part with a `filename` (or `filename*`) parameter is a file, any other
  part a field.
- Names and file names are UTF-8, as browsers send them; bytes that are not
  valid UTF-8 are read as ISO-8859-1. `filename*=UTF-8''...` (RFC 5987) wins
  over `filename` when both are sent. In a quoted value `\\"` and `\\\\` are
  unescaped; percent escapes such as `%22` are kept as sent.
- A file name loses its directory: everything up to the last `/` or `\\`.
- A field's value is its bytes as a `String`. When the part, or a
  `_charset_` field, declares ISO-8859-1 the value is converted to UTF-8;
  other charsets are left as sent.

# Keywords
- `max_parts = 1000`: parts in the body.
- `max_files = max_parts`: parts with a file name.
- `max_field_size = 1 MiB`: bytes of one field's value.
- `max_file_size = typemax(Int)`: bytes of one file.
- `max_header_size = 8 KiB`: bytes of headers of one part.

# Throws
[`MultipartError`](@ref) for a body that is not `multipart/form-data`, is
malformed or passes a limit; a handler that lets it go answers the error's
status (`415`, `400` or `413`). `ArgumentError` for a negative limit.

# Examples
```jldoctest
julia> body = "--XY\\r\\ncontent-disposition: form-data; name=\\"title\\"\\r\\n\\r\\nholiday\\r\\n" *
              "--XY\\r\\ncontent-disposition: form-data; name=\\"photo\\"; filename=\\"sea.jpg\\"\\r\\n" *
              "content-type: image/jpeg\\r\\n\\r\\n<jpeg bytes>\\r\\n--XY--\\r\\n";

julia> form = multipart(body, "multipart/form-data; boundary=XY")
MultipartForm(1 field, 1 file)

julia> form.fields
1-element Vector{Pair{String, String}}:
 "title" => "holiday"

julia> form["photo"]
FormFile("sea.jpg", "image/jpeg", 12 bytes)
```

See also the [uploads guide](@ref uploads-guide).
"""
multipart(req::Request; kw...) = _mp_collect(multipart_parts(req; kw...))
multipart(body, content_type::AbstractString; kw...) = _mp_collect(multipart_parts(body, content_type; kw...))

const _RESERVED_FILENAMES = ("con", "prn", "aux", "nul", "com1", "com2", "com3", "com4", "com5", "com6", "com7",
                             "com8", "com9", "lpt1", "lpt2", "lpt3", "lpt4", "lpt5", "lpt6", "lpt7", "lpt8", "lpt9")

"""
    Facil.safe_filename(name; default = "upload", max_length = 100) -> String

A file name that is safe to create inside a directory of yours, made from a
name the client sent ([`FormPart`](@ref)`.filename`,
[`FormFile`](@ref)`.filename`).

The directory part is dropped, every character other than letters, digits,
`.`, `-` and `_` becomes `_`, leading dots and trailing dots are removed, and
the result is cut to `max_length` characters. A name that is empty after
that, or that Windows reserves (`con`, `nul`, `com1`, ...), gives `default`.

The result is never empty, never starts with a dot and has no separator, so
`joinpath(dir, Facil.safe_filename(name))` stays in `dir`. It does not make
names unique: two uploads called `a.txt` get the same name, so add an id of
your own, or store files under names you generate and keep the client's name
as data.

# Examples
```jldoctest
julia> Facil.safe_filename("../../etc/passwd"), Facil.safe_filename("my photo (1).JPG")
("passwd", "my_photo__1_.JPG")

julia> Facil.safe_filename(".htaccess"), Facil.safe_filename(".."), Facil.safe_filename("naïve.txt")
("htaccess", "upload", "naïve.txt")
```
"""
function safe_filename(name::AbstractString; default::AbstractString = "upload", max_length::Integer = 100)
    s = _strip_path(_utf8(String(name)))
    s = map(c -> (isletter(c) || isdigit(c) || c in ('.', '-', '_')) ? c : '_', s)
    s = String(strip(s, '.'))
    length(s) > max_length && (s = String(strip(first(s, max_length), '.')))
    (isempty(s) || lowercase(first(split(s, '.'))) in _RESERVED_FILENAMES) ? String(default) : s
end

"""
    Facil.multipart_body(parts; boundary = nothing) -> (body, content_type)

Build a `multipart/form-data` body, for testing a handler that reads one.
`parts` is a collection of `name => value` pairs: a string value is a field,
a [`FormFile`](@ref) a file. Returns the body as bytes and the `content-type`
header value that names its boundary.

`boundary` is chosen at random when `nothing`; a boundary you pass must not
occur in the parts.

# Throws
`ArgumentError` for a name or file name with a line break, an invalid
`boundary`, or a `boundary` that occurs in a part.

# Examples
```jldoctest
julia> form = Facil.multipart_body(["user" => "ada", "cv" => FormFile("cv.txt", "text/plain", "hello")]; boundary = "B");

julia> form.content_type
"multipart/form-data; boundary=B"

julia> print(replace(String(copy(form.body)), "\\r\\n" => "\\n"))
--B
content-disposition: form-data; name="user"

ada
--B
content-disposition: form-data; name="cv"; filename="cv.txt"
content-type: text/plain

hello
--B--

julia> multipart(Facil.test_request("POST", "/", form.body; headers = ["content-type" => form.content_type]))
MultipartForm(1 field, 1 file)
```
"""
function multipart_body(parts; boundary::Union{Nothing,AbstractString} = nothing)
    items = Tuple{String,Union{Nothing,String},Union{Nothing,String},Vector{UInt8}}[]
    for (name, value) in parts
        if value isa FormFile
            push!(items, (_mp_quote(string(name)), _mp_quote(value.filename), value.content_type, value.data))
        elseif value isa AbstractString
            push!(items, (_mp_quote(string(name)), nothing, nothing, Vector{UInt8}(codeunits(String(value)))))
        else
            throw(ArgumentError("multipart_body: the value of $(repr(name)) must be a string or a FormFile, got $(typeof(value))"))
        end
    end
    clash(b) = (d = Vector{UInt8}("--" * b); any(it -> findfirst(d, it[4]) !== nothing, items))
    if boundary === nothing
        b = "FacilFormBoundary" * string(rand(UInt64); base = 16, pad = 16)
        while clash(b)
            b = "FacilFormBoundary" * string(rand(UInt64); base = 16, pad = 16)
        end
    else
        b = String(boundary)
        (1 <= ncodeunits(b) <= 70 && all(_bchar, codeunits(b)) && !endswith(b, ' ')) ||
            throw(ArgumentError("multipart_body: invalid boundary $(repr(b))"))
        clash(b) && throw(ArgumentError("multipart_body: the boundary $(repr(b)) occurs in a part"))
    end
    io = IOBuffer()
    for (name, filename, ct, data) in items
        print(io, "--", b, "\r\ncontent-disposition: form-data; name=\"", name, '"')
        filename === nothing || print(io, "; filename=\"", filename, '"')
        print(io, "\r\n")
        filename === nothing || print(io, "content-type: ", ct, "\r\n")
        print(io, "\r\n")
        write(io, data)
        print(io, "\r\n")
    end
    print(io, "--", b, "--\r\n")
    quoted = all(_tchar, codeunits(b)) ? b : "\"" * b * "\""
    (body = take!(io), content_type = "multipart/form-data; boundary=" * quoted)
end

function _mp_quote(s::String)
    any(b -> b < 0x20 || b == 0x7f, codeunits(s)) &&
        throw(ArgumentError("multipart_body: control character in the name $(repr(s))"))
    replace(s, "\\" => "\\\\", "\"" => "\\\"")
end
