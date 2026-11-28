# `buf[1:pos]` is the JSON written so far; the rest of `buf` is spare room.
mutable struct JSONWriter
    buf::Vector{UInt8}
    pos::Int
end

@noinline function grow!(w::JSONWriter, n::Int)
    resize!(w.buf, max(2 * length(w.buf), w.pos + n))
    nothing
end
@inline ensure!(w::JSONWriter, n::Int) = (w.pos + n > length(w.buf) && grow!(w, n); nothing)

@inline function emit!(w::JSONWriter, b::UInt8)
    ensure!(w, 1)
    @inbounds w.buf[w.pos += 1] = b
    nothing
end

@inline function emit!(w::JSONWriter, s::String)
    n = sizeof(s)
    ensure!(w, n)
    buf = w.buf
    GC.@preserve s buf unsafe_copyto!(pointer(buf, w.pos + 1), pointer(s), n)
    w.pos += n
    nothing
end

json_unsupported(x) = throw(ArgumentError("cannot write a value of type $(typeof(x)) as JSON"))

"""
    Facil.json_value(x)

The value written in place of `x` by [`json_response`](@ref) and
[`Facil.json_bytes`](@ref). It returns `x` itself by default; add a method to
give one of your types another JSON form.

# Examples
```jldoctest
julia> struct Celsius
           degrees::Float64
       end

julia> Facil.json_value(c::Celsius) = string(c.degrees, " °C");

julia> String(Facil.json_bytes((outside = Celsius(21.5),)))
"{\\"outside\\":\\"21.5 °C\\"}"
```
"""
json_value(x) = x

write_json(w::JSONWriter, ::Union{Nothing,Missing}) = emit!(w, "null")
write_json(w::JSONWriter, x::Bool) = emit!(w, x ? "true" : "false")

function write_json(w::JSONWriter, x::Union{Int8,Int16,Int32,Int64,UInt8,UInt16,UInt32,UInt64})
    ensure!(w, 20)
    u = x < 0 ? -(x % UInt64) : x % UInt64
    pos = w.pos
    buf = w.buf
    if x < 0
        @inbounds buf[pos += 1] = UInt8('-')
    end
    n = ndigits(u)
    i = pos + n
    @inbounds while true
        u, r = divrem(u, 0x000000000000000a)
        buf[i] = UInt8('0') + (r % UInt8)
        i -= 1
        u == 0 && break
    end
    w.pos = pos + n
    nothing
end
write_json(w::JSONWriter, x::Integer) = emit!(w, string(x))

function write_json(w::JSONWriter, x::Union{Float16,Float32,Float64})
    isfinite(x) || throw(ArgumentError("$x has no JSON form; replace NaN and infinite numbers before writing"))
    ensure!(w, Base.Ryu.neededdigits(typeof(x)))
    w.pos = Base.Ryu.writeshortest(w.buf, w.pos + 1, x) - 1
    nothing
end
write_json(w::JSONWriter, x::Real) = write_json(w, Float64(x))

const HEX_DIGITS = b"0123456789abcdef"

@noinline function write_escaped(w::JSONWriter, s::String)
    ensure!(w, 6 * sizeof(s) + 2)
    buf = w.buf
    pos = w.pos
    @inbounds buf[pos += 1] = UInt8('"')
    @inbounds for c in s
        if !isvalid(c)
            buf[pos+1] = 0xef; buf[pos+2] = 0xbf; buf[pos+3] = 0xbd
            pos += 3
        elseif c == '"' || c == '\\'
            buf[pos+1] = UInt8('\\'); buf[pos+2] = c % UInt8
            pos += 2
        elseif c < ' '
            b = c % UInt8
            e = b == 0x08 ? UInt8('b') : b == 0x09 ? UInt8('t') : b == 0x0a ? UInt8('n') :
                b == 0x0c ? UInt8('f') : b == 0x0d ? UInt8('r') : 0x00
            buf[pos+1] = UInt8('\\')
            if e != 0x00
                buf[pos+2] = e
                pos += 2
            else
                buf[pos+2] = UInt8('u'); buf[pos+3] = UInt8('0'); buf[pos+4] = UInt8('0')
                buf[pos+5] = HEX_DIGITS[(b>>4)+1]; buf[pos+6] = HEX_DIGITS[(b&0x0f)+1]
                pos += 6
            end
        else
            u = bswap(reinterpret(UInt32, c))
            for _ in 1:ncodeunits(c)
                buf[pos += 1] = u % UInt8
                u >>= 8
            end
        end
    end
    @inbounds buf[pos += 1] = UInt8('"')
    w.pos = pos
    nothing
end

function write_json(w::JSONWriter, s::String)
    n = sizeof(s)
    ensure!(w, n + 2)
    buf = w.buf
    pos = w.pos
    special = false
    high = 0x00
    @inbounds buf[pos+1] = UInt8('"')
    @inbounds @simd for i in 1:n
        c = codeunit(s, i)
        special |= (c < 0x20) | (c == UInt8('"')) | (c == UInt8('\\'))
        high |= c
        buf[pos+1+i] = c
    end
    (special || (high >= 0x80 && !isvalid(s))) && return write_escaped(w, s)
    @inbounds buf[pos+n+2] = UInt8('"')
    w.pos = pos + n + 2
    nothing
end
write_json(w::JSONWriter, s::AbstractString) = write_json(w, String(s))
write_json(w::JSONWriter, x::Union{Symbol,AbstractChar,Enum,Base.UUID,Dates.TimeType}) = write_json(w, string(x))

# Checks the common types by hand, so that a container of `Any` costs a type
# test per element and not a dynamic call.
@inline function write_any(w::JSONWriter, v)
    if v isa String
        write_json(w, v)
    elseif v isa Int
        write_json(w, v)
    elseif v isa Float64
        write_json(w, v)
    elseif v isa Bool
        write_json(w, v)
    elseif v isa Nothing
        write_json(w, v)
    elseif v isa Dict{String,Any}
        write_json(w, v)
    elseif v isa Vector{Any}
        write_json(w, v)
    elseif v isa Vector{String}
        write_json(w, v)
    else
        write_json(w, v)
    end
end

write_key(w::JSONWriter, k::AbstractString) = write_json(w, k)
write_key(w::JSONWriter, k::Union{Symbol,AbstractChar,Enum}) = write_json(w, string(k))
write_key(w::JSONWriter, k::Integer) = (emit!(w, UInt8('"')); write_json(w, k); emit!(w, UInt8('"')))
write_key(::JSONWriter, k) = throw(ArgumentError("a JSON object key must be a string, symbol or integer, got $(typeof(k))"))

function write_json(w::JSONWriter, d::AbstractDict)
    emit!(w, UInt8('{'))
    first = true
    for (k, v) in d
        first || emit!(w, UInt8(','))
        first = false
        write_key(w, k)
        emit!(w, UInt8(':'))
        write_any(w, v)
    end
    emit!(w, UInt8('}'))
end

function write_json(w::JSONWriter, a::Union{AbstractVector,AbstractSet,Base.Generator})
    emit!(w, UInt8('['))
    first = true
    for v in a
        first || emit!(w, UInt8(','))
        first = false
        write_any(w, v)
    end
    emit!(w, UInt8(']'))
end
write_json(::JSONWriter, a::AbstractArray) =
    throw(ArgumentError("only vectors are written as JSON arrays; turn a $(ndims(a))-dimensional array into nested vectors first"))

@inline write_items(::JSONWriter) = nothing
@inline write_items(w::JSONWriter, x) = write_json(w, x)
@inline write_items(w::JSONWriter, x, rest...) = (write_json(w, x); emit!(w, UInt8(',')); write_items(w, rest...))
write_json(w::JSONWriter, t::Tuple) = (emit!(w, UInt8('[')); write_items(w, t...); emit!(w, UInt8(']')))

json_literal(s::AbstractString) = (w = JSONWriter(Vector{UInt8}(undef, 64), 0); write_json(w, String(s)); String(resize!(w.buf, w.pos)))

@generated function write_fields(w::JSONWriter, x::T) where {T}
    (isstructtype(T) && !(T <: Union{Function,Type,Module,IO,Task,Regex,Ptr})) || return :(json_unsupported(x))
    names = fieldnames(T)
    isempty(names) && return :(emit!(w, "{}"))
    body = Expr(:block)
    for (i, name) in enumerate(names)
        push!(body.args, :(emit!(w, $(string(i == 1 ? '{' : ',', json_literal(string(name)), ':')))))
        push!(body.args, :(write_any(w, getfield(x, $i))))
    end
    push!(body.args, :(emit!(w, UInt8('}'))))
    body
end

write_json(w::JSONWriter, x::NamedTuple) = write_fields(w, x)
function write_json(w::JSONWriter, x)
    y = json_value(x)
    y === x ? write_fields(w, x) : write_json(w, y)
end

"""
    Facil.json_bytes(x; sizehint = 256) -> Vector{UInt8}

`x` as compact JSON text in UTF-8, the bytes [`json_response`](@ref) sends.
`sizehint` is the first size of the output buffer, which doubles as needed;
passing the expected size of a large document saves the regrowth.

| Julia value | JSON |
|:--|:--|
| `nothing`, `missing` | `null` |
| `Bool` | `true`, `false` |
| integers | digits |
| `Float64`, `Float32`, `Float16` | the shortest text that reads back as the same number (`1.5`, `3.0`, `1.0e-7`) |
| other real numbers | converted to `Float64` first |
| strings, `Symbol`, `Char`, enums, `UUID`, `Date`, `DateTime`, `Time` | a string |
| `AbstractDict` | an object; keys may be strings, symbols or integers |
| `NamedTuple`, and any other struct | an object of its fields, in field order |
| vectors, sets, tuples, generators | an array |

- **Strings.** `"`, `\\` and the control characters below U+0020 are escaped
  (`\\n`, `\\t`, `\\u001f`, ...); everything else is written as UTF-8, not as
  `\\u` escapes. Each invalid UTF-8 sequence becomes U+FFFD (the replacement
  character), so the output is always valid UTF-8.
- **`NaN`, `Inf` and `-Inf`** have no JSON form: writing one throws an
  `ArgumentError`.
- A matrix, a function or a dictionary key of another type also throws an
  `ArgumentError`. A value that contains itself never finishes (it ends in a
  `StackOverflowError`).
- To give one of your types another form, add a method to
  [`Facil.json_value`](@ref).

# Examples
```jldoctest
julia> String(Facil.json_bytes((id = 7, name = "Ada", tags = ["a", "b"], score = 1.5, note = nothing)))
"{\\"id\\":7,\\"name\\":\\"Ada\\",\\"tags\\":[\\"a\\",\\"b\\"],\\"score\\":1.5,\\"note\\":null}"

julia> String(Facil.json_bytes(Dict("line" => "a\\tb \\"quoted\\"")))
"{\\"line\\":\\"a\\\\tb \\\\\\"quoted\\\\\\"\\"}"
```
"""
function json_bytes(x; sizehint::Integer = 256)
    sizehint >= 0 || throw(ArgumentError("sizehint must not be negative, got $sizehint"))
    w = JSONWriter(Vector{UInt8}(undef, max(Int(sizehint), 16)), 0)
    write_json(w, x)
    resize!(w.buf, w.pos)
end

const JSON_TYPE = hv"application/json"

"""
    json_response(x; status = StatusCodes.OK, headers = nothing, sizehint = 256) -> Response{Vector{UInt8}}

A response whose body is `x` written as JSON, with `content-type:
application/json`. `headers` are added to it (any iterable of `name => value`
pairs). [`Facil.json_bytes`](@ref) lists what `x` may be and how each value is
written.

The body is written straight into the byte vector that is sent, with no
intermediate `String`. Named tuples and structs are the fastest input, because
their field names and types are known when the handler is compiled; a
`Dict{String,Any}` works and is slower.

# Examples
```jldoctest
julia> res = json_response((greeting = "hello Ada", length = 3));

julia> String(copy(body(res))), headers(res)["content-type"]
("{\\"greeting\\":\\"hello Ada\\",\\"length\\":3}", hv"application/json")

julia> res = json_response(Dict("error" => "no such note"); status = StatusCodes.NOT_FOUND);

julia> status(res), String(copy(body(res)))
(StatusCodes.NOT_FOUND, "{\\"error\\":\\"no such note\\"}")
```
"""
function json_response(x; status = StatusCodes.OK, headers = nothing, sizehint::Integer = 256)
    b = json_bytes(x; sizehint)
    h = HeaderMap{HeaderValue}(headers === nothing ? 1 : 4)
    h[header.CONTENT_TYPE] = JSON_TYPE
    if headers !== nothing
        for (k, v) in headers
            h[k] = v
        end
    end
    Response(; status, headers = h, body = b)
end
