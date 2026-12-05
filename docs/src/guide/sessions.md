# [Sessions and signed cookies](@id sessions-guide)

This page shows how to remember a visitor from one request to the next:
signed cookies for a single value, sessions for per-visitor data, where a
session's data can live, logging in and out, and protecting forms against
cross-site request forgery.

| You want | Call |
|---|---|
| a cookie the client cannot change | [`set_signed_cookie!`](@ref)`(res, name, value, secret)`, [`signed_cookie`](@ref)`(req, name, secret)` |
| per-visitor data | [`use!`](@ref)`(app, `[`sessions`](@ref)`(secret))`, then [`session`](@ref)`(req)` |
| the data on the server | `sessions(secret; store = `[`MemoryStore`](@ref)`())` |
| a new session id at login | [`regenerate!`](@ref)`(session(req))` |
| log out | `empty!(session(req))` |
| CSRF protection | `use!(app, `[`csrf`](@ref)`())`, [`csrf_token`](@ref)`(req)` in forms |
| a secret | [`Facil.random_secret`](@ref)`()`, once, kept outside the code |

## The secret

Everything on this page rests on one secret: a string of at least 32 bytes
that only your servers know. Whoever has it can forge any cookie and any
session.

```sh
$ julia -e 'using Facil; println(Facil.random_secret())'
3bZ0lHk7m... (64 characters)
```

Make one, keep it in an environment variable or a secret store, and read it
when the server starts: `ENV["SESSION_SECRET"]`. Do not write it in the
source, and do not generate a new one at each start, which would log every
visitor out with every restart (the example below does that only so that it
runs as it is).

To **rotate** a secret, pass a vector with the new one first:
`sessions([new, old])`. The first signs; cookies signed with any of them are
accepted. Remove the old one when its cookies have expired.

## Signed cookies

A cookie is client input: anyone can send `uid=1`. A signed cookie carries an
HMAC-SHA256 signature of its value, made with your secret, so the server can
tell a value it issued from one somebody made up:

```@example sessions
using Facil

secret = "0123456789abcdef0123456789abcdef"   # from ENV in a real server

res = set_signed_cookie!(Response(StatusCodes.OK, ""), "uid", "7", secret; path = "/", http_only = true, max_age = 3600)
String(headers(res)["set-cookie"])
```

```@example sessions
honest = Request(; headers = ["cookie" => "uid=Nw.F3Fj4lnCL-ggoKfP8iooYuUufzXeCc67bRk9K_Z-NCs"])
forged = Request(; headers = ["cookie" => "uid=MQ.F3Fj4lnCL-ggoKfP8iooYuUufzXeCc67bRk9K_Z-NCs"])
signed_cookie(honest, "uid", secret), signed_cookie(forged, "uid", secret)
```

- The value is **signed, not encrypted**. The part before the dot is the
  value in base64url, which anyone can decode. Do not put secrets in it.
- The signature covers the cookie's name, so a value signed for one cookie
  is not accepted in another.
- Any string or bytes can be the value; no escaping is needed.
- A signed cookie stays valid for as long as its secret is accepted, even
  after the browser should have dropped it. For something that must end at a
  known time, put the time in the value and check it, or use a session,
  which does.

[`Facil.sign`](@ref) and [`Facil.unsign`](@ref) are the same mechanism for
values that travel some other way, such as a link in an e-mail; their `salt`
keeps values signed for one purpose from being accepted for another.

## Sessions

[`sessions`](@ref)`(secret)` is middleware. Behind it, every handler can ask
for [`session`](@ref)`(req)`, a dictionary of strings that is still there on
the visitor's next request:

```@example sessions
app = Router()
use!(app, sessions(secret))

route!(app, "GET", "/visits") do req
    s = session(req)
    s["visits"] = string(parse(Int, get(s, "visits", "0")) + 1)
    "visit number " * s["visits"]
end

first_visit = Facil.test_response(app, "GET", "/visits")
cookie = first(split(String(headers(first_visit)["set-cookie"]), ';'))
second_visit = Facil.test_response(app, "GET", "/visits"; headers = ["cookie" => cookie])
body(first_visit), body(second_visit)
```

The cookie that carries it is set with safe attributes by default:

```@example sessions
replace(String(headers(first_visit)["set-cookie"]), r"=[^;]+" => "=..."; count = 1)
```

| Attribute | Default | Why |
|---|---|---|
| `HttpOnly` | on | scripts on the page cannot read the cookie |
| `SameSite` | `Lax` | not sent with requests other sites make, except top-level navigation |
| `Secure` | when the request came over this server's TLS | never sent over plain HTTP; **pass `secure = true` when TLS ends at a proxy**, which Facil cannot see |
| `Path` | `/` | the whole site |
| `Max-Age` | 86400 (one day) | `max_age` seconds after the last change the session ends |

What to know about a [`Session`](@ref):

- **Keys and values are strings.** `s["n"] = string(n)`, `parse(Int, s["n"])`.
  `get`, `haskey`, `delete!`, `pop!`, `empty!`, `length` and iteration work
  as on a `Dict`.
- **It is loaded on first use.** A handler that never calls `session(req)`
  costs nothing: no signature check, no store lookup.
- **It is saved only when changed**, after the handler has returned. A
  request that only reads sends no `set-cookie`. A visitor who never gets
  anything put in their session never gets a cookie.
- **`rolling = true`** renews the session on every request that reads it, so
  it ends `max_age` after the last visit rather than after the last change.
- **Changes made after the handler returned are lost**, for instance inside
  the function of a [`stream`](@ref) or [`sse`](@ref) response: the headers
  have been sent. Change the session first.
- Two requests of one visitor that overlap each load the session, and the
  one that finishes last overwrites the other's changes.

## Where the data lives

| | Cookie session (default) | Store session |
|---|---|---|
| Set up | `sessions(secret)` | `sessions(secret; store = MemoryStore())` |
| The cookie holds | the data and its expiry, signed | a random id, signed |
| The client can read the data | yes | no |
| Size | 4096 bytes with the cookie's name, sent with every request | whatever the store takes |
| Server memory | none | one entry per session |
| Several servers, restarts | work as they are | need a store all servers reach |
| End a session from the server | not possible before it expires | delete it from the store |
| After logout | a copy of the old cookie still works until it expires | the id is gone |

Cookie sessions are the least to run and are right for a user name and a few
preferences. Choose a store when a session must end the moment the user logs
out or is banned, when the data is large, or when the client should not see
it. A cookie session that grows past the limit is an error (a `500`), not a
silent loss.

[`MemoryStore`](@ref) keeps sessions in the process. It holds at most
`max_entries` (100,000 by default) and drops the least recently used session
beyond that, so a flood of new sessions cannot exhaust memory; expired
sessions are dropped as they are found. Its sessions do not survive a
restart and are not shared between processes.

### A store of your own

A store is a subtype of [`SessionStore`](@ref) with three methods. This one
keeps sessions in files, one per session:

```@example sessions
struct FileStore <: SessionStore
    dir::String
end

file(s::FileStore, id) = joinpath(s.dir, id)   # an id is 32 characters of A-Z a-z 0-9 - _

function Facil.load_session(s::FileStore, id::String)
    isfile(file(s, id)) || return nothing
    lines = readlines(file(s, id))
    parse(Float64, lines[1]) > time() || return nothing
    Dict(parse_query(lines[2]))
end

function Facil.save_session!(s::FileStore, id::String, data::Dict{String,String}, ttl::Int)
    pairs = join((percent_encode(k) * "=" * percent_encode(v) for (k, v) in data), "&")
    write(file(s, id), string(time() + ttl, "\n", pairs, "\n"))
    nothing
end

Facil.delete_session!(s::FileStore, id::String) = (rm(file(s, id); force = true); nothing)

app = Router()
use!(app, sessions(secret; store = FileStore(mktempdir())))
route!(app, "GET", "/visits") do req
    s = session(req)
    s["visits"] = string(parse(Int, get(s, "visits", "0")) + 1)
end

res = Facil.test_response(app, "GET", "/visits")
cookie = first(split(String(headers(res)["set-cookie"]), ';'))
body(Facil.test_response(app, "GET", "/visits"; headers = ["cookie" => cookie]))
```

The methods are called on the threads that run handlers, several at a time,
so a store must be safe for that, and what blocks in a store blocks the
handler: use task handlers (the default), not `inline = true`, with a store
that does I/O. The id comes from a signed cookie, so a store is only ever
asked about ids this server issued. An expired session is the store's to
remove: return `nothing` for it, and clean up in `save_session!` or on a
[timer](timers.md).

## Logging in and out

```@eval
Main.example("sessions_login.jl")
```

```sh
$ curl -c jar.txt http://127.0.0.1:8080/login
<form method="post" action="/login">
  <input name="user"> <input name="password" type="password">
  <input type="hidden" name="_csrf" value="kJ8pY2wqk0Zb3Tz5aV1cN7dR4eXg6hUs">
  <button>Log in</button>
</form>
$ curl -b jar.txt -c jar.txt -d 'user=ada&password=lovelace-1815&_csrf=kJ8pY2wqk0Zb3Tz5aV1cN7dR4eXg6hUs' http://127.0.0.1:8080/login
$ curl -b jar.txt http://127.0.0.1:8080/
hello ada
```

- **[`regenerate!`](@ref) at login.** It gives the session a new id and
  drops the old one. Without it, somebody who managed to plant a session id
  in the victim's browser before the login would share the logged-in session
  afterwards (session fixation). Call it whenever what the session is
  allowed to do changes.
- **`empty!(session(req))` at logout.** The session is removed from the
  store and its cookie expired.
- **Compare passwords and tokens with
  [`Facil.secure_compare`](@ref)**, which takes the same time whether the
  first or the last character differs. Better still, store password hashes
  made for the purpose (bcrypt, scrypt, Argon2) and compare those.
- A session says who the visitor is. What they may do is a check of your
  own in each route, or in middleware on a [`group!`](@ref):
  `get(session(req), "user", nothing) === nothing && return Response(StatusCodes.UNAUTHORIZED)`.

## CSRF protection

A browser sends your site's cookies with a request to your site, also when
another site's page caused it. A form on `evil.example` that posts to
`/transfer` on your site arrives with the visitor's session: cross-site
request forgery. `SameSite=Lax`, the default here, already keeps the cookie
out of cross-site form posts in current browsers. A token is the defence
that does not depend on the browser:

1. [`csrf_token`](@ref)`(req)` gives the session's token: 32 random
   characters that the other site cannot read.
2. Every form includes it in a hidden field `_csrf`; scripts send it in the
   `x-csrf-token` header.
3. The [`csrf`](@ref) middleware refuses with `403` any `POST`, `PUT`,
   `PATCH` or `DELETE` (any method other than `GET`, `HEAD`, `OPTIONS` and
   `TRACE`) that does not carry it.

Add `csrf()` after `sessions(...)`, as the example above does. Then:

- **`GET` must not change anything**, since it is never checked.
- The field is found in `application/x-www-form-urlencoded` bodies. For a
  `multipart/form-data` form (a file upload) send the token in the header
  from a script, or keep that route out of the middleware and compare the
  field yourself once you have parsed the form:
  `Facil.secure_compare(get(form, "_csrf", ""), csrf_token(req))`.
- An API that authenticates with an `authorization` header rather than a
  cookie needs no CSRF protection: a browser does not add that header by
  itself. Put the middleware on the [`group!`](@ref) of routes that use the
  session.
- The token lives as long as the session and changes when the session is
  emptied.

## Coming from other libraries

| Elsewhere | Facil |
|---|---|
| cookie-parser `cookieParser(secret)`, `res.cookie(name, v, {signed: true})`, `req.signedCookies` | [`set_signed_cookie!`](@ref)`(res, name, v, secret)`, [`signed_cookie`](@ref)`(req, name, secret)` |
| express-session `session({secret, cookie: {maxAge}})`, `req.session.user = u` | `sessions(secret; store = MemoryStore(), max_age)`, `session(req)["user"] = u` |
| express-session `store: new RedisStore(...)` | a [`SessionStore`](@ref) subtype |
| express-session `secret: [new, old]` | `sessions([new, old])` |
| express-session `rolling`, `saveUninitialized: false`, `resave: false` | `rolling`; the other two are how Facil always behaves |
| `req.session.regenerate(cb)`, `req.session.destroy(cb)` | [`regenerate!`](@ref)`(session(req))`, `empty!(session(req))` |
| cookie-session | `sessions(secret)` without a store |
| csurf `csrfProtection`, `req.csrfToken()` | [`csrf`](@ref)`()`, [`csrf_token`](@ref)`(req)` |
| `crypto.timingSafeEqual(a, b)` | [`Facil.secure_compare`](@ref)`(a, b)` |

express-session's default cookie has no `SameSite` and no `Secure`; Facil's
has `SameSite=Lax` and adds `Secure` under TLS. Signed values are not
compatible between the two: sessions do not carry over from an Express app.
