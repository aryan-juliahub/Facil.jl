# Signed values and signed cookies: HMAC-SHA256 over a base64url payload. Pure Julia.

import SHA
import Random

const _B64URL = Vector{UInt8}(codeunits("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"))
const _B64URL_REV = let t = fill(0xff, 256)
    for (i, c) in enumerate(_B64URL)
        t[c+1] = UInt8(i - 1)
    end
    t
end

function _b64url(bytes::AbstractVector{UInt8})
    n = length(bytes)
    out = Base.StringVector(4 * (n ÷ 3) + (n % 3 == 0 ? 0 : n % 3 + 1))
    i, j = 1, 1
    @inbounds while i + 2 <= n
        x = UInt32(bytes[i]) << 16 | UInt32(bytes[i+1]) << 8 | UInt32(bytes[i+2])
        out[j] = _B64URL[(x>>18)+1]
        out[j+1] = _B64URL[((x>>12)&0x3f)+1]
        out[j+2] = _B64URL[((x>>6)&0x3f)+1]
        out[j+3] = _B64URL[(x&0x3f)+1]
        i += 3
        j += 4
    end
    @inbounds if n - i == 0
        x = UInt32(bytes[i]) << 16
        out[j] = _B64URL[(x>>18)+1]
        out[j+1] = _B64URL[((x>>12)&0x3f)+1]
    elseif n - i == 1
        x = UInt32(bytes[i]) << 16 | UInt32(bytes[i+1]) << 8
        out[j] = _B64URL[(x>>18)+1]
        out[j+1] = _B64URL[((x>>12)&0x3f)+1]
        out[j+2] = _B64URL[((x>>6)&0x3f)+1]
    end
    String(out)
end

# Unpadded base64url, canonical encodings only; `nothing` for anything else.
function _b64url_decode(s::AbstractString)
    cu = codeunits(s)
    n = length(cu)
    n % 4 == 1 && return nothing
    out = Vector{UInt8}(undef, 3 * (n ÷ 4) + max(0, n % 4 - 1))
    i, j = 1, 1
    @inbounds while i <= n
        k = min(4, n - i + 1)
        x = UInt32(0)
        for t in 0:k-1
            v = _B64URL_REV[cu[i+t]+1]
            v == 0xff && return nothing
            x |= UInt32(v) << (18 - 6t)
        end
        if k == 4
            out[j] = (x >> 16) % UInt8
            out[j+1] = (x >> 8) % UInt8
            out[j+2] = x % UInt8
            j += 3
        elseif k == 3
            x & 0xff == 0 || return nothing
            out[j] = (x >> 16) % UInt8
            out[j+1] = (x >> 8) % UInt8
            j += 2
        else
            x & 0xffff == 0 || return nothing
            out[j] = (x >> 16) % UInt8
            j += 1
        end
        i += k
    end
    out
end

_secret_bytes(s::AbstractString) = Vector{UInt8}(codeunits(String(s)))
_secret_bytes(s::AbstractVector{UInt8}) = Vector{UInt8}(s)
_secret_bytes(s) = throw(ArgumentError("a secret must be a string or bytes, got $(typeof(s))"))

struct SigningKeys
    keys::Vector{Vector{UInt8}}
end

const SECRET_MIN = 32

_signing_keys(k::SigningKeys) = k
function _signing_keys(secret)
    list = secret isa Union{AbstractString,AbstractVector{UInt8}} ? (secret,) : secret
    keys = Vector{UInt8}[_secret_bytes(s) for s in list]
    isempty(keys) && throw(ArgumentError("no secret given"))
    for k in keys
        length(k) >= SECRET_MIN ||
            throw(ArgumentError("a secret must be at least $SECRET_MIN bytes long, got $(length(k)); make one with Facil.random_secret()"))
    end
    SigningKeys(keys)
end
Base.show(io::IO, k::SigningKeys) = print(io, "SigningKeys(", length(k.keys), length(k.keys) == 1 ? " key)" : " keys)")

"""
    Facil.random_secret(nbytes = 48) -> String

A new secret for [`Facil.sign`](@ref), [`set_signed_cookie!`](@ref) and
[`sessions`](@ref): `nbytes` bytes from the operating system's random source,
as unpadded base64url text.

Make one once and keep it outside the source code, in an environment
variable or a secret store; a server that makes a new secret each time it
starts logs every user out at each restart.

# Examples
```jldoctest
julia> length(Facil.random_secret()), Facil.random_secret() == Facil.random_secret()
(64, false)
```
"""
random_secret(nbytes::Integer = 48) = _b64url(rand(Random.RandomDevice(), UInt8, nbytes))

"""
    Facil.secure_compare(a, b) -> Bool

Whether `a` and `b` (strings or bytes) are equal, in a time that depends on
their lengths only. Compare secrets with it: tokens, API keys, signatures.
`==` stops at the first byte that differs, which tells an attacker who can
measure the time how much of a guess was right.

# Examples
```jldoctest
julia> Facil.secure_compare("s3cret-token", "s3cret-token"), Facil.secure_compare("s3cret-token", "s3cret-tokem")
(true, false)
```
"""
function secure_compare(a::Union{AbstractString,AbstractVector{UInt8}}, b::Union{AbstractString,AbstractVector{UInt8}})
    x = a isa AbstractString ? codeunits(a) : a
    y = b isa AbstractString ? codeunits(b) : b
    length(x) == length(y) || return false
    acc = 0x00
    for i in 1:length(x)
        acc |= @inbounds x[firstindex(x)+i-1] ⊻ y[firstindex(y)+i-1]
    end
    acc == 0x00
end

"""
    Facil.sign(value, secret; salt = "") -> String

`value` (a string or bytes) with a signature that [`Facil.unsign`](@ref)
checks: `base64url(value) * "." * base64url(mac)`, where `mac` is the
HMAC-SHA256 of the encoded value and `salt` under `secret`. The result has
only letters, digits, `-`, `_` and `.`, so it fits in a cookie, a URL or a
header as it is.

The value is signed, not encrypted: whoever holds the result can read it,
but cannot change it or make another.

# Arguments
- `secret`: a string or bytes of at least 32 bytes, or a vector or tuple of
  them, of which the first signs (see [`Facil.unsign`](@ref) for rotation).
  [`Facil.random_secret`](@ref) makes one.
- `salt`: says what the value is for. A value signed with one salt does not
  verify under another, so a signed user id cannot be replayed as, say, a
  signed password-reset token. [`set_signed_cookie!`](@ref) uses the cookie's
  name.

# Throws
`ArgumentError` for a secret shorter than 32 bytes.

# Examples
```jldoctest
julia> secret = "0123456789abcdef0123456789abcdef";

julia> token = Facil.sign("user=7", secret)
"dXNlcj03.GYRAKLiSZpgly5c5JLVm_Rn8F1VVV4cuf1oi3cdbS_0"

julia> Facil.unsign(token, secret), Facil.unsign(replace(token, "dXNlcj03" => "dXNlcj04"), secret)
("user=7", nothing)
```
"""
function sign(value::Union{AbstractString,AbstractVector{UInt8}}, secret; salt::AbstractString = "")
    keys = _signing_keys(secret)
    payload = _b64url(value isa AbstractString ? codeunits(String(value)) : value)
    string(payload, '.', _b64url(SHA.hmac_sha256(first(keys.keys), string(payload, '.', salt))))
end

"""
    Facil.unsign(token, secret; salt = "") -> Union{String,Nothing}

The value [`Facil.sign`](@ref) signed into `token`, or `nothing` when the
token was not made with one of the secrets and this `salt`, or was changed.
Signatures are compared in constant time.

`secret` may be a vector or tuple of secrets, and a token made with any of
them is accepted. To rotate a secret, put the new one first and keep the old
one after it for as long as tokens signed with it should stay valid:
`[new, old]` signs with `new` and accepts both.

# Examples
```jldoctest
julia> old, new = "0123456789abcdef0123456789abcdef", "fedcba9876543210fedcba9876543210";

julia> token = Facil.sign("cart-17", old);

julia> Facil.unsign(token, [new, old]), Facil.unsign(token, new), Facil.unsign(token, old; salt = "other")
("cart-17", nothing, nothing)
```
"""
function unsign(token::AbstractString, secret; salt::AbstractString = "")
    keys = _signing_keys(secret)
    t = String(token)
    dot = findfirst(==(UInt8('.')), codeunits(t))
    dot === nothing && return nothing
    payload, mac = SubString(t, 1, dot - 1), SubString(t, dot + 1)
    ncodeunits(mac) == 43 || return nothing
    msg = string(payload, '.', salt)
    ok = false
    for k in keys.keys
        ok |= secure_compare(mac, _b64url(SHA.hmac_sha256(k, msg)))
    end
    ok || return nothing
    bytes = _b64url_decode(payload)
    bytes === nothing ? nothing : String(bytes)
end

# Every value the request's cookie headers give `name`, in order.
function _cookie_values(req::Request, name::AbstractString)
    out = String[]
    for hv in get_all(headers(req), header.COOKIE)
        s = as_str(hv)
        cu = codeunits(s)
        n = length(cu)
        start = 1
        while start <= n
            stop = something(findnext(==(UInt8(';')), cu, start), n + 1)
            a, b = _trim(cu, start, stop - 1)
            eq = a <= b ? findnext(==(UInt8('=')), cu, a) : nothing
            if eq !== nothing && eq <= b
                na, nb = _trim(cu, a, eq - 1)
                if view(cu, na:nb) == codeunits(name)
                    va, vb = _trim(cu, eq + 1, b)
                    if vb > va && cu[va] == UInt8('"') && cu[vb] == UInt8('"')
                        va += 1
                        vb -= 1
                    end
                    push!(out, String(cu[va:vb]))
                end
            end
            start = stop + 1
        end
    end
    out
end

"""
    set_signed_cookie!(res::Response, name, value, secret; kw...) -> res

[`set_cookie!`](@ref) with a value the client cannot change: the cookie
holds [`Facil.sign`](@ref)`(value, secret; salt = name)`. Read it back with
[`signed_cookie`](@ref).

`value` may be any string or bytes; it needs no escaping. The client can
still read it (decode the part before the `.`), so do not put secrets in it.
A signed cookie can be replayed as long as its secret is accepted: give it a
`max_age`, and put an expiry inside the value if it must stop being valid at
a known time. For per-user state see [`sessions`](@ref).

# Arguments
- `secret`: at least 32 bytes, or several (the first signs); see
  [`Facil.sign`](@ref).
- `kw...`: the keywords of [`set_cookie!`](@ref) except `escape`.

# Examples
```jldoctest
julia> secret = "0123456789abcdef0123456789abcdef";

julia> res = set_signed_cookie!(Response(StatusCodes.OK, ""), "uid", "7", secret; path = "/", http_only = true);

julia> String(headers(res)["set-cookie"])
"uid=Nw.F3Fj4lnCL-ggoKfP8iooYuUufzXeCc67bRk9K_Z-NCs; Path=/; HttpOnly"

julia> req = Request(; headers = ["cookie" => "uid=Nw.F3Fj4lnCL-ggoKfP8iooYuUufzXeCc67bRk9K_Z-NCs"]);

julia> signed_cookie(req, "uid", secret)
"7"
```
"""
set_signed_cookie!(res::Response, name::AbstractString, value::Union{AbstractString,AbstractVector{UInt8}}, secret; kw...) =
    set_cookie!(res, name, sign(value, secret; salt = name); kw...)

"""
    signed_cookie(req::Request, name, secret; default = nothing)

The value of the cookie `name` that [`set_signed_cookie!`](@ref) set, or
`default` when the request has no such cookie or its signature does not
verify under `secret` (a secret, or several for rotation: see
[`Facil.unsign`](@ref)).

When the client sends several cookies called `name`, the first one that
verifies is returned, so a forged cookie planted beside the real one does
not hide it.

# Examples
```jldoctest
julia> secret = "0123456789abcdef0123456789abcdef";

julia> req = Request(; headers = ["cookie" => "uid=Nw.forged; theme=dark"]);

julia> signed_cookie(req, "uid", secret), signed_cookie(req, "uid", secret; default = "guest")
(nothing, "guest")
```
"""
function signed_cookie(req::Request, name::AbstractString, secret; default = nothing)
    keys = _signing_keys(secret)
    for v in _cookie_values(req, name)
        value = unsign(v, keys; salt = name)
        value === nothing || return value
    end
    default
end
