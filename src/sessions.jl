# Sessions: middleware, the signed-cookie and store backends, CSRF tokens. Pure Julia.

"""
    SessionStore

The supertype of what [`sessions`](@ref) can keep session data in, given as
its `store` keyword. Facil has [`MemoryStore`](@ref); a store of your own (a
database, Redis) is a subtype with three methods:

```julia
struct MyStore <: SessionStore ... end

Facil.load_session(store::MyStore, id::String)      # -> Dict{String,String} or nothing
Facil.save_session!(store::MyStore, id::String, data::Dict{String,String}, ttl::Int)
Facil.delete_session!(store::MyStore, id::String)
```

- `load_session` returns the data saved under `id`, or `nothing` when there
  is none or it has expired. The session owns the `Dict` it gets: return a
  new one each time.
- `save_session!` keeps `data` under `id` for `ttl` seconds from now,
  replacing what was there. Copy or serialise `data` before returning.
- `delete_session!` forgets `id`; an unknown id is not an error.

The methods are called from handler threads, several at once, so a store
guards its own state. An id is 32 characters of base64url and comes from a
signed cookie: a store is never asked for an id the server did not issue.
A method that throws makes the request fail with a `500`.

# Examples
A store that keeps everything in one `Dict` and ignores the time to live:

```jldoctest
julia> struct DictStore <: SessionStore
           data::Dict{String,Dict{String,String}}
           lock::ReentrantLock
       end

julia> Facil.load_session(s::DictStore, id::String) = lock(() -> (d = get(s.data, id, nothing); d === nothing ? nothing : copy(d)), s.lock);

julia> Facil.save_session!(s::DictStore, id::String, data::Dict{String,String}, ttl::Int) = lock(() -> (s.data[id] = copy(data); nothing), s.lock);

julia> Facil.delete_session!(s::DictStore, id::String) = lock(() -> (delete!(s.data, id); nothing), s.lock);

julia> store = DictStore(Dict(), ReentrantLock());

julia> app = sessions("0123456789abcdef0123456789abcdef"; store)(req -> (session(req)["user"] = "ada"; "saved"));

julia> body(app(Facil.test_request("GET", "/"))), collect(values(store.data))
("saved", [Dict("user" => "ada")])
```
"""
abstract type SessionStore end

"""
    Facil.load_session(store::SessionStore, id::String) -> Union{Dict{String,String},Nothing}

The data saved under `id`, or `nothing`. Part of the [`SessionStore`](@ref)
interface: define it for a store of your own.

# Examples
```jldoctest
julia> store = MemoryStore();

julia> Facil.save_session!(store, "id-1", Dict("user" => "ada"), 60);

julia> Facil.load_session(store, "id-1"), Facil.load_session(store, "id-2")
(Dict("user" => "ada"), nothing)
```
"""
function load_session end

"""
    Facil.save_session!(store::SessionStore, id::String, data::Dict{String,String}, ttl::Int)

Keep `data` under `id` for `ttl` seconds. Part of the [`SessionStore`](@ref)
interface: define it for a store of your own.

# Examples
```jldoctest
julia> store = MemoryStore();

julia> Facil.save_session!(store, "id-1", Dict("cart" => "3"), 60);

julia> Facil.save_session!(store, "id-1", Dict("cart" => "4"), 0);

julia> Facil.load_session(store, "id-1") === nothing
true
```
"""
function save_session! end

"""
    Facil.delete_session!(store::SessionStore, id::String)

Forget `id`. Part of the [`SessionStore`](@ref) interface: define it for a
store of your own.

# Examples
```jldoctest
julia> store = MemoryStore();

julia> Facil.save_session!(store, "id-1", Dict("user" => "ada"), 60);

julia> Facil.delete_session!(store, "id-1");

julia> Facil.load_session(store, "id-1") === nothing, length(store)
(true, 0)
```
"""
function delete_session! end

mutable struct StoreEntry
    const id::String
    data::Dict{String,String}
    expires::Float64
    prev::Union{Nothing,StoreEntry}
    next::Union{Nothing,StoreEntry}
end

"""
    MemoryStore(; max_entries = 100_000)

A [`SessionStore`](@ref) that keeps sessions in this process's memory.

- A session is dropped when its time is up (the `max_age` of
  [`sessions`](@ref)), found either when it is next asked for or when
  another session is saved.
- At most `max_entries` sessions are kept. Saving one more drops the session
  that was used least recently, so a flood of new sessions costs old idle
  ones, never unbounded memory.
- `length(store)` is the number of sessions held, `empty!(store)` drops them
  all (everyone is logged out).

Sessions are lost when the process stops and are not shared between
processes: with several servers behind a load balancer, use cookie sessions
or a store that all of them reach. Safe to use from several threads.

# Examples
```jldoctest
julia> store = MemoryStore(max_entries = 2);

julia> for id in ("a", "b", "c")
           Facil.save_session!(store, id, Dict("user" => id), 60)
       end

julia> length(store), Facil.load_session(store, "a"), Facil.load_session(store, "c")
(2, nothing, Dict("user" => "c"))
```
"""
mutable struct MemoryStore <: SessionStore
    const lock::Threads.SpinLock
    const entries::Dict{String,StoreEntry}
    head::Union{Nothing,StoreEntry}
    tail::Union{Nothing,StoreEntry}
    const max_entries::Int
end

function MemoryStore(; max_entries::Integer = 100_000)
    max_entries >= 1 || throw(ArgumentError("max_entries must be at least 1, got $max_entries"))
    MemoryStore(Threads.SpinLock(), Dict{String,StoreEntry}(), nothing, nothing, Int(max_entries))
end

Base.show(io::IO, s::MemoryStore) = print(io, "MemoryStore(", length(s), " of ", s.max_entries, " sessions)")
Base.length(s::MemoryStore) = (lock(s.lock); n = length(s.entries); unlock(s.lock); n)

function Base.empty!(s::MemoryStore)
    lock(s.lock)
    empty!(s.entries)
    s.head = s.tail = nothing
    unlock(s.lock)
    s
end

function _unlink!(s::MemoryStore, e::StoreEntry)
    p, n = e.prev, e.next
    p === nothing ? (s.head = n) : (p.next = n)
    n === nothing ? (s.tail = p) : (n.prev = p)
    e.prev = e.next = nothing
    nothing
end

function _push_front!(s::MemoryStore, e::StoreEntry)
    h = s.head
    e.next = h
    h === nothing ? (s.tail = e) : (h.prev = e)
    s.head = e
    nothing
end

function load_session(s::MemoryStore, id::String)
    now = time()
    lock(s.lock)
    e = get(s.entries, id, nothing)
    data = nothing
    if e !== nothing
        _unlink!(s, e)
        if e.expires <= now
            delete!(s.entries, id)
        else
            _push_front!(s, e)
            data = e.data
        end
    end
    unlock(s.lock)
    data === nothing ? nothing : copy(data)
end

function save_session!(s::MemoryStore, id::String, data::Dict{String,String}, ttl::Integer)
    kept = copy(data)
    now = time()
    fresh = StoreEntry(id, kept, now + ttl, nothing, nothing)
    lock(s.lock)
    e = get(s.entries, id, nothing)
    if e === nothing
        t = s.tail
        while t !== nothing && (t.expires <= now || length(s.entries) >= s.max_entries)
            _unlink!(s, t)
            delete!(s.entries, t.id)
            t = s.tail
        end
        s.entries[id] = fresh
        _push_front!(s, fresh)
    else
        e.data, e.expires = kept, now + ttl
        _unlink!(s, e)
        _push_front!(s, e)
    end
    unlock(s.lock)
    nothing
end

function delete_session!(s::MemoryStore, id::String)
    lock(s.lock)
    e = pop!(s.entries, id, nothing)
    e === nothing || _unlink!(s, e)
    unlock(s.lock)
    nothing
end

struct SessionConfig
    keys::SigningKeys
    store::Union{Nothing,SessionStore}
    cookie::String
    max_age::Int
    path::String
    domain::Union{Nothing,String}
    secure::Union{Bool,Symbol}
    http_only::Bool
    same_site::Union{Nothing,Symbol}
    rolling::Bool
end

"""
    Session <: AbstractDict{String,String}

The session of a request, from [`session`](@ref)`(req)`: a dictionary of
strings that the [`sessions`](@ref) middleware loads before the handler and
saves after it.

```julia
s = session(req)
s["user"] = "ada"            # set
get(s, "user", nothing)      # read; s["user"] throws a KeyError when missing
delete!(s, "cart")           # remove one key
empty!(s)                    # log out: the session and its cookie are removed
```

Keys and values are strings (a `Symbol` key is accepted); convert numbers
with `string` and `parse`. `haskey`, `length`, `isempty`, `keys`, `pop!` and
iteration work as on a `Dict`. `show` prints the number of keys only, not
the data.

`s.id` is the session's id in the store, a `String`, or `nothing` for a
cookie session and for a session that was never saved. See
[`regenerate!`](@ref) to change it.

A `Session` belongs to its request: use it in the handler, from one task. A
change made after the handler returned (inside a [`stream`](@ref) or
[`sse`](@ref) body) is not saved.

# Examples
```jldoctest
julia> seen = Ref{Any}();

julia> app = sessions("0123456789abcdef0123456789abcdef")(req -> (seen[] = session(req); "ok"));

julia> app(Facil.test_request("GET", "/"));

julia> s = seen[]
Session(0 keys)

julia> s["user"] = "ada"; s[:theme] = "dark";

julia> s["user"], get(s, "cart", "empty"), haskey(s, :theme), sort(collect(keys(s)))
("ada", "empty", true, ["theme", "user"])

julia> delete!(s, "theme"); length(s), isempty(empty!(s))
(1, true)
```
"""
mutable struct Session <: AbstractDict{String,String}
    const config::SessionConfig
    const req::Request
    id::Union{Nothing,String}
    stale::Union{Nothing,String}
    data::Dict{String,String}
    loaded::Bool
    had_cookie::Bool
    modified::Bool
end

function _load!(s::Session)
    s.loaded && return s
    s.loaded = true
    cfg = s.config
    for v in _cookie_values(s.req, cfg.cookie)
        s.had_cookie = true
        payload = unsign(v, cfg.keys; salt = cfg.cookie)
        payload === nothing && continue
        if cfg.store === nothing
            bar = findfirst(==(UInt8('|')), codeunits(payload))
            bar === nothing && continue
            expires = tryparse(Int, SubString(payload, 1, bar - 1))
            (expires === nothing || expires <= time()) && continue
            data = _session_pairs(SubString(payload, bar + 1))
            data === nothing && continue
            s.data = data
            return s
        else
            data = load_session(cfg.store, payload)
            data === nothing && continue
            s.id, s.data = payload, data
            return s
        end
    end
    s
end

function _session_pairs(s::AbstractString)
    data = Dict{String,String}()
    for piece in eachsplit(s, '&'; keepempty = false)
        eq = findfirst(==(UInt8('=')), codeunits(piece))
        eq === nothing && return nothing
        k, v = _percent_bytes(SubString(piece, 1, eq - 1)), _percent_bytes(SubString(piece, eq + 1))
        (k === nothing || v === nothing) && return nothing
        data[String(k)] = String(v)
    end
    data
end

_data(s::Session) = _load!(s).data

Base.length(s::Session) = length(_data(s))
Base.iterate(s::Session, st...) = iterate(_data(s), st...)
Base.haskey(s::Session, k::Union{AbstractString,Symbol}) = haskey(_data(s), string(k))
Base.get(s::Session, k::Union{AbstractString,Symbol}, default) = get(_data(s), string(k), default)
Base.getindex(s::Session, k::Union{AbstractString,Symbol}) = _data(s)[string(k)]

function Base.setindex!(s::Session, v::AbstractString, k::Union{AbstractString,Symbol})
    _data(s)[string(k)] = String(v)
    s.modified = true
    s
end
Base.setindex!(::Session, v, k::Union{AbstractString,Symbol}) =
    throw(ArgumentError("a session holds strings: convert the $(typeof(v)) for $(repr(k)) with string(...)"))

function Base.delete!(s::Session, k::Union{AbstractString,Symbol})
    d = _data(s)
    key = string(k)
    haskey(d, key) && (delete!(d, key); s.modified = true)
    s
end

function Base.pop!(s::Session, k::Union{AbstractString,Symbol}, default)
    d = _data(s)
    key = string(k)
    haskey(d, key) || return default
    s.modified = true
    pop!(d, key)
end
function Base.pop!(s::Session, k::Union{AbstractString,Symbol})
    v = pop!(s, k, nothing)
    v === nothing ? throw(KeyError(string(k))) : v
end

function Base.empty!(s::Session)
    d = _data(s)
    isempty(d) || (empty!(d); s.modified = true)
    s
end

Base.show(io::IO, s::Session) = (n = length(s); print(io, "Session(", n, n == 1 ? " key)" : " keys)"))
Base.show(io::IO, ::MIME"text/plain", s::Session) = show(io, s)

function Base.getproperty(s::Session, f::Symbol)
    f === :id && _load!(s)
    getfield(s, f)
end

"""
    session(req::Request) -> Session

The [`Session`](@ref) of this request. It is read from the request's cookie
(and the store) the first time it is asked for, so a handler that never
calls `session` costs nothing. A request without a valid session cookie gets
an empty session, which is only saved, and only then gets a cookie, once
something is put in it.

# Throws
`ArgumentError` when the request did not pass through the
[`sessions`](@ref) middleware.

# Examples
```jldoctest
julia> app = Router();

julia> use!(app, sessions("0123456789abcdef0123456789abcdef"));

julia> route!(app, "POST", "/login") do req
           session(req)["user"] = "ada"
           "welcome"
       end;

julia> route!(app, "GET", "/me", req -> get(session(req), "user", "nobody"));

julia> res = Facil.test_response(app, "POST", "/login");

julia> cookie = first(split(String(headers(res)["set-cookie"]), ';'));

julia> body(Facil.test_response(app, "GET", "/me"; headers = ["cookie" => cookie])), body(Facil.test_response(app, "GET", "/me"))
("ada", "nobody")
```
"""
function session(req::Request)
    s = get(extensions(req), Session, nothing)
    s === nothing &&
        throw(ArgumentError("session(req): this request did not pass through the sessions middleware; add use!(router, sessions(secret))"))
    s
end

"""
    regenerate!(s::Session) -> s

Give the session a new id and keep its data. The old id stops working when
the response is sent.

Call it whenever the user's rights change, above all at login. An attacker
who planted a session id in the victim's browser beforehand (session
fixation) is then left with an id that no longer exists.

For a cookie session, which has no id, this only renews the cookie; clear
what the visitor could have put there before login with `empty!(s)` first.

# Examples
```jldoctest
julia> app = Router();

julia> use!(app, sessions("0123456789abcdef0123456789abcdef"; store = MemoryStore()));

julia> route!(app, "POST", "/cart", req -> (session(req)["cart"] = "3 items"; "added"));

julia> route!(app, "GET", "/cart", req -> get(session(req), "cart", "no session"));

julia> route!(app, "POST", "/login", req -> (regenerate!(session(req))["user"] = "ada"; "welcome"));

julia> cookie(res) = first(split(String(headers(res)["set-cookie"]), ';'));

julia> visitor = cookie(Facil.test_response(app, "POST", "/cart"));

julia> member = cookie(Facil.test_response(app, "POST", "/login"; headers = ["cookie" => visitor]));

julia> cart(c) = body(Facil.test_response(app, "GET", "/cart"; headers = ["cookie" => c]));

julia> cart(member), cart(visitor), member != visitor
("3 items", "no session", true)
```
"""
function regenerate!(s::Session)
    _load!(s)
    if s.id !== nothing
        s.stale = s.id
        s.id = nothing
    end
    s.modified = true
    s
end

_session_id() = _b64url(rand(Random.RandomDevice(), UInt8, 24))

function _session_secure(cfg::SessionConfig, req::Request)
    cfg.secure isa Bool && return cfg.secure
    c = connection(req)
    c !== nothing && c.tls
end

const COOKIE_MAX = 4096

function _commit!(s::Session, res::Response)
    s.loaded || return nothing
    cfg = s.config
    store = cfg.store
    secure = _session_secure(cfg, s.req)
    if isempty(s.data)
        if store !== nothing
            s.id === nothing || delete_session!(store, s.id)
            s.stale === nothing || delete_session!(store, s.stale)
            s.id = s.stale = nothing
        end
        s.had_cookie && delete_cookie!(res, cfg.cookie; path = cfg.path, domain = cfg.domain, secure,
                                       http_only = cfg.http_only, same_site = cfg.same_site)
        return nothing
    end
    (s.modified || cfg.rolling) || return nothing
    if store === nothing
        io = IOBuffer()
        print(io, ceil(Int, time()) + cfg.max_age, '|')
        first = true
        for (k, v) in s.data
            first || print(io, '&')
            first = false
            print(io, percent_encode(k), '=', percent_encode(v))
        end
        value = sign(take!(io), cfg.keys; salt = cfg.cookie)
        sizeof(cfg.cookie) + sizeof(value) + 1 > COOKIE_MAX &&
            throw(ArgumentError("the session is too large for a cookie ($(sizeof(value)) bytes signed; the limit is $COOKIE_MAX with the name): keep less in it, or give sessions a store"))
    else
        s.id === nothing && (s.id = _session_id())
        save_session!(store, s.id, s.data, cfg.max_age)
        s.stale === nothing || delete_session!(store, s.stale)
        s.stale = nothing
        value = sign(s.id, cfg.keys; salt = cfg.cookie)
    end
    s.modified = false
    set_cookie!(res, cfg.cookie, value; path = cfg.path, domain = cfg.domain, max_age = cfg.max_age, secure,
                http_only = cfg.http_only, same_site = cfg.same_site)
    nothing
end

"""
    sessions(secret; store = nothing, cookie = "session", max_age = 86400,
             path = "/", domain = nothing, secure = :auto, http_only = true,
             same_site = :lax, rolling = false)

Middleware (for [`use!`](@ref), or called on a handler) that gives each
request a [`Session`](@ref): per-visitor data that lasts from one request to
the next. Handlers reach it with [`session`](@ref)`(req)`.

```julia
app = Router()
use!(app, sessions(ENV["SESSION_SECRET"]))
route!(app, "POST", "/login") do req
    s = regenerate!(session(req))
    s["user"] = "ada"
    "welcome"
end
```

# Where the data lives
- `store = nothing`: **in the cookie.** The cookie holds the data and its
  expiry time, signed with `secret` (HMAC-SHA256, see [`Facil.sign`](@ref)).
  The client can read it but not change it. Nothing is kept on the server,
  so it works across processes and restarts; in exchange the data must fit
  in 4096 bytes with the cookie's name (larger is an `ArgumentError`, hence
  a `500`), and a session cannot be revoked from the server: a copy of the
  cookie stays valid until it expires.
- `store = `[`MemoryStore`](@ref)`()` or another [`SessionStore`](@ref):
  **on the server.** The cookie holds a random, signed session id, the data
  stays in the store, and deleting it there ends the session at once.

# Keywords
- `secret`: at least 32 bytes, kept out of the source code;
  [`Facil.random_secret`](@ref) makes one. Give a vector, newest first, to
  rotate: the first signs, all are accepted.
- `cookie = "session"`: the cookie's name. A `__Host-` or `__Secure-` name
  needs `secure = true`.
- `max_age = 86400`: seconds (or a `Dates.Period`) a session lasts after it
  was last written. It is the cookie's `Max-Age`, the store's time to live
  and, for a cookie session, the expiry inside the signed value.
- `rolling = false`: with `true`, every request that reads the session
  renews it, so it lasts `max_age` from the last visit rather than the last
  change, at the price of a `set-cookie` (and a store write) on each of them.
- `path = "/"`, `domain = nothing`, `http_only = true`, `same_site = :lax`:
  the cookie's attributes, as in [`set_cookie!`](@ref). The defaults keep it
  from scripts and from cross-site subrequests and form posts.
- `secure = :auto`: `Secure` is set when the request arrived over this
  server's TLS. Pass `true` when TLS ends at a proxy in front, which Facil
  cannot see; `false` never sets it.

# What is saved, and when
After the handler returns a [`Response`](@ref) (a `String` result is turned
into one), a session that was changed is saved and its cookie is set. A
session that was not asked for, or read but not changed, costs no
`set-cookie`; an empty new session is never saved. Emptying a session
(`empty!`) removes it from the store and expires the cookie. When the
handler throws, nothing is saved. Two requests of one session that overlap
both start from the saved data, and the one that finishes last wins.

# Throws
`ArgumentError` for a short `secret`, an invalid cookie name or attribute,
or a `max_age` under one second.

# Examples
```jldoctest
julia> app = Router();

julia> use!(app, sessions("0123456789abcdef0123456789abcdef"));

julia> route!(app, "GET", "/visits") do req
           s = session(req)
           s["n"] = string(parse(Int, get(s, "n", "0")) + 1)
           "visit " * s["n"]
       end;

julia> res = Facil.test_response(app, "GET", "/visits");

julia> body(res), occursin(r"^session=[\\w.-]+; Path=/; Max-Age=86400; HttpOnly; SameSite=Lax\$", String(headers(res)["set-cookie"]))
("visit 1", true)

julia> cookie = first(split(String(headers(res)["set-cookie"]), ';'));

julia> body(Facil.test_response(app, "GET", "/visits"; headers = ["cookie" => cookie]))
"visit 2"
```

See also the [sessions guide](@ref sessions-guide).
"""
function sessions(secret; store::Union{Nothing,SessionStore} = nothing, cookie::AbstractString = "session",
                  max_age::Union{Integer,Dates.Period} = 86400, path::AbstractString = "/",
                  domain::Union{Nothing,AbstractString} = nothing, secure::Union{Bool,Symbol} = :auto,
                  http_only::Bool = true, same_site::Union{Nothing,Symbol} = :lax, rolling::Bool = false)
    keys = _signing_keys(secret)
    age = max_age isa Integer ? Int(max_age) : Int(Dates.value(Dates.Second(max_age)))
    age >= 1 || throw(ArgumentError("max_age must be at least one second, got $max_age"))
    secure isa Bool || secure === :auto || throw(ArgumentError("secure must be true, false or :auto, got $(repr(secure))"))
    name = String(cookie)
    (startswith(name, "__Host-") || startswith(name, "__Secure-")) && secure !== true &&
        throw(ArgumentError("a session cookie named $name requires secure = true"))
    same_site === :none && secure !== true && throw(ArgumentError("same_site = :none requires secure = true"))
    cfg = SessionConfig(keys, store, name, age, String(path), domain === nothing ? nothing : String(domain),
                        secure, http_only, same_site, rolling)
    set_cookie!(Response(StatusCodes.OK, ""), name, "x"; path = cfg.path, domain = cfg.domain, max_age = age,
                secure = secure === true, http_only, same_site)
    function (next)
        function (req::Request)
            s = Session(cfg, req, nothing, nothing, Dict{String,String}(), false, false, false)
            insert!(extensions(req), s)
            res = next(req)
            res isa AbstractString && (res = Response(StatusCodes.OK, String(res)))
            res isa Response && _commit!(s, res)
            res
        end
    end
end

const CSRF_KEY = "_csrf"

"""
    csrf_token(req::Request) -> String

The CSRF token of this request's [`Session`](@ref), made on first use and
kept in the session under `"_csrf"`. Put it in every form as a hidden field,
or give it to your scripts to send back in a header; [`csrf`](@ref) checks
it.

```julia
route!(app, "GET", "/transfer") do req
    html = \"\"\"<form method="post"><input type="hidden" name="_csrf" value="\$(csrf_token(req))">...</form>\"\"\"
    Response(StatusCodes.OK, html; headers = [header.CONTENT_TYPE => "text/html; charset=utf-8"])
end
```

The token is 32 characters of base64url, safe to write into HTML as it is.
It stays the same for the life of the session; `empty!(session(req))`
drops it with the rest.

# Throws
`ArgumentError` when the request did not pass through [`sessions`](@ref).

# Examples
```jldoctest
julia> app = sessions("0123456789abcdef0123456789abcdef")(req -> csrf_token(req) * " " * csrf_token(req));

julia> a, b = split(body(app(Facil.test_request("GET", "/"))));

julia> a == b, length(a)
(true, 32)
```
"""
function csrf_token(req::Request)
    s = session(req)
    t = get(s, CSRF_KEY, nothing)
    t === nothing || return t
    t = _session_id()
    s[CSRF_KEY] = t
    t
end

"""
    csrf(; header = "x-csrf-token", field = "_csrf")

Middleware (for [`use!`](@ref), after [`sessions`](@ref)) that refuses
requests which change state unless they carry the session's
[`csrf_token`](@ref): a defence against cross-site request forgery, where
another site makes the visitor's browser send a request with their cookies.

`GET`, `HEAD`, `OPTIONS` and `TRACE` requests pass unchecked, so they must
not change anything. Any other request passes when the token is

- in the request header `header`, or
- in the field `field` of an `application/x-www-form-urlencoded` body.

Otherwise the answer is `403` and the handler is not called. Tokens are
compared in constant time.

A `multipart/form-data` body is not read here. Send the token of such a
form in the header, or leave the route outside this middleware and check
the field yourself:
`Facil.secure_compare(get(form, "_csrf", ""), csrf_token(req))`. The same
holds for a streamed request body, which is not in `body(req)`.

# Examples
```jldoctest
julia> app = Router();

julia> use!(app, sessions("0123456789abcdef0123456789abcdef"));

julia> use!(app, csrf());

julia> route!(app, "GET", "/form", csrf_token);

julia> route!(app, "POST", "/transfer", req -> "sent");

julia> res = Facil.test_response(app, "GET", "/form");

julia> token, cookie = body(res), first(split(String(headers(res)["set-cookie"]), ';'));

julia> status(Facil.test_response(app, "POST", "/transfer"; headers = ["cookie" => cookie]))
StatusCodes.FORBIDDEN

julia> body(Facil.test_response(app, "POST", "/transfer"; headers = ["cookie" => cookie, "x-csrf-token" => token]))
"sent"
```
"""
function csrf(; header::AbstractString = "x-csrf-token", field::AbstractString = CSRF_KEY)
    hname = HeaderName(lowercase(String(header)))
    fname = String(field)
    function (next)
        function (req::Request)
            m = method(req)
            (m == Methods.GET || m == Methods.HEAD || m == Methods.OPTIONS || m == Methods.TRACE) && return next(req)
            expected = get(session(req), CSRF_KEY, nothing)
            sent = get(headers(req), hname, nothing)
            token = sent === nothing ? _csrf_field(req, fname) : as_str(sent)
            (expected !== nothing && token !== nothing && secure_compare(token, expected)) ||
                return Response(StatusCodes.FORBIDDEN, "Forbidden: missing or wrong CSRF token")
            next(req)
        end
    end
end

function _csrf_field(req::Request, field::String)
    ct = get(headers(req), HTTPTypes.header.CONTENT_TYPE, nothing)
    ct === nothing && return nothing
    _media_type(as_str(ct))[1] == "application/x-www-form-urlencoded" || return nothing
    b = body(req)
    b isa AbstractString || return nothing
    for (k, v) in parse_form(b)
        k == field && return v
    end
    nothing
end
