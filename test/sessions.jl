# Signed values and cookies, sessions (cookie and store backed), MemoryStore,
# CSRF tokens; alone, with curl's cookie jar and over TLS.
module SessionTests

using Facil, Test, Dates, SHA

const F = Facil
const SECRET = "0123456789abcdef0123456789abcdef"
const OTHER = "fedcba9876543210fedcba9876543210"
const CERTS = joinpath(@__DIR__, "certs")

curl(args...) = read(ignorestatus(`curl -s --max-time 30 $(collect(args))`), String)
sc(res) = String.(get_all(headers(res), "set-cookie"))
pair(res) = String(first(split(only(sc(res)), ';')))
call(app, method, target, body = ""; cookie = nothing, headers = Pair{String,String}[]) =
    F.test_response(app, method, target, body; headers = cookie === nothing ? headers : vcat(headers, ["cookie" => cookie]))

function counter_app(mw)
    app = Router()
    use!(app, mw)
    route!(app, "GET", "/n") do req
        s = session(req)
        s["n"] = string(parse(Int, get(s, "n", "0")) + 1)
        s["n"]
    end
    route!(app, "GET", "/peek", req -> get(session(req), "n", "none"))
    route!(app, "GET", "/static", req -> "static")
    route!(app, "POST", "/logout", req -> (empty!(session(req)); "bye"))
    route!(app, "POST", "/login", req -> (regenerate!(session(req))["user"] = "ada"; "in"))
    route!(app, "GET", "/id", req -> something(session(req).id, "none"))
    route!(app, "GET", "/boom", req -> (session(req)["n"] = "99"; error("boom")))
    app
end

struct CountingStore <: SessionStore
    inner::MemoryStore
    calls::Vector{Symbol}
end
F.load_session(s::CountingStore, id::String) = (push!(s.calls, :load); F.load_session(s.inner, id))
F.save_session!(s::CountingStore, id::String, data::Dict{String,String}, ttl::Int) =
    (push!(s.calls, :save); F.save_session!(s.inner, id, data, ttl))
F.delete_session!(s::CountingStore, id::String) = (push!(s.calls, :delete); F.delete_session!(s.inner, id))

@testset "sessions" begin
    @testset "base64url" begin
        for (raw, enc) in ("" => "", "f" => "Zg", "fo" => "Zm8", "foo" => "Zm9v", "foob" => "Zm9vYg", "fooba" => "Zm9vYmE",
                           "foobar" => "Zm9vYmFy", "\xfb\xff\xfe" => "-__-", "\0" => "AA")
            @test F._b64url(Vector{UInt8}(codeunits(raw))) == enc
            @test F._b64url_decode(enc) == codeunits(raw)
        end
        for n in 0:70
            b = rand(UInt8, n)
            @test F._b64url_decode(F._b64url(b)) == b
        end
        for bad in ("Z", "Zg==", "Zm8=", "Zh", "Zm9", "Zm 8", "Zm+v", "Zm/v", "Zg\n", "ZgAAA", "é")
            @test F._b64url_decode(bad) === nothing
        end
    end

    @testset "sign and unsign" begin
        t = F.sign("user=7", SECRET)
        @test t == "dXNlcj03." * F._b64url(SHA.hmac_sha256(Vector{UInt8}(SECRET), "dXNlcj03."))
        @test occursin(r"^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]{43}$", t)
        @test F.unsign(t, SECRET) == "user=7"
        @test F.unsign(F.sign("", SECRET), SECRET) == ""
        bin = String(UInt8[0x00, 0xff, 0x0a, 0x3b])
        @test F.unsign(F.sign(bin, SECRET), SECRET) == bin
        @test F.unsign(F.sign(UInt8[1, 2, 3], SECRET), SECRET) == "\x01\x02\x03"
        @test F.sign("a", Vector{UInt8}(SECRET)) == F.sign("a", SECRET) == F.sign("a", (SECRET, OTHER)) == F.sign("a", [SECRET])
        @test F.sign("a", SECRET) != F.sign("a", OTHER) != F.sign("a", SECRET; salt = "x")
        @test F.unsign(t, OTHER) === nothing
        @test F.unsign(t, [OTHER, SECRET]) == "user=7" && F.unsign(t, (SECRET, OTHER)) == "user=7"
        @test F.unsign(F.sign("v", SECRET; salt = "a"), SECRET; salt = "a") == "v"
        @test F.unsign(F.sign("v", SECRET; salt = "a"), SECRET; salt = "b") === nothing
        @test F.unsign(F.sign("v", SECRET; salt = "a"), SECRET) === nothing
        # Every single-character change of a token is refused.
        for i in 1:lastindex(t), c in ('A', 'B', '.', '-', '=')
            t[i] == c && continue
            @test F.unsign(t[1:i-1] * c * t[i+1:end], SECRET) === nothing
        end
        payload, mac = split(t, '.')
        for bad in ("", ".", "nodot", payload, payload * ".", "." * mac, t * "A", t[1:end-1], "x" * t, payload * "." * mac * "." * mac,
                    payload * "=." * mac, "dXNlcj03AA." * mac, t * "\n")
            @test F.unsign(bad, SECRET) === nothing
        end
        # A payload moved to another salt, or an unsigned payload of the same text, does not verify.
        @test F.unsign(F._b64url(codeunits("admin")) * "." * mac, SECRET) === nothing
        for bad in ("", "short", "a"^31, UInt8[], String[], (), ["a"^32, "short"], 42, [42])
            @test_throws ArgumentError F.sign("v", bad)
            @test_throws ArgumentError F.unsign(t, bad)
        end
        @test F.sign("v", "a"^32) isa String
        @test !occursin("0123", sprint(show, F._signing_keys(SECRET)))
    end

    @testset "secure_compare and random_secret" begin
        @test F.secure_compare("abc", "abc") && F.secure_compare("", "") && F.secure_compare(b"abc", "abc")
        @test F.secure_compare(UInt8[1, 2], UInt8[1, 2]) && F.secure_compare(SubString("xabc", 2), "abc")
        @test !F.secure_compare("abc", "abd") && !F.secure_compare("abc", "ab") && !F.secure_compare("", "a")
        @test !F.secure_compare("abc", "Abc") && !F.secure_compare(UInt8[1, 2], UInt8[1, 3])
        @test F.secure_compare("café", "café") && !F.secure_compare("café", "café")
        s = F.random_secret()
        @test length(s) == 64 && occursin(r"^[A-Za-z0-9_-]+$", s) && s != F.random_secret()
        @test length(F.random_secret(32)) == 43
        @test F.unsign(F.sign("v", s), s) == "v"
    end

    @testset "signed cookies" begin
        res = set_signed_cookie!(Response(StatusCodes.OK, ""), "uid", "7; admin=\"yes\" é", SECRET; path = "/", http_only = true, max_age = 60)
        c = only(sc(res))
        @test occursin(r"^uid=[A-Za-z0-9_-]+\.[A-Za-z0-9_-]{43}; Path=/; Max-Age=60; HttpOnly$", c)
        cookie = String(first(split(c, ';')))
        req(c...) = Request(; headers = ["cookie" => x for x in c])
        @test signed_cookie(req(cookie), "uid", SECRET) == "7; admin=\"yes\" é"
        @test signed_cookie(req("a=1; " * cookie * "; b=2"), "uid", SECRET) == "7; admin=\"yes\" é"
        @test signed_cookie(req(cookie), "uid", [OTHER, SECRET]) == "7; admin=\"yes\" é"
        @test signed_cookie(req(cookie), "uid", OTHER) === nothing
        @test signed_cookie(req(cookie), "other", SECRET) === nothing
        @test signed_cookie(req(cookie), "other", SECRET; default = "d") == "d"
        @test signed_cookie(Request(; uri = "/"), "uid", SECRET) === nothing
        # The value is bound to the cookie's name.
        @test signed_cookie(req(replace(cookie, "uid=" => "role=")), "role", SECRET) === nothing
        # A forged cookie of the same name does not hide the real one.
        @test signed_cookie(req("uid=forged.sig; " * cookie), "uid", SECRET) == "7; admin=\"yes\" é"
        @test signed_cookie(req("uid=forged", cookie), "uid", SECRET) == "7; admin=\"yes\" é"
        @test signed_cookie(req("uid=\"" * cookie[5:end] * "\""), "uid", SECRET) == "7; admin=\"yes\" é"
        @test signed_cookie(req("uid=7"), "uid", SECRET) === nothing
        @test_throws ArgumentError set_signed_cookie!(Response(StatusCodes.OK, ""), "uid", "7", "short")
        @test_throws ArgumentError set_signed_cookie!(Response(StatusCodes.OK, ""), "bad name", "7", SECRET)
        @test_throws ArgumentError signed_cookie(req(cookie), "uid", "short")
        @test cookies(req(cookie))["uid"] == cookie[5:end]
    end

    @testset "MemoryStore" begin
        st = MemoryStore(max_entries = 3)
        @test length(st) == 0 && F.load_session(st, "a") === nothing
        d = Dict("k" => "v")
        F.save_session!(st, "a", d, 60)
        d["k"] = "changed"
        got = F.load_session(st, "a")
        @test got == Dict("k" => "v")
        got["k"] = "mine"
        @test F.load_session(st, "a") == Dict("k" => "v")
        F.save_session!(st, "a", Dict("k" => "2"), 60)
        @test length(st) == 1 && F.load_session(st, "a") == Dict("k" => "2")
        F.save_session!(st, "b", Dict("k" => "b"), 60)
        F.save_session!(st, "c", Dict("k" => "c"), 60)
        F.load_session(st, "a")
        F.save_session!(st, "d", Dict("k" => "d"), 60)
        @test length(st) == 3 && F.load_session(st, "b") === nothing
        @test all(id -> F.load_session(st, id) !== nothing, ("a", "c", "d"))
        F.delete_session!(st, "c")
        F.delete_session!(st, "nope")
        @test length(st) == 2 && F.load_session(st, "c") === nothing
        @test sprint(show, st) == "MemoryStore(2 of 3 sessions)"
        @test empty!(st) === st && length(st) == 0 && F.load_session(st, "a") === nothing
        F.save_session!(st, "x", Dict("k" => "x"), 60)
        @test F.load_session(st, "x") == Dict("k" => "x")
        @test_throws ArgumentError MemoryStore(max_entries = 0)

        st = MemoryStore()
        F.save_session!(st, "gone", Dict("k" => "1"), 0)
        F.save_session!(st, "soon", Dict("k" => "1"), 1)
        F.save_session!(st, "kept", Dict("k" => "1"), 60)
        @test F.load_session(st, "gone") === nothing && length(st) == 2
        sleep(1.1)
        F.save_session!(st, "new", Dict("k" => "1"), 60)
        @test length(st) == 2 && F.load_session(st, "soon") === nothing && F.load_session(st, "kept") !== nothing

        # Many threads, one small store: the list and the table stay in step.
        st = MemoryStore(max_entries = 50)
        @sync for t in 1:8
            Threads.@spawn for i in 1:2000
                id = string((t * i) % 200)
                r = i % 4
                r == 0 ? F.delete_session!(st, id) : r == 1 ? F.load_session(st, id) : F.save_session!(st, id, Dict("t" => string(t)), 60)
            end
        end
        @test length(st) <= 50
        n, e = 0, st.head
        while e !== nothing
            n += 1
            @test st.entries[e.id] === e
            @test e.next === nothing ? st.tail === e : e.next.prev === e
            e = e.next
        end
        @test n == length(st)
    end

    @testset "cookie sessions" begin
        app = counter_app(sessions(SECRET))
        @test isempty(sc(call(app, "GET", "/static")))
        @test isempty(sc(call(app, "GET", "/peek"))) && body(call(app, "GET", "/peek")) == "none"
        @test body(call(app, "GET", "/id")) == "none"
        res = call(app, "GET", "/n")
        @test body(res) == "1"
        @test occursin(r"^session=[A-Za-z0-9_-]+\.[A-Za-z0-9_-]{43}; Path=/; Max-Age=86400; HttpOnly; SameSite=Lax$", only(sc(res)))
        c1 = pair(res)
        payload = F.unsign(c1[9:end], SECRET; salt = "session")
        @test occursin(r"^\d+\|n=1$", payload) && abs(parse(Int, first(split(payload, '|'))) - time() - 86400) < 5
        res = call(app, "GET", "/n"; cookie = c1)
        @test body(res) == "2"
        c2 = pair(res)
        @test body(call(app, "GET", "/peek"; cookie = c2)) == "2" && isempty(sc(call(app, "GET", "/peek"; cookie = c2)))
        @test isempty(sc(call(app, "GET", "/static"; cookie = c2)))
        # The old cookie is still a valid session: cookie sessions cannot be revoked.
        @test body(call(app, "GET", "/peek"; cookie = c1)) == "1"
        # Tampered, foreign and unsigned cookies give an empty session and are cleared.
        for bad in ("session=" * c2[9:end-1] * (c2[end] == 'A' ? "B" : "A"), "session=garbage", "session=",
                    "session=" * F.sign("9999999999|n=50", OTHER; salt = "session"), "session=" * F.sign("9999999999|n=50", SECRET),
                    "session=" * F.sign("n=50", SECRET; salt = "session"), "session=" * F.sign("x|n=50", SECRET; salt = "session"),
                    "session=" * F.sign("$(floor(Int, time()) - 1)|n=50", SECRET; salt = "session"))
            res = call(app, "GET", "/peek"; cookie = bad)
            @test body(res) == "none"
            @test only(sc(res)) == "session=; Path=/; Max-Age=0; Expires=Thu, 01 Jan 1970 00:00:00 GMT; HttpOnly; SameSite=Lax"
            @test body(call(app, "GET", "/n"; cookie = bad)) == "1"
        end
        @test body(call(app, "GET", "/peek"; cookie = "session=bad; " * c2)) == "2"
        res = call(app, "POST", "/logout"; cookie = c2)
        @test body(res) == "bye" && startswith(only(sc(res)), "session=; Path=/; Max-Age=0")
        @test isempty(sc(call(app, "POST", "/logout")))
        res = call(app, "POST", "/login"; cookie = c2)
        @test pair(res) != c2 && body(call(app, "GET", "/peek"; cookie = pair(res))) == "2"
        @test_throws ErrorException call(app, "GET", "/boom"; cookie = c2)

        # Any strings survive the cookie.
        app = Router()
        use!(app, sessions(SECRET))
        odd = ["" => "empty key", "k&=|;%+ é" => "v&=|;%+ é\r\n\0", "bin" => String(UInt8[0xff, 0x00, 0x80]), "e" => ""]
        route!(app, "POST", "/set", req -> (s = session(req); foreach(p -> s[p.first] = p.second, odd); "ok"))
        route!(app, "GET", "/get", req -> string(sort(collect(session(req))) == sort(odd)))
        @test body(call(app, "GET", "/get"; cookie = pair(call(app, "POST", "/set")))) == "true"

        # Too much for a cookie is an error, not a silently dropped session.
        app = Router()
        use!(app, sessions(SECRET))
        route!(app, "POST", "/big/:n", req -> (session(req)["blob"] = "x"^parse(Int, route_param(req, "n")); "ok"))
        @test sizeof(pair(call(app, "POST", "/big/2900"))) <= 4096
        @test_throws ArgumentError call(app, "POST", "/big/3100")
    end

    @testset "expiry and rolling" begin
        app = counter_app(sessions(SECRET; max_age = 3))
        c = pair(call(app, "GET", "/n"))
        @test body(call(app, "GET", "/peek"; cookie = c)) == "1"
        sleep(4.1)
        @test body(call(app, "GET", "/peek"; cookie = c)) == "none"

        app = counter_app(sessions(SECRET; max_age = Minute(5), rolling = true))
        res = call(app, "GET", "/n")
        @test occursin("Max-Age=300", only(sc(res)))
        @test length(sc(call(app, "GET", "/peek"; cookie = pair(res)))) == 1
        @test isempty(sc(call(app, "GET", "/static"; cookie = pair(res))))
        @test isempty(sc(call(app, "GET", "/peek")))

        store = MemoryStore()
        app = counter_app(sessions(SECRET; store, max_age = 3))
        c = pair(call(app, "GET", "/n"))
        @test body(call(app, "GET", "/peek"; cookie = c)) == "1"
        sleep(3.2)
        res = call(app, "GET", "/peek"; cookie = c)
        @test body(res) == "none" && startswith(only(sc(res)), "session=; ")
    end

    @testset "store sessions" begin
        store = CountingStore(MemoryStore(), Symbol[])
        app = counter_app(sessions(SECRET; store, cookie = "sid"))
        @test isempty(sc(call(app, "GET", "/static"))) && isempty(sc(call(app, "GET", "/peek"))) && isempty(store.calls)
        res = call(app, "GET", "/n")
        c1 = pair(res)
        id = F.unsign(c1[5:end], SECRET; salt = "sid")
        @test occursin(r"^[A-Za-z0-9_-]{32}$", id) && store.calls == [:save]
        @test F.load_session(store.inner, id) == Dict("n" => "1")
        @test body(call(app, "GET", "/id"; cookie = c1)) == id
        @test body(call(app, "GET", "/n"; cookie = c1)) == "2" && F.load_session(store.inner, id) == Dict("n" => "2")
        empty!(store.calls)
        @test isempty(sc(call(app, "GET", "/static"; cookie = c1))) && isempty(store.calls)
        @test isempty(sc(call(app, "GET", "/peek"; cookie = c1))) && store.calls == [:load]
        # Forged ids never reach the store.
        empty!(store.calls)
        for bad in ("sid=" * id, "sid=" * id * ".AAAA", "sid=" * F.sign(id, OTHER; salt = "sid"), "sid=" * F.sign(id, SECRET; salt = "session"))
            @test body(call(app, "GET", "/peek"; cookie = bad)) == "none"
        end
        @test isempty(store.calls)
        # A signed id the store does not know is an empty session.
        ghost = "sid=" * F.sign("A"^32, SECRET; salt = "sid")
        res = call(app, "GET", "/peek"; cookie = ghost)
        @test body(res) == "none" && startswith(only(sc(res)), "sid=; ")
        @test_throws ErrorException call(app, "GET", "/boom"; cookie = c1)
        @test F.load_session(store.inner, id) == Dict("n" => "2")

        # regenerate! moves the data to a new id and the old id stops working.
        res = call(app, "POST", "/login"; cookie = c1)
        c2 = pair(res)
        id2 = F.unsign(c2[5:end], SECRET; salt = "sid")
        @test id2 != id && F.load_session(store.inner, id) === nothing
        @test F.load_session(store.inner, id2) == Dict("n" => "2", "user" => "ada")
        @test body(call(app, "GET", "/peek"; cookie = c1)) == "none" && body(call(app, "GET", "/peek"; cookie = c2)) == "2"
        # A session that was never saved gets an id only when it is.
        res = call(app, "POST", "/login")
        @test length(F.unsign(pair(res)[5:end], SECRET; salt = "sid")) == 32

        # Logout removes the entry and the cookie.
        res = call(app, "POST", "/logout"; cookie = c2)
        @test startswith(only(sc(res)), "sid=; Path=/; Max-Age=0") && F.load_session(store.inner, id2) === nothing
        @test body(call(app, "GET", "/peek"; cookie = c2)) == "none"

        ids = Set(F.unsign(pair(call(app, "GET", "/n"))[5:end], SECRET; salt = "sid") for _ in 1:200)
        @test length(ids) == 200

        # Secret rotation: old cookies keep working, new ones use the new secret.
        store = MemoryStore()
        c = pair(call(counter_app(sessions(SECRET; store)), "GET", "/n"))
        rotated = counter_app(sessions([OTHER, SECRET]; store))
        res = call(rotated, "GET", "/n"; cookie = c)
        @test body(res) == "2" && F.unsign(pair(res)[9:end], OTHER; salt = "session") !== nothing
        @test body(call(counter_app(sessions(OTHER; store)), "GET", "/peek"; cookie = c)) == "none"
        @test body(call(counter_app(sessions(OTHER; store)), "GET", "/peek"; cookie = pair(res))) == "2"
    end

    @testset "Session as a dictionary" begin
        seen = Ref{Any}(nothing)
        app = Router()
        use!(app, sessions(SECRET))
        route!(app, "GET", "/", req -> (seen[] = session(req); "ok"))
        c = pair(call(counter_app(sessions(SECRET)), "GET", "/n"))
        call(app, "GET", "/"; cookie = c)
        s = seen[]
        @test s isa Session && s isa AbstractDict{String,String}
        @test length(s) == 1 && !isempty(s) && s["n"] == "1" && s[:n] == "1" && haskey(s, "n") && haskey(s, :n) && !haskey(s, "x")
        @test get(s, "x", nothing) === nothing && get(s, :n, "") == "1" && collect(s) == ["n" => "1"] && collect(keys(s)) == ["n"]
        @test_throws KeyError s["x"]
        @test_throws ArgumentError s["k"] = 1
        @test_throws ArgumentError s["k"] = nothing
        @test !s.modified
        s[:sym] = SubString("xvalue", 2)
        @test s["sym"] == "value" && s.modified && s["sym"] isa String
        s.modified = false
        delete!(s, "missing")
        @test pop!(s, "missing", 3) == 3 && !s.modified
        @test_throws KeyError pop!(s, "missing")
        @test pop!(s, "sym") == "value" && s.modified
        s.modified = false
        @test delete!(s, "n") === s && s.modified && isempty(s)
        s.modified = false
        @test empty!(s) === s && !s.modified
        s["a"] = "1"
        @test empty!(s) === s && isempty(s) && s.modified
        @test sprint(show, s) == "Session(0 keys)" && sprint(show, MIME"text/plain"(), s) == "Session(0 keys)"
        s["token"] = "hunter2"
        @test sprint(show, s) == "Session(1 key)" && !occursin("hunter2", repr(s)) && s.id === nothing
        @test_throws ArgumentError session(Request(; uri = "/"))
        @test_throws ArgumentError csrf_token(Request(; uri = "/"))
        @test_throws ArgumentError regenerate!(session(Request(; uri = "/")))
    end

    @testset "configuration" begin
        res = call(counter_app(sessions(SECRET; cookie = "__Host-sid", secure = true, same_site = :strict, max_age = Hour(2))), "GET", "/n")
        @test occursin(r"^__Host-sid=\S+; Path=/; Max-Age=7200; Secure; HttpOnly; SameSite=Strict$", only(sc(res)))
        res = call(counter_app(sessions(SECRET; path = "/app", domain = "example.com", http_only = false, same_site = nothing, secure = false)), "GET", "/n")
        @test occursin(r"^session=\S+; Path=/app; Domain=example.com; Max-Age=86400$", only(sc(res)))
        res = call(counter_app(sessions(SECRET; same_site = :none, secure = true)), "POST", "/logout"; cookie = "session=x")
        @test only(sc(res)) == "session=; Path=/; Max-Age=0; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Secure; HttpOnly; SameSite=None"
        for kw in ((; cookie = "bad name"), (; cookie = ""), (; cookie = "__Host-sid"), (; cookie = "__Secure-sid", secure = :auto),
                   (; cookie = "__Host-sid", secure = true, path = "/app"), (; same_site = :none), (; same_site = :bogus),
                   (; secure = :maybe), (; max_age = 0), (; max_age = -5), (; path = "/a;b"), (; domain = "a\nb"))
            @test_throws ArgumentError sessions(SECRET; kw...)
        end
        @test_throws ArgumentError sessions("short")
        @test_throws ArgumentError sessions([SECRET, "short"])
        @test_throws TypeError sessions(SECRET; store = Dict())
        # As a plain wrapper, without a router; a String result gets the cookie too.
        h = sessions(SECRET)(req -> (session(req)["a"] = "1"; "plain"))
        res = h(F.test_request("GET", "/"))
        @test res isa Response && body(res) == "plain" && length(sc(res)) == 1
        h = sessions(SECRET)(req -> (session(req)["a"] = "1"; 42))
        @test h(F.test_request("GET", "/")) == 42
    end

    @testset "csrf" begin
        app = Router()
        use!(app, sessions(SECRET))
        use!(app, csrf())
        route!(app, "GET", "/form", csrf_token)
        route!(app, ["POST", "PUT", "PATCH", "DELETE"], "/do", req -> "done")
        route!(app, ["GET", "HEAD", "OPTIONS"], "/read", req -> "read")
        res = call(app, "GET", "/form")
        token, c = body(res), pair(res)
        @test occursin(r"^[A-Za-z0-9_-]{32}$", token)
        @test body(call(app, "GET", "/form"; cookie = c)) == token && isempty(sc(call(app, "GET", "/form"; cookie = c)))
        @test body(call(app, "GET", "/form")) != token
        form = ["content-type" => "application/x-www-form-urlencoded"]
        for m in ("POST", "PUT", "PATCH", "DELETE")
            @test status(call(app, m, "/do"; cookie = c)) == StatusCodes.FORBIDDEN
            @test status(call(app, m, "/do")) == StatusCodes.FORBIDDEN
            @test body(call(app, m, "/do"; cookie = c, headers = ["x-csrf-token" => token])) == "done"
            @test body(call(app, m, "/do"; cookie = c, headers = ["X-CSRF-Token" => token])) == "done"
            @test body(call(app, m, "/do", "a=1&_csrf=$token&b=2"; cookie = c, headers = form)) == "done"
        end
        @test body(call(app, "POST", "/do", "_csrf=$token"; cookie = c, headers = ["content-type" => "Application/X-WWW-Form-Urlencoded; charset=UTF-8"])) == "done"
        other = body(call(app, "GET", "/form"))
        for res in (call(app, "POST", "/do"; cookie = c, headers = ["x-csrf-token" => other]),
                    call(app, "POST", "/do"; cookie = c, headers = ["x-csrf-token" => ""]),
                    call(app, "POST", "/do"; cookie = c, headers = ["x-csrf-token" => token * "x"]),
                    call(app, "POST", "/do", "_csrf=$other"; cookie = c, headers = form),
                    call(app, "POST", "/do", "_csrf=$token"; cookie = c),
                    call(app, "POST", "/do", "_csrf=$token"; cookie = c, headers = ["content-type" => "text/plain"]),
                    call(app, "POST", "/do?_csrf=$token"; cookie = c),
                    call(app, "POST", "/do"; headers = ["x-csrf-token" => token]),
                    call(app, "POST", "/do", "_csrf="; headers = form))
            @test status(res) == StatusCodes.FORBIDDEN && body(res) == "Forbidden: missing or wrong CSRF token"
        end
        for m in ("GET", "HEAD", "OPTIONS")
            @test status(call(app, m, "/read")) in (StatusCodes.OK, StatusCodes.NO_CONTENT)
        end
        @test isempty(sc(call(app, "GET", "/read")))
        # Custom names; and a session emptied at logout loses its token.
        app = Router()
        use!(app, sessions(SECRET))
        use!(app, csrf(header = "X-XSRF-Token", field = "tok"))
        route!(app, "GET", "/form", csrf_token)
        route!(app, "POST", "/do", req -> "done")
        route!(app, "POST", "/logout", req -> (empty!(session(req)); "bye"))
        res = call(app, "GET", "/form")
        token, c = body(res), pair(res)
        @test body(call(app, "POST", "/do"; cookie = c, headers = ["x-xsrf-token" => token])) == "done"
        @test body(call(app, "POST", "/do", "tok=$token"; cookie = c, headers = form)) == "done"
        @test status(call(app, "POST", "/do", "_csrf=$token"; cookie = c, headers = form)) == StatusCodes.FORBIDDEN
        @test status(call(app, "POST", "/do"; cookie = c, headers = ["x-csrf-token" => token])) == StatusCodes.FORBIDDEN
        @test body(call(app, "POST", "/logout"; cookie = c, headers = ["x-xsrf-token" => token])) == "bye"
        # Without the sessions middleware csrf cannot work, and says so.
        bare = Router()
        use!(bare, csrf())
        route!(bare, "POST", "/do", req -> "done")
        @test_throws ArgumentError call(bare, "POST", "/do")
    end

    @testset "server" begin
        app = counter_app(sessions(SECRET; store = MemoryStore()))
        for inline in (true, false)
            srv = serve!(app, "127.0.0.1", 0; inline)
            jar = tempname()
            try
                base = "http://127.0.0.1:$(port(srv))"
                @test curl("-c", jar, "-b", jar, "$base/peek") == "none"
                @test [curl("-c", jar, "-b", jar, "$base/n") for _ in 1:3] == ["1", "2", "3"]
                @test curl("-b", jar, "$base/peek") == "3" && curl("$base/peek") == "none"
                @test occursin("#HttpOnly_127.0.0.1", read(jar, String))
                head = curl("-i", "$base/n")
                @test occursin(r"set-cookie: ?session=[\w.-]+; Path=/; Max-Age=86400; HttpOnly; SameSite=Lax\r\n"i, head)
                @test !occursin(r"set-cookie"i, curl("-i", "$base/static"))
                @test curl("-c", jar, "-b", jar, "-X", "POST", "$base/login") == "in"
                @test curl("-c", jar, "-b", jar, "$base/n") == "4"
                @test curl("-c", jar, "-b", jar, "-X", "POST", "$base/logout") == "bye"
                @test curl("-c", jar, "-b", jar, "$base/peek") == "none"
                @test startswith(curl("-i", "$base/boom"), "HTTP/1.1 500 ")
            finally
                close(srv)
                wait(srv)
                rm(jar; force = true)
            end
        end
    end

    @testset "Secure under TLS" begin
        tls = TLSConfig(joinpath(CERTS, "a_cert.pem"), joinpath(CERTS, "a_key.pem"))
        for (kw, plain_secure) in (((;), false), ((; secure = true), true), ((; secure = false), false)), inline in (false, true)
            app = counter_app(sessions(SECRET; kw...))
            https = serve!(app, "127.0.0.1", 0; tls, inline)
            http = serve!(app, "127.0.0.1", 0; inline)
            try
                over_tls = curl("-k", "-i", "https://127.0.0.1:$(port(https))/n")
                plain = curl("-i", "http://127.0.0.1:$(port(http))/n")
                @test occursin(r"set-cookie: ?session=[^;]+; Path=/; Max-Age=86400; Secure; HttpOnly; SameSite=Lax\r\n"i, over_tls) ==
                      (get(kw, :secure, :auto) !== false)
                @test occursin(r"set-cookie: ?session=[^;]+; Path=/; Max-Age=86400; Secure; "i, plain) == plain_secure
                @test occursin(r"set-cookie: ?session="i, over_tls) && occursin(r"set-cookie: ?session="i, plain)
            finally
                close(https)
                close(http)
                wait(https)
                wait(http)
            end
        end
    end
end

end
