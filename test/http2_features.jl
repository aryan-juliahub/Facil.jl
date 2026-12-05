# The features written for HTTP/1.1, asked for over HTTP/2 (TLS with ALPN,
# prior knowledge and Upgrade: h2c): the Router, public_folder, multipart,
# sessions, HEAD, responses without a body, test_response parity, several
# reactor threads and both protocols at once on one port.
# Clients: curl, Node's http2 module (test/http2/client.mjs), raw frames.
# Ports 3720-3729. `julia -t 4 http2_features.jl reactors <n>` runs the
# reactor-thread scenario alone.
module Http2FeatureTests

using Facil, Test, Sockets, JSON, SHA, Random

const PORTS = 3720:3729
const NEXT = Ref(0)
in_use(p) = !isempty(readchomp(ignorestatus(`lsof -nP -t -iTCP:$p`)))
function free_port()
    for _ in PORTS
        p = PORTS[NEXT[] % length(PORTS) + 1]
        NEXT[] += 1
        in_use(p) || return p
    end
    error("no free port in $PORTS")
end

const CERTS = joinpath(@__DIR__, "certs")
const CLIENT = joinpath(@__DIR__, "http2", "client.mjs")
const SECRET = "0123456789abcdef0123456789abcdef"
const TLS = TLSConfig(joinpath(CERTS, "rsa_cert.pem"), joinpath(CERTS, "rsa_key.pem"))

# How a client reaches the server: curl flags, and whether TLS is on.
const H1 = (name = "HTTP/1.1", flags = ["--http1.1"], tls = false, version = "1.1")
const H2C = (name = "h2c", flags = ["--http2-prior-knowledge"], tls = false, version = "2")
const H2UP = (name = "h2c upgrade", flags = ["--http2"], tls = false, version = "2")
const H2TLS = (name = "h2 over TLS", flags = ["-k", "--http2"], tls = true, version = "2")
const H1TLS = (name = "HTTP/1.1 over TLS", flags = ["-k", "--http1.1"], tls = true, version = "1.1")
const H2 = (H2C, H2TLS)
base(t, port) = (t.tls ? "https" : "http") * "://127.0.0.1:$port"
h1_of(t) = t.tls ? H1TLS : H1

function withserver(f, handler; tls = false, kw...)
    p = free_port()
    srv = tls ? serve!(handler, "127.0.0.1", p; tls = TLS, kw...) : serve!(handler, "127.0.0.1", p; kw...)
    try
        f(p, srv)
    finally
        close(srv); wait(srv)
    end
end

function wait_until(f; timeout = 10)
    t0 = time()
    while !f()
        time() - t0 > timeout && return false
        sleep(0.02)
    end
    true
end

struct Reply
    status::Int
    version::String
    headers::Dict{String,Vector{String}}
    body::Vector{UInt8}
    interim::Vector{Int}
end
text(r::Reply) = String(copy(r.body))
hd(r::Reply, k) = join(get(r.headers, k, String[]), ", ")
has(r::Reply, k) = haskey(r.headers, k)

# One request with curl. The header blocks before the last are interim responses.
function ask(t, port, target; method = "GET", headers = Pair{String,String}[], body = nothing, args = String[])
    mktempdir() do dir
        hf, bf, df = joinpath(dir, "h"), joinpath(dir, "b"), joinpath(dir, "d")
        cmd = ["curl", "-s", "--max-time", "30", "--path-as-is", "-D", hf, "-o", bf, "-w", "%{http_version}"]
        append!(cmd, t.flags)
        if method == "HEAD"
            push!(cmd, "-I")
        elseif method != "GET" || body !== nothing
            push!(cmd, "-X", method)
        end
        for (k, v) in headers
            push!(cmd, "-H", "$k: $v")
        end
        if body !== nothing
            write(df, body)
            push!(cmd, "--data-binary", "@$df")
            any(h -> lowercase(h[1]) == "content-type", headers) || push!(cmd, "-H", "content-type:")
        end
        append!(cmd, args)
        push!(cmd, base(t, port) * target)
        version = read(ignorestatus(Cmd(cmd)), String)
        blocks = [b for b in split(isfile(hf) ? read(hf, String) : "", r"\r?\n\r?\n") if !isempty(strip(b))]
        codes = [parse(Int, split(first(split(b, r"\r?\n")), ' ')[2]) for b in blocks]
        hs = Dict{String,Vector{String}}()
        if !isempty(blocks)
            for l in split(blocks[end], r"\r?\n")[2:end]
                i = findfirst(':', l)
                i === nothing && continue
                push!(get!(hs, lowercase(strip(l[1:i-1])), String[]), strip(l[i+1:end]))
            end
        end
        # with -I curl writes the head where the body would go
        got = method != "HEAD" && isfile(bf) ? read(bf) : UInt8[]
        Reply(isempty(codes) ? 0 : codes[end], version, hs, got, codes[1:max(end - 1, 0)])
    end
end

function node(url, requests; kw...)
    spec = Dict{String,Any}("url" => url, "requests" => requests)
    for (k, v) in kw
        spec[string(k)] = v
    end
    out = read(ignorestatus(`node $CLIENT $(JSON.json(spec))`), String)
    isempty(strip(out)) && error("the Node client printed nothing")
    JSON.parse(out)
end
node(t::NamedTuple, port, requests; kw...) = node(base(t, port), requests; insecure = t.tls, kw...)

hex(v::Vector{UInt8}) = bytes2hex(sha256(v))
# SHA on Julia 1.10 takes quadratic time for a String
hex(s::String) = hex(Vector{UInt8}(codeunits(s)))

# ---- raw frames ----

const PREFACE = Vector{UInt8}("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
const DATA, HEADERS, RST, SETTINGS, GOAWAY = 0x0, 0x1, 0x3, 0x4, 0x7
u32(x) = UInt8[(x >> 24) & 0xff, (x >> 16) & 0xff, (x >> 8) & 0xff, x & 0xff]
frame(t, flags, sid, payload = UInt8[]) = vcat(u32(length(payload))[2:4], UInt8[t, flags], u32(sid), payload)
lit(name, value) = vcat(0x00, UInt8(sizeof(name)), codeunits(name), UInt8(sizeof(value)), codeunits(value))
request_block(path; method = "GET", extra = ()) =
    vcat(lit(":method", method), lit(":scheme", "http"), lit(":path", path), lit(":authority", "raw.test"),
         (lit(k, v) for (k, v) in extra)...)

# Sends `frames` on a new connection and returns what comes back within `timeout`.
function raw(port, frames; timeout = 1.0)
    s = connect(ip"127.0.0.1", port)
    write(s, PREFACE, frame(SETTINGS, 0, 0), frames)
    list = Tuple{UInt8,UInt8,Int,Vector{UInt8}}[]
    t = Timer(_ -> close(s), timeout)
    buf = UInt8[]
    try
        while true
            while length(buf) >= 9
                n = (Int(buf[1]) << 16) | (Int(buf[2]) << 8) | buf[3]
                length(buf) >= 9 + n || break
                sid = Int(ntoh(reinterpret(UInt32, buf[6:9])[1]) & 0x7fffffff)
                push!(list, (buf[4], buf[5], sid, buf[10:9+n]))
                deleteat!(buf, 1:9+n)
            end
            eof(s) && break
            append!(buf, readavailable(s))
        end
    catch
    finally
        close(t)
        close(s)
    end
    list
end
on(list, sid, t) = [x for x in list if x[3] == sid && x[1] == t]
# The static-table index of a response's status: 0x88 200, 0x89 204, 0x8a 206, 0x8b 304, 0x8c 400, 0x8d 404.
status_byte(list, sid) = (h = on(list, sid, HEADERS); isempty(h) ? 0x00 : h[end][4][1])
ended_by_headers(list, sid) = (h = on(list, sid, HEADERS); !isempty(h) && h[end][2] & 0x1 == 0x1)

# ---- the Router ----

function router_app()
    seen = String[]
    tag(name) = next -> function (req)
        res = next(req)
        res isa Response || (res = Response(StatusCodes.OK, String(res)))
        append!(headers(res), "x-mw", name)
        res
    end
    app = Router()
    use!(app, cors(; origin = ["https://a.example"], methods = ["GET", "PUT"], headers = "x-token", credentials = true, max_age = 600))
    use!(app, tag("outer"))
    route!(app, "GET", "/", req -> "root")
    route!(app, "GET", "/users/:id::Int", req -> "int " * string(route_param(Int, req, "id") + 1))
    route!(app, "GET", "/users/:name", req -> "name " * route_param(req, "name"))
    route!(app, "GET", "/y/:year([0-9]{4})/:month(0[1-9]|1[0-2])", req -> route_param(req, "year") * "-" * route_param(req, "month"))
    route!(app, "GET", "/files/**", req -> "tail " * route_param(req, "**"))
    route!(app, ["POST", "PUT"], "/items", req -> Response(StatusCodes.CREATED, "made " * body(req)))
    route!(app, "GET", "/version", req -> string(version(req)))
    route!(app, "GET", "/boom", req -> error("boom"))
    route!(app, "GET", "/stream", req -> stream(io -> (write(io, "a"); flush(io); write(io, "b")), req))
    route!(app, "GET", "/events", req -> sse(s -> write_event(s, "hi"), req))
    route!(app, "*", "/any", req -> String(as_str(method(req))))
    group!(app, "/api/v1", tag("api")) do api
        route!(api, "GET", "/users/:id::Int", req -> "api user " * route_param(req, "id"))
        group!(api, "/admin", tag("admin")) do admin
            route!(admin, "DELETE", "/users/:id::Int", req -> "removed " * route_param(req, "id"))
        end
    end
    group!(app, "/private", next -> req -> Response(StatusCodes.UNAUTHORIZED, "stop")) do g
        route!(g, "GET", "/x", req -> "never")
    end
    app
end

const ROUTER_CASES = [("GET", "/", nothing), ("GET", "/users/41", nothing), ("GET", "/users/-7", nothing),
                      ("GET", "/users/caf%C3%A9", nothing), ("GET", "/users/9223372036854775808", nothing),
                      ("GET", "/y/2026/12", nothing), ("GET", "/y/2026/13", nothing), ("GET", "/y/26/12", nothing),
                      ("GET", "/files/a/b%20c/d", nothing), ("GET", "/files", nothing),
                      ("POST", "/items", "one"), ("PUT", "/items", "two"), ("DELETE", "/items", nothing),
                      ("PATCH", "/users/1", nothing), ("OPTIONS", "/items", nothing), ("HEAD", "/users/41", nothing),
                      ("HEAD", "/nope", nothing), ("GET", "/nope", nothing), ("GET", "/boom", nothing),
                      ("GET", "/stream", nothing), ("PURGE", "/any", nothing),
                      ("GET", "/api/v1/users/5", nothing), ("GET", "/api/v1/users/x", nothing),
                      ("DELETE", "/api/v1/admin/users/9", nothing), ("GET", "/api/v1/admin/users/9", nothing),
                      ("GET", "/private/x", nothing), ("GET", "/users/1?q=%2F&x=1", nothing)]
const COMPARED = ("content-type", "content-length", "allow", "x-mw", "vary", "access-control-allow-origin",
                  "access-control-allow-credentials", "access-control-allow-methods", "access-control-allow-headers",
                  "access-control-max-age", "etag", "content-range", "accept-ranges", "content-encoding",
                  "cache-control", "location")

function same_answer(a::Reply, b::Reply; skip = ())
    a.status == b.status && a.body == b.body && all(h -> h in skip || hd(a, h) == hd(b, h), COMPARED)
end

function router_tests(t)
    app = router_app()
    for inline in (false, true)
        withserver(app; tls = t.tls, inline) do port, _
            @test text(ask(t, port, "/version")) == "HTTP/2.0"
            r = ask(t, port, "/users/41")
            @test r.status == 200 && r.version == "2" && text(r) == "int 42" && hd(r, "x-mw") == "outer"
            @test text(ask(t, port, "/users/caf%C3%A9")) == "name café"
            @test text(ask(t, port, "/y/2026/12")) == "2026-12" && ask(t, port, "/y/2026/13").status == 404
            @test text(ask(t, port, "/files/a/b%20c/d")) == "tail a/b c/d"
            r = ask(t, port, "/api/v1/admin/users/9"; method = "DELETE")
            @test text(r) == "removed 9" && hd(r, "x-mw") == "admin, api, outer"
            r = ask(t, port, "/users/1"; method = "PATCH")
            @test r.status == 405 && hd(r, "allow") == "GET, HEAD, OPTIONS"
            r = ask(t, port, "/users/41"; method = "HEAD")
            @test r.status == 200 && isempty(r.body) && hd(r, "content-length") == "6"
            @test ask(t, port, "/private/x").status == 401
            @test text(ask(t, port, "/stream")) == "ab"
            @test occursin("data: hi", text(ask(t, port, "/events")))
            @test ask(t, port, "/boom").status == 500

            # CORS: a preflight, an allowed origin and one that is not
            r = ask(t, port, "/items"; method = "OPTIONS", headers = ["origin" => "https://a.example",
                                                                       "access-control-request-method" => "PUT"])
            @test r.status == 204 && hd(r, "access-control-allow-origin") == "https://a.example"
            @test hd(r, "access-control-allow-methods") == "GET, PUT" && hd(r, "access-control-allow-headers") == "x-token"
            @test hd(r, "access-control-max-age") == "600" && hd(r, "access-control-allow-credentials") == "true"
            @test isempty(r.body) && !has(r, "content-length")
            r = ask(t, port, "/users/1"; headers = ["origin" => "https://a.example"])
            @test hd(r, "access-control-allow-origin") == "https://a.example" && occursin("origin", lowercase(hd(r, "vary")))
            @test !has(ask(t, port, "/users/1"; headers = ["origin" => "https://b.example"]), "access-control-allow-origin")

            # every case answers as it does over HTTP/1.1 on the same port
            for (m, target, b) in ROUTER_CASES, hs in (Pair{String,String}[], ["origin" => "https://a.example"])
                one = ask(h1_of(t), port, target; method = m, body = b, headers = hs)
                two = ask(t, port, target; method = m, body = b, headers = hs)
                same_answer(one, two) || @info "differs over HTTP/2" m target one.status two.status text(one) text(two) one.headers two.headers
                @test two.version == "2" && one.version == "1.1"
                @test same_answer(one, two)
            end

            # many routed requests on one connection, each with its own answer
            r = node(t, port, [Dict("path" => "/users/$i") for i in 1:200])
            @test r["error"] === nothing
            @test [x["text"] for x in r["results"]] == ["int $(i + 1)" for i in 1:200]
        end
    end
end

# ---- public_folder ----

function static_tree()
    base = mktempdir()
    pub = joinpath(base, "pub")
    mkpath(joinpath(pub, "sub"))
    write(joinpath(pub, "index.html"), "<h1>home</h1>")
    write(joinpath(pub, "app.js"), "console.log(1)")
    write(joinpath(pub, "range.txt"), "0123456789abcdefghij")
    write(joinpath(pub, "with space.txt"), "spaced")
    write(joinpath(pub, "big.bin"), rand(Xoshiro(5), UInt8, 3_000_000))
    write(joinpath(pub, "zipped.txt"), "plain text version")
    write(joinpath(pub, "zipped.txt.gz"), Facil.gzip("plain text version"))
    write(joinpath(pub, ".env"), "DOTFILE")
    write(joinpath(pub, "sub", "index.html"), "<p>sub</p>")
    write(joinpath(pub, "sub", "f.txt"), "in sub")
    write(joinpath(pub, "a..b.txt"), "two dots inside")
    write(joinpath(pub, "dots.."), "trailing dots")
    write(joinpath(base, "secret.txt"), "OUTSIDE-SECRET")
    write(joinpath(base, "index.html"), "OUTSIDE-SECRET")
    mkpath(joinpath(base, "pub-old"))
    write(joinpath(base, "pub-old", "secret.txt"), "OUTSIDE-SECRET")
    symlink(joinpath(base, "secret.txt"), joinpath(pub, "link.txt"))
    symlink(base, joinpath(pub, "dirlink"))
    base, pub
end

static_handler(req) = Response(StatusCodes.OK, "handler " * String(as_str(method(req))) * " " * path(uri(req)))

function escapes(base)
    abs_secret = joinpath(base, "secret.txt")
    ["../secret.txt", "-old/secret.txt", "../pub-old/secret.txt", "secret.txt",
     "/../secret.txt", "/..", "/../", "/sub/..", "/sub/../../secret.txt",
     "/%2e%2e/secret.txt", "/%2E%2E/secret.txt", "/.%2e/secret.txt", "/..%2fsecret.txt",
     "%2e%2e/secret.txt", "%2e%2e%2fsecret.txt", "%2f..%2fsecret.txt",
     "/sub/%2e%2e/%2e%2e/secret.txt", "/./../secret.txt", "/%252e%252e/secret.txt",
     "/..%5csecret.txt", "/..\\secret.txt", "\\..\\secret.txt",
     "/%00/../secret.txt", "/sub/f.txt%00/../../../secret.txt",
     "/" * abs_secret, "/" * replace(abs_secret, "/" => "%2f"), abs_secret,
     "http://127.0.0.1/../secret.txt", "http://127.0.0.1/%2e%2e/secret.txt",
     "/sub/../../pub-old/secret.txt", "//../secret.txt", "/sub//../../secret.txt",
     "/../secret.txt?x=1", "/..;/secret.txt", "/.../secret.txt", "*"]
end

function static_tests(t)
    dir, pub = static_tree()
    big = read(joinpath(pub, "big.bin"))
    for inline in (false, true)
        withserver(static_handler; tls = t.tls, inline, public_folder = pub) do port, _
            r = ask(t, port, "/app.js")
            @test r.status == 200 && r.version == "2" && text(r) == "console.log(1)"
            @test hd(r, "content-type") == "text/javascript; charset=utf-8" && hd(r, "content-length") == "14"
            @test hd(r, "accept-ranges") == "bytes" && hd(r, "cache-control") == "max-age=3600"
            etag, modified = hd(r, "etag"), hd(r, "last-modified")
            @test !isempty(etag) && !isempty(modified)
            @test text(ask(t, port, "/")) == "<h1>home</h1>" && text(ask(t, port, "/sub/")) == "<p>sub</p>"
            @test text(ask(t, port, "/with%20space.txt")) == "spaced"
            r = ask(t, port, "/sub")
            @test r.status == 301 && hd(r, "location") == "/sub/"
            @test ask(t, port, "/big.bin").body == big

            # conditional requests
            r = ask(t, port, "/app.js"; headers = ["if-none-match" => etag])
            @test r.status == 304 && isempty(r.body) && hd(r, "etag") == etag
            @test ask(t, port, "/app.js"; headers = ["if-none-match" => "\"other\", $etag"]).status == 304
            @test ask(t, port, "/app.js"; headers = ["if-none-match" => "\"other\""]).status == 200
            @test ask(t, port, "/app.js"; headers = ["if-modified-since" => modified]).status == 304
            @test ask(t, port, "/app.js"; headers = ["if-modified-since" => "Thu, 01 Jan 1970 00:00:00 GMT"]).status == 200

            # ranges
            r = ask(t, port, "/range.txt"; headers = ["range" => "bytes=2-5"])
            @test r.status == 206 && text(r) == "2345" && hd(r, "content-range") == "bytes 2-5/20" && hd(r, "content-length") == "4"
            r = ask(t, port, "/range.txt"; headers = ["range" => "bytes=-3"])
            @test r.status == 206 && text(r) == "hij"
            r = ask(t, port, "/range.txt"; headers = ["range" => "bytes=15-"])
            @test r.status == 206 && text(r) == "fghij"
            @test ask(t, port, "/range.txt"; headers = ["range" => "bytes=50-60"]).status == 416
            r = ask(t, port, "/range.txt"; headers = ["range" => "bytes=2-5", "if-range" => "\"stale\""])
            @test r.status == 200 && length(r.body) == 20
            r = ask(t, port, "/range.txt"; headers = ["range" => "bytes=2-5", "if-range" => hd(ask(t, port, "/range.txt"), "etag")])
            @test r.status == 206 && text(r) == "2345"
            r = ask(t, port, "/big.bin"; headers = ["range" => "bytes=1000000-2999998"])
            @test r.status == 206 && r.body == big[1_000_001:2_999_999]

            # HEAD, a gzip sibling, dotfiles, other methods
            r = ask(t, port, "/big.bin"; method = "HEAD")
            @test r.status == 200 && isempty(r.body) && hd(r, "content-length") == "3000000"
            r = ask(t, port, "/zipped.txt"; headers = ["accept-encoding" => "gzip"])
            @test hd(r, "content-encoding") == "gzip" && String(Facil.gunzip(r.body)) == "plain text version"
            @test text(ask(t, port, "/zipped.txt")) == "plain text version"
            @test text(ask(t, port, "/.env")) == "handler GET /.env"
            @test text(ask(t, port, "/nothing-here")) == "handler GET /nothing-here"
            @test text(ask(t, port, "/app.js"; method = "POST", body = "x=1")) == "handler POST /app.js"
            @test text(ask(t, port, "/app.js"; method = "DELETE")) == "handler DELETE /app.js"

            # the same answers as HTTP/1.1
            for (target, hs) in (("/app.js", []), ("/", []), ("/sub", []), ("/sub/", []), ("/range.txt", ["range" => "bytes=2-5"]),
                                 ("/range.txt", ["range" => "bytes=0-0,5-6"]), ("/range.txt", ["range" => "bytes=7-2"]),
                                 ("/range.txt", ["range" => "lines=1-2"]), ("/range.txt", ["range" => "bytes=19-400"]),
                                 ("/app.js", ["if-none-match" => etag]), ("/app.js", ["if-none-match" => "*"]),
                                 ("/zipped.txt", ["accept-encoding" => "gzip, br"]), ("/.env", []), ("/link.txt", []),
                                 ("/a..b.txt", []), ("/dots..", []), ("/missing.txt", [])), m in ("GET", "HEAD")
                hs = Pair{String,String}[hs...]
                one = ask(h1_of(t), port, target; method = m, headers = hs)
                two = ask(t, port, target; method = m, headers = hs)
                same_answer(one, two) || @info "differs over HTTP/2" m target hs one.status two.status one.headers two.headers
                @test same_answer(one, two)
            end

            # several files on one connection
            r = node(t, port, vcat([Dict("path" => "/big.bin", "keepText" => false) for _ in 1:8],
                                   [Dict("path" => "/range.txt", "headers" => Dict("range" => "bytes=$i-$(i + 1)")) for i in 0:9]))
            @test all(x -> x["status"] == 200 && x["sha"] == hex(big), r["results"][1:8])
            @test [x["text"] for x in r["results"][9:18]] == ["0123456789abcdefghij"[i+1:i+2] for i in 0:9]
        end
    end

    # no path leaves the folder, whatever the :path field holds
    leaked(status, body) = occursin("OUTSIDE-SECRET", body) || status in (206, 301, 304) ||
                           (status == 200 && !startswith(body, "handler"))
    for kw in ((;), (; dotfiles = :serve), (; symlinks = :inside))
        withserver(static_handler; tls = t.tls, public_folder = pub, kw...) do port, _
            targets = escapes(dir)
            r = node(t, port, [Dict("path" => p) for p in targets]; sequential = true)
            @test length(r["results"]) == length(targets)
            for (p, x) in zip(targets, r["results"])
                bad = leaked(x["status"], something(x["text"], ""))
                bad && @info "served from outside the folder" p kw x["status"]
                @test !bad
            end
            # curl leaves these as they are with --path-as-is
            for p in targets
                startswith(p, "/") || continue
                occursin('\\', p) && continue
                x = ask(t, port, p)
                @test !leaked(x.status, text(x))
            end
            if !t.tls
                # one connection, raw frames: the field goes through untouched
                frames = reduce(vcat, [frame(HEADERS, 0x5, 2i - 1, request_block(p)) for (i, p) in enumerate(targets)])
                list = raw(port, frames)
                for (i, p) in enumerate(targets)
                    sid = 2i - 1
                    body = String(reduce(vcat, [x[4] for x in on(list, sid, DATA)]; init = UInt8[]))
                    answered = !isempty(on(list, sid, HEADERS)) || !isempty(on(list, sid, RST))
                    @test answered || !isempty([x for x in list if x[1] == GOAWAY])
                    @test !occursin("OUTSIDE-SECRET", body) && !(status_byte(list, sid) in (0x8a, 0x8b))
                    @test isempty(body) || startswith(body, "handler") || status_byte(list, sid) != 0x88
                end
            end
            @test text(ask(t, port, "/sub/f.txt")) == "in sub" && text(ask(t, port, "/a..b.txt")) == "two dots inside"
            @test text(ask(t, port, "/.env")) == (haskey(kw, :dotfiles) ? "DOTFILE" : "handler GET /.env")
            if haskey(kw, :symlinks)
                @test !leaked(ask(t, port, "/link.txt").status, text(ask(t, port, "/link.txt")))
                @test !leaked(ask(t, port, "/dirlink/secret.txt").status, text(ask(t, port, "/dirlink/secret.txt")))
            end
        end
    end
    rm(dir; recursive = true, force = true)
end

# ---- multipart ----

function multipart_app(req)
    p = path(uri(req))
    if p == "/buffered"
        f = multipart(req; max_file_size = 1000)
        return join(vcat(["$k=$v" for (k, v) in f.fields],
                         ["$k:$(v.filename):$(v.content_type):$(sizeof(v))" for (k, v) in f.files]), "\n")
    end
    out = String[]
    for part in multipart_parts(req; max_field_size = 100)
        if part.filename === nothing
            push!(out, "$(part.name)=$(read(part, String))")
        else
            ctx = SHA.SHA256_CTX()
            n = 0
            while !eof(part)
                c = readavailable(part)
                n += length(c)
                SHA.update!(ctx, c)
            end
            push!(out, "$(part.name):$(part.filename):$n:$(bytes2hex(SHA.digest!(ctx)))")
        end
    end
    join(out, "\n")
end

function multipart_tests(t)
    dir = mktempdir()
    big = joinpath(dir, "big.bin")
    write(big, rand(Xoshiro(11), UInt8, 6 * 1024 * 1024 + 123))
    small = joinpath(dir, "sm all.txt")
    write(small, "small file\r\n--not a boundary\r\n")
    digest = hex(read(big))
    modes = [(inline = true, before_body = head -> Buffer(), name = "inline"),
             (inline = false, before_body = head -> Buffer(), name = "task"),
             (inline = false, before_body = head -> Stream(), name = "stream"),
             (inline = false, before_body = head -> Spool(), name = "spool")]
    for mode in modes
        withserver(multipart_app; tls = t.tls, inline = mode.inline, before_body = mode.before_body,
                   max_body_size = 64 << 20, body_in_memory = 64 << 20) do port, _
            form(target, args...) = ask(t, port, target; args = String[args...])
            r = form("/buffered", "-F", "title=café au lait", "-F", "note=", "-F", "doc=@$small;type=text/x-note")
            @test r.version == "2"
            @test text(r) == "title=café au lait\nnote=\ndoc:sm all.txt:text/x-note:$(filesize(small))"
            r = form("/streamed", "-F", "a=1", "-F", "up=@$big", "-F", "b=2")
            @test r.version == "2" && text(r) == "a=1\nup:big.bin:$(filesize(big)):$digest\nb=2"
            # without a content-length, as a browser streaming a form sends it
            r = form("/streamed", "-F", "a=1", "-F", "up=@$big;filename=../../x y.bin", "-H", "content-length:")
            @test text(r) == "a=1\nup:x y.bin:$(filesize(big)):$digest"
            @test form("/buffered", "-F", "doc=@$big").status == 413
            @test form("/streamed", "-F", "a=" * "x"^101).status == 413
            @test ask(t, port, "/buffered"; method = "POST", body = "a=1", headers = ["content-type" => "application/x-www-form-urlencoded"]).status == 415
            @test ask(t, port, "/streamed"; method = "POST").status == 415
            bad = ["content-type" => "multipart/form-data; boundary=XY"]
            @test ask(t, port, "/buffered"; method = "POST", headers = bad, body = "--XY\r\nnope\r\n\r\n").status == 400
            @test ask(t, port, "/streamed"; method = "POST", headers = bad,
                      body = "--XY\r\ncontent-disposition: form-data; name=a\r\n\r\ncut").status == 400
            @test text(form("/buffered", "-F", "a=still up")) == "a=still up"

            # several forms at once on one connection, each in small DATA frames
            payload, ct = Facil.multipart_body(["a" => "1", "b" => "two"])
            r = node(t, port, [Dict("path" => "/streamed", "method" => "POST", "headers" => Dict("content-type" => ct),
                                    "body" => String(copy(payload))) for _ in 1:12])
            @test all(x -> x["status"] == 200 && x["text"] == "a=1\nb=two", r["results"])
        end
    end
    rm(dir; recursive = true, force = true)
end

# ---- sessions, signed cookies, CSRF ----

function session_app()
    app = Router()
    use!(app, sessions(SECRET; store = MemoryStore()))
    route!(app, "GET", "/n") do req
        s = session(req)
        s["n"] = string(parse(Int, get(s, "n", "0")) + 1)
        s["n"]
    end
    route!(app, "GET", "/peek", req -> get(session(req), "n", "none"))
    route!(app, "GET", "/static", req -> "static")
    route!(app, "POST", "/login", req -> (regenerate!(session(req))["user"] = "ada"; "in"))
    route!(app, "POST", "/logout", req -> (empty!(session(req)); "bye"))
    route!(app, "GET", "/sign", req -> set_signed_cookie!(Response(StatusCodes.OK, "signed"), "uid", "7; admin", SECRET; path = "/"))
    route!(app, "GET", "/whoami", req -> something(signed_cookie(req, "uid", SECRET), "nobody"))
    group!(app, "/guarded", csrf()) do g
        route!(g, "GET", "/form", csrf_token)
        route!(g, ["POST", "DELETE"], "/do", req -> "done")
    end
    app
end

function session_tests(t)
    app = session_app()
    for inline in (false, true)
        withserver(app; tls = t.tls, inline) do port, _
            jar = tempname()
            go(target; kw...) = ask(t, port, target; args = ["-c", jar, "-b", jar], kw...)
            try
                @test text(go("/peek")) == "none"
                @test [text(go("/n")) for _ in 1:3] == ["1", "2", "3"]
                @test text(go("/peek")) == "3" && text(ask(t, port, "/peek")) == "none"
                r = ask(t, port, "/n")
                @test r.version == "2"
                want = t.tls ? r"^session=[\w.-]+; Path=/; Max-Age=86400; Secure; HttpOnly; SameSite=Lax$" :
                       r"^session=[\w.-]+; Path=/; Max-Age=86400; HttpOnly; SameSite=Lax$"
                @test occursin(want, hd(r, "set-cookie"))
                @test !has(ask(t, port, "/static"), "set-cookie")
                @test text(go("/login"; method = "POST")) == "in" && text(go("/n")) == "4"
                @test text(go("/logout"; method = "POST")) == "bye" && text(go("/peek")) == "none"

                # a signed cookie comes back whole, and a changed one is refused
                @test text(go("/sign")) == "signed" && text(go("/whoami")) == "7; admin"
                signed = first(split(hd(ask(t, port, "/sign"), "set-cookie"), ';'))
                @test text(ask(t, port, "/whoami"; headers = ["cookie" => signed])) == "7; admin"
                @test text(ask(t, port, "/whoami"; headers = ["cookie" => signed * "x"])) == "nobody"
                # cookie fields a client splits over several header lines
                x = node(t, port, [Dict("path" => "/whoami", "headers" => Dict("cookie" => ["a=1", signed, "b=2"]))])
                @test x["results"][1]["text"] == "7; admin"

                # CSRF: the token from the form is needed to write
                token = text(go("/guarded/form"))
                @test occursin(r"^[A-Za-z0-9_-]{32}$", token)
                @test go("/guarded/do"; method = "POST").status == 403
                @test text(go("/guarded/do"; method = "POST", headers = ["x-csrf-token" => token])) == "done"
                @test text(go("/guarded/do"; method = "DELETE", headers = ["x-csrf-token" => token])) == "done"
                @test text(go("/guarded/do"; method = "POST", body = "a=1&_csrf=$token",
                              headers = ["content-type" => "application/x-www-form-urlencoded"])) == "done"
                @test go("/guarded/do"; method = "POST", headers = ["x-csrf-token" => token * "x"]).status == 403
                @test ask(t, port, "/guarded/do"; method = "POST", headers = ["x-csrf-token" => token]).status == 403
            finally
                rm(jar; force = true)
            end
        end
    end
end

# ---- HEAD and responses without a body ----

const PEM = joinpath(CERTS, "rsa_cert.pem")

function bodiless_app(req)
    p = path(uri(req))
    p == "/text" && return "twelve bytes"
    p == "/bytes" && return Response(StatusCodes.OK, collect(0x00:0xff))
    p == "/empty" && return Response(StatusCodes.OK, "")
    p == "/none" && return Response(StatusCodes.NO_CONTENT)
    p == "/none-with-body" && return Response(StatusCodes.NO_CONTENT, "dropped")
    p == "/not-modified" && return Response(StatusCodes.NOT_MODIFIED, "dropped"; headers = ["etag" => "\"1\""])
    p == "/reset-content" && return Response(StatusCode(205))
    p == "/hints" && return Response(StatusCode(103), "x")
    p == "/continue" && return Response(StatusCode(100))
    p == "/switching" && return Response(StatusCode(101))
    p == "/file" && return sendfile(PEM)
    p == "/stream" && return stream(io -> write(io, "streamed"), req)
    p == "/events" && return sse(s -> write_event(s, "hi"), req)
    p == "/json" && return json_response((a = 1,))
    p == "/echo" && return Response(StatusCodes.OK, body(req))
    p == "/created" && return Response(StatusCodes.CREATED, "made"; headers = ["location" => "/x/1"])
    Response(StatusCodes.NOT_FOUND, "no such page")
end

const BODILESS_PATHS = ("/text", "/bytes", "/empty", "/none", "/none-with-body", "/not-modified", "/reset-content",
                        "/file", "/json", "/created", "/nope", "/hints", "/continue", "/switching")

function bodiless_tests(t)
    for inline in (false, true)
        withserver(bodiless_app; tls = t.tls, inline, compress = true) do port, _
            # HEAD: the head of the GET response and not one byte of body
            for p in BODILESS_PATHS
                get, head = ask(t, port, p), ask(t, port, p; method = "HEAD")
                @test head.version == "2" && head.status == get.status && isempty(head.body)
                @test hd(head, "content-type") == hd(get, "content-type")
                @test hd(head, "content-length") == hd(get, "content-length")
                # HTTP/1.1 writes a status below 200 as it is; there is nothing to compare
                get.status == 500 && continue
                one = ask(h1_of(t), port, p; method = "HEAD")
                @test one.status == head.status && hd(one, "content-length") == hd(head, "content-length")
            end
            @test hd(ask(t, port, "/text"; method = "HEAD"), "content-length") == "12"
            @test hd(ask(t, port, "/file"; method = "HEAD"), "content-length") == string(filesize(PEM))
            @test ask(t, port, "/stream"; method = "HEAD").status == 200 && isempty(ask(t, port, "/stream"; method = "HEAD").body)
            @test isempty(ask(t, port, "/events"; method = "HEAD").body)
            r = ask(t, port, "/text"; method = "HEAD", headers = ["accept-encoding" => "gzip"])
            @test r.status == 200 && isempty(r.body)

            # 204 and 304 carry no body and no content-length; 205 an empty one
            for p in ("/none", "/none-with-body", "/not-modified")
                r = ask(t, port, p)
                @test r.status in (204, 304) && isempty(r.body) && !has(r, "content-length") && !has(r, "content-type")
            end
            @test hd(ask(t, port, "/not-modified"), "etag") == "\"1\""
            r = ask(t, port, "/reset-content")
            @test r.status == 205 && isempty(r.body)
            # a status below 200 is not a final answer
            for p in ("/hints", "/continue", "/switching")
                @test ask(t, port, p).status == 500
            end
            # Expect: 100-continue is answered before the body is read
            r = ask(t, port, "/echo"; method = "POST", body = "x"^5000, headers = ["expect" => "100-continue"])
            @test r.status == 200 && r.interim == [100] && text(r) == "x"^5000
            r = ask(t, port, "/echo"; method = "POST", body = "y"^5000)
            @test r.status == 200 && isempty(r.interim)

            if !t.tls
                # on the wire: END_STREAM on the header frame, no DATA frame at all
                paths = ["/none", "/none-with-body", "/not-modified", "/reset-content", "/empty"]
                frames = vcat(reduce(vcat, [frame(HEADERS, 0x5, 2i - 1, request_block(p)) for (i, p) in enumerate(paths)]),
                              frame(HEADERS, 0x5, 101, request_block("/text"; method = "HEAD")),
                              frame(HEADERS, 0x5, 103, request_block("/file"; method = "HEAD")),
                              frame(HEADERS, 0x5, 105, request_block("/stream"; method = "HEAD")),
                              frame(HEADERS, 0x5, 107, request_block("/text")))
                list = raw(port, frames)
                for sid in (1, 3, 5, 7, 9, 101, 103, 105)
                    @test length(on(list, sid, HEADERS)) == 1
                    @test isempty(on(list, sid, DATA)) || all(x -> isempty(x[4]), on(list, sid, DATA))
                    @test ended_by_headers(list, sid) || any(x -> x[2] & 0x1 == 0x1, on(list, sid, DATA))
                    @test isempty(on(list, sid, RST))
                end
                @test all(sid -> ended_by_headers(list, sid), (1, 3, 5, 101, 103))
                @test [status_byte(list, sid) for sid in (1, 3, 5, 101, 103, 105, 107)] == [0x89, 0x89, 0x8b, 0x88, 0x88, 0x88, 0x88]
                @test String(reduce(vcat, [x[4] for x in on(list, 107, DATA)])) == "twelve bytes"
                @test isempty([x for x in list if x[1] == GOAWAY])
            end
        end
    end
end

# ---- Facil.test_response against a server over HTTP/2 ----

function describe(req::Request{String})
    string("id=", route_param(req, :id), " q=", query_param(req, "q"; default = "none"),
           " sid=", get(cookies(req), "sid", "none"), " body=", repr(body(req)),
           " form=", parse_form(req), " type=", typeof(req))
end

function parity_app()
    app = Router()
    route!(app, ["GET", "POST"], "/users/:id", describe)
    route!(app, "GET", "/bytes", req -> Response(StatusCodes.OK, UInt8[1, 2, 3]))
    route!(app, "GET", "/empty", req -> Response(StatusCodes.OK, ""))
    route!(app, "GET", "/none", req -> Response(StatusCodes.NO_CONTENT))
    route!(app, "GET", "/none-with-body", req -> Response(StatusCodes.NO_CONTENT, "dropped"))
    route!(app, "GET", "/not-modified", req -> Response(StatusCodes.NOT_MODIFIED, "dropped"; headers = ["etag" => "\"1\""]))
    route!(app, "GET", "/typed", req -> Response(StatusCodes.CREATED, "<p>"; headers = ["content-type" => "text/html", "x-a" => "1"]))
    route!(app, "GET", "/json", req -> json_response((a = 1,)))
    route!(app, "GET", "/version", req -> string(version(req)))
    shared = Response(StatusCodes.OK, "shared")
    route!(app, "GET", "/shared", req -> shared)
    app
end

function parity_tests(t)
    app = parity_app()
    withserver(app; tls = t.tls) do port, _
        for (m, target, b) in (("POST", "/users/caf%C3%A9?q=a+b", "k=v"), ("GET", "/users/1", nothing), ("GET", "/bytes", nothing),
                               ("GET", "/empty", nothing), ("GET", "/none", nothing), ("GET", "/none-with-body", nothing),
                               ("GET", "/not-modified", nothing), ("GET", "/typed", nothing), ("GET", "/json", nothing),
                               ("GET", "/nope", nothing), ("DELETE", "/users/1", nothing), ("GET", "/shared", nothing),
                               ("HEAD", "/users/1", nothing), ("OPTIONS", "/users/1", nothing))
            form = b === nothing ? Pair{String,String}[] : ["content-type" => "application/x-www-form-urlencoded"]
            real = ask(t, port, target; method = m, body = b, headers = vcat(form, ["cookie" => "sid=s1"]))
            res = Facil.test_response(app, m, target, something(b, ""); cookies = ["sid" => "s1"], headers = form)
            @test real.version == "2" && real.status == status(res)
            mine = body(res)
            m == "HEAD" || @test real.body == (mine === nothing ? UInt8[] : Vector{UInt8}(codeunits(mine isa String ? mine : String(copy(mine)))))
            for h in ("content-type", "content-length", "allow", "x-a", "etag")
                want = get(headers(res), h, nothing)
                @test (h, hd(real, h)) == (h, want === nothing ? "" : String(as_str(want)))
            end
        end
        # the one difference a handler can see is the version, and it can be asked for
        @test text(ask(t, port, "/version")) == "HTTP/2.0"
        @test body(Facil.test_response(app, "GET", "/version")) == "HTTP/1.1"
        @test body(Facil.test_response(app, Facil.test_request("GET", "/version"; version = Versions.HTTP_2))) == "HTTP/2.0"
    end
end

# ---- both protocols at once on one port ----

function load_app(req)
    p = path(uri(req))
    if p == "/echo"
        return Response(StatusCodes.OK, body(req); headers = ["x-version" => string(version(req))])
    elseif startswith(p, "/n/")
        return string(version(req), " ", p[4:end])
    elseif p == "/big"
        return Response(StatusCodes.OK, LOAD_BIG)
    elseif p == "/stream"
        return stream(req) do io
            for i in 1:5
                write(io, "part $i\n")
                flush(io)
            end
        end
    elseif p == "/ws"
        return websocket(req; on_message = (ws, msg) -> send(ws, msg))
    end
    Response(StatusCodes.NOT_FOUND)
end
const LOAD_BIG = String(rand(Xoshiro(3), UInt8('a'):UInt8('z'), 400_000))

# `n` requests on one HTTP/1.1 keep-alive connection; returns how many answers were right.
function h1_worker(port, id, n)
    s = connect(ip"127.0.0.1", port)
    ok = 0
    try
        for i in 1:n
            if i % 10 == 0
                payload = "h1 $id $i " * "p"^(i % 700)
                write(s, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: $(sizeof(payload))\r\n\r\n", payload)
                want, ver = payload, true
            else
                write(s, "GET /n/$id-$i HTTP/1.1\r\nHost: x\r\n\r\n")
                want, ver = "HTTP/1.1 $id-$i", false
            end
            head = String(readuntil(s, "\r\n\r\n"))
            m = match(r"content-length: ?(\d+)"i, head)
            (startswith(head, "HTTP/1.1 200") && m !== nothing) || break
            got = String(read(s, parse(Int, m[1])))
            (got == want && (!ver || occursin(r"x-version: ?HTTP/1.1"i, head))) || break
            ok += 1
        end
    catch
    finally
        close(s)
    end
    ok
end

function h2_requests(id, n)
    reqs = Dict{String,Any}[]
    for i in 1:n
        if i % 10 == 0
            push!(reqs, Dict("path" => "/echo", "method" => "POST", "body" => "h2 $id $i " * "q"^(i % 700)))
        elseif i % 97 == 0
            push!(reqs, Dict("path" => "/big", "keepText" => false))
        elseif i % 53 == 0
            push!(reqs, Dict("path" => "/stream"))
        else
            push!(reqs, Dict("path" => "/n/$id-$i"))
        end
    end
    reqs
end

function h2_right(id, results)
    ok = 0
    for (i, x) in enumerate(results)
        x["status"] == 200 || continue
        if i % 10 == 0
            ok += x["text"] == "h2 $id $i " * "q"^(i % 700) && x["headers"]["x-version"] == "HTTP/2.0"
        elseif i % 97 == 0
            ok += x["sha"] == hex(LOAD_BIG)
        elseif i % 53 == 0
            ok += x["text"] == join(("part $k\n" for k in 1:5))
        else
            ok += x["text"] == "HTTP/2.0 $id-$i"
        end
    end
    ok
end

const WS_KEY = "dGhlIHNhbXBsZSBub25jZQ=="
# An HTTP/1.1 WebSocket that sends `n` masked text frames and counts the echoes.
function ws_worker(port, id, n)
    s = connect(ip"127.0.0.1", port)
    ok = 0
    try
        write(s, "GET /ws HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n",
              "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: $WS_KEY\r\n\r\n")
        startswith(String(readuntil(s, "\r\n\r\n")), "HTTP/1.1 101") || return 0
        for i in 1:n
            msg = codeunits("ws $id $i")
            mask = UInt8[0x11, 0x22, 0x33, 0x44]
            write(s, UInt8[0x81, 0x80 | length(msg)], mask, UInt8[msg[k] ⊻ mask[(k - 1) % 4 + 1] for k in eachindex(msg)])
            h = read(s, 2)
            (h[1] == 0x81 && String(read(s, Int(h[2]))) == "ws $id $i") || break
            ok += 1
        end
    catch
    finally
        close(s)
    end
    ok
end

function mixed_load(t, port; h1 = 6, h2 = 4, ws = 3, n = 300)
    h1_tasks = [Threads.@spawn h1_worker(port, id, n) for id in 1:h1]
    ws_tasks = [Threads.@spawn ws_worker(port, id, n) for id in 1:ws]
    up_task = Threads.@spawn count(1:20) do i
        r = ask(H2UP, port, "/n/up-$i")
        r.version == "2" && text(r) == "HTTP/2.0 up-$i"
    end
    h2_tasks = [Threads.@spawn node(t, port, h2_requests(id, n); timeoutMs = 60000) for id in 1:h2]
    @test [fetch(x) for x in h1_tasks] == fill(n, h1)
    @test [fetch(x) for x in ws_tasks] == fill(n, ws)
    t.tls || @test fetch(up_task) == 20
    for (id, x) in enumerate(h2_tasks)
        r = fetch(x)
        @test r["error"] === nothing && r["goaway"] === nothing
        @test h2_right(id, r["results"]) == n
    end
end

function mixed_tests()
    for inline in (false, true)
        withserver(load_app; inline) do port, srv
            before = Facil.http2_stats()
            mixed_load(H2C, port)
            after = Facil.http2_stats()
            @test after.connections - before.connections == 4 + 20
            @test after.abuse == before.abuse
            @test wait_until(() -> Facil.connections(srv) == 0)
            @test wait_until(() -> Facil.live_streams() == 0 && Facil.pinned_bodies() == 0)
        end
    end
    # under TLS the two protocols are chosen by ALPN; HTTP/1.1 clients here speak plain TLS through curl
    withserver(load_app; tls = true) do port, _
        tasks = [Threads.@spawn node(H2TLS, port, h2_requests(id, 200); timeoutMs = 60000) for id in 1:3]
        one = [Threads.@spawn count(i -> text(ask(H1TLS, port, "/n/tls-$id-$i")) == "HTTP/1.1 tls-$id-$i", 1:15) for id in 1:3]
        for (id, x) in enumerate(tasks)
            r = fetch(x)
            @test r["alpn"] == "h2" && h2_right(id, r["results"]) == 200
        end
        @test [fetch(x) for x in one] == fill(15, 3)
    end
end

# ---- several reactor threads ----

function scenario_reactors(n)
    @testset "$n reactor threads" begin
        for inline in (true, false)
            p = free_port()
            srv = serve!(load_app, "127.0.0.1", p; reactors = n, inline)
            try
                @test Facil.fjl_reactor_threads() == n
                before = Facil.http2_stats()
                mixed_load(H2C, p; h1 = 8, h2 = 8, ws = 4, n = 400)
                # uploads and downloads on connections owned by different threads
                tasks = [Threads.@spawn node(H2C, p, vcat([Dict("path" => "/echo", "method" => "POST", "upload" => Dict("size" => 200_000, "chunk" => 9000))
                                                                  for _ in 1:6], [Dict("path" => "/big", "keepText" => false) for _ in 1:6]))
                         for _ in 1:6]
                for x in tasks
                    r = fetch(x)
                    @test r["error"] === nothing
                    @test all(y -> y["status"] == 200 && y["len"] == 200_000, r["results"][1:6])
                    @test all(y -> y["sha"] == hex(LOAD_BIG), r["results"][7:12])
                end
                after = Facil.http2_stats()
                @test after.connections - before.connections == 8 + 20 + 6
                @test after.abuse == before.abuse
                @test wait_until(() -> Facil.connections(srv) == 0)
                @test wait_until(() -> Facil.live_streams() == 0 && Facil.pinned_bodies() == 0 && Facil.paused_requests() == 0)
            finally
                close(srv); wait(srv)
            end
        end
    end
end

function subprocess(threads, args...)
    cmd = `$(Base.julia_cmd()) -t $threads --project=$(Base.active_project()) $(@__FILE__) $args`
    success(pipeline(cmd; stdout, stderr))
end

function run_all()
    @testset "http2 features" begin
        @testset "Router ($(t.name))" for t in H2
            router_tests(t)
        end
        @testset "public_folder ($(t.name))" for t in H2
            static_tests(t)
        end
        @testset "multipart ($(t.name))" for t in H2
            multipart_tests(t)
        end
        @testset "sessions, signed cookies, CSRF ($(t.name))" for t in H2
            session_tests(t)
        end
        @testset "HEAD, 1xx, 204, 304 ($(t.name))" for t in H2
            bodiless_tests(t)
        end
        @testset "test_response parity ($(t.name))" for t in H2
            parity_tests(t)
        end
        @testset "Upgrade: h2c reaches the same routes" begin
            withserver(router_app()) do port, _
                for (target, want) in (("/users/41", "int 42"), ("/y/2026/12", "2026-12"), ("/api/v1/users/5", "api user 5"))
                    r = ask(H2UP, port, target)
                    @test r.version == "2" && text(r) == want
                end
                @test ask(H2UP, port, "/users/41"; method = "HEAD").status == 200
            end
        end
        @testset "HTTP/1.1 and HTTP/2 together on one port" begin
            Threads.threadpoolsize() > 1 && mixed_tests()
        end
        @testset "HTTP/2 on several reactor threads" begin
            for n in (2, 4)
                @test subprocess(4, "reactors", n)
            end
        end
    end
end

if isempty(ARGS) || ARGS[1] != "reactors"
    run_all()
else
    scenario_reactors(parse(Int, ARGS[2]))
end

end
