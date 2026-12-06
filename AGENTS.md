# AGENTS.md

Read this first, whether you are a coding agent or a new contributor. Part 1 is
for writing a server with Facil; Part 2 is for changing Facil itself. Depth lives
in [`docs/src/`](docs/src/index.md); this file is the map and the rules.

Facil.jl is an HTTP/1.1, HTTP/2, WebSocket, SSE and TLS server for Julia. The sockets,
event loop and parser are [facil.io](https://github.com/boazsegev/facil.io) 0.7
(C, patched); request and response types come from HTTPTypes (`lib/HTTPTypes`, a
pure-Julia port of the Rust `http` crate 1.5.0), which Facil re-exports.

---

# Part 1: Using Facil in an app

## Setup

Facil is not registered and has no prebuilt binary yet, so it needs a C compiler
(`cc`, or set `CC`): the first `using Facil` compiles the C library. Linux and
macOS only, Julia 1.10 or later. On Windows, run inside WSL2 (loading Facil
natively stops with an error).

In an app's project (on Julia 1.13 `Pkg.add(url="https://github.com/aryan-juliahub/Facil.jl")` alone is enough):

```sh
julia --project=. -e 'using Pkg; Pkg.add([PackageSpec(url="https://github.com/aryan-juliahub/Facil.jl", subdir="lib/HTTPTypes"), PackageSpec(url="https://github.com/aryan-juliahub/Facil.jl")])'
```

To work in a clone of this repository:

```sh
git clone https://github.com/aryan-juliahub/Facil.jl
cd Facil.jl
julia --project -e 'using Pkg; Pkg.instantiate(); using Facil'
```

## Smallest server

```julia
using Facil

serve("127.0.0.1", 8080) do req
    Response(StatusCodes.OK, "hello")
end
```

Run it with threads: `julia -t 4 --project hello.jl`. `serve` blocks until Ctrl-C
or SIGTERM. `serve!` takes the same arguments, returns a `Server` at once, and
port `0` picks a free port (`port(server)` tells which).

## Handler contract

| | |
|---|---|
| Input | `req::Request{String}`: `method(req)`, `uri(req)`, `headers(req)`, `body(req)` |
| Output | a `Response` whose body is a `String`, `Vector{UInt8}` or `nothing`; or a plain `String` (sent as 200 `text/plain`) |
| Also valid outputs | what `stream`, `sse`, `sendfile` and `websocket` return |
| Throwing, or returning anything else | 500; logged to stderr once per error type and call site every 10 s. A `MultipartError` is answered with its own status (400, 413, 415) and not logged |
| Routing | branch on `method(req)` and `path(uri(req))`, or use a `Router`: `route!(r, "GET", "/users/:id::Int", f)`, `route_param(Int, req, "id")`, `use!(r, middleware)`, `group!(r, "/api", mw) do g ... end`, `mount!` |
| Query string, path | `query(uri(req))` and `path(uri(req))` are raw. `query_param(req, "q"; default)`, `query_params(req)` and `decoded_path(req)` decode them; `parse_form(req)` reads a URL-encoded body |
| Cookies | `cookies(req)` is a `Dict`; `set_cookie!(res, name, value; ...)`, `delete_cookie!(res, name)`; signed: `set_signed_cookie!(res, name, value, secret)`, `signed_cookie(req, name, secret)` |
| Form with files (`multipart/form-data`) | `form = multipart(req)`: `form.fields` (pairs), `form.files` (`FormFile`: `filename`, `content_type`, `data`), `form["name"]` |
| Sessions | `use!(router, sessions(secret))`, then `session(req)["user"] = "ada"`; values are strings; `secret` is 32 bytes or more |
| Client | `client_address(req)` is `(ip, port)`; `client_certificate(req)` the mutual-TLS PEM or `nothing` |
| Headers Facil sets | `content-length` always; `content-type` when a non-empty body has none (`text/plain; charset=utf-8` for strings, `application/octet-stream` for bytes) |

```julia
using Facil

function app(req)
    m, p = method(req), path(uri(req))
    if m == Methods.GET && p == "/"
        Response(StatusCodes.OK, "home")
    elseif m == Methods.POST && p == "/echo"
        Response(StatusCodes.OK, body(req); headers = [header.CONTENT_TYPE => "application/octet-stream"])
    else
        Response(StatusCodes.NOT_FOUND)
    end
end

server = serve!(app, "127.0.0.1", 8080)
```

## Choices that matter

| Need | Use | Notes |
|---|---|---|
| Handler may block (I/O, locks, waits) | default `inline = false` | Runs on a Julia task. Needs `julia -t N` with N > 1; with one thread handlers run inline regardless. |
| Short, non-blocking handler | `inline = true` | Runs on the reactor thread: cheapest, but one blocking call stalls every connection on that thread. |
| More event-loop threads | `reactors = N` | Process-wide, fixed by the first server; a later server asking for another number throws. |
| Small or medium request body | `Buffer()` (default) | `body(req)` is a `String`. Over `body_in_memory` (16 MiB) gives 413. |
| Large upload, read in the handler | `before_body = head -> Stream()` | Read with `body_chunks(req)` or `body_stream(req)`; a task handler starts when the head arrives. |
| Large upload, fastest | `Stream(on_chunk)` | `on_chunk(bytes)` runs on the reactor; `bytes` is valid only during the call; must not block. |
| Upload to disk | `Spool()` | `body_stream(req)` is an `IOStream` on an unlinked temp file. |
| Large multipart upload | `before_body = head -> Stream()`, then `for part in multipart_parts(req)` | Each `FormPart` is an `IO` read while it uploads: `write(file, part)`. Read a part before the loop moves on. Limits: `max_parts`, `max_files`, `max_field_size`, `max_file_size`, `max_header_size`. Never use `part.filename` as a path: `Facil.safe_filename`. |
| Per-visitor state | `sessions(secret)` middleware | In the signed cookie by default (client-readable, 4096 bytes); `store = MemoryStore()` keeps it in the process. `regenerate!(session(req))` at login, `empty!(session(req))` at logout. Behind a TLS proxy pass `secure = true`. |
| CSRF protection | `use!(router, csrf())` after `sessions` | `csrf_token(req)` goes in a hidden `_csrf` field or the `x-csrf-token` header. `GET` is not checked. |
| Refuse early | `Reject(status)` | 4xx or 5xx only; decided from the `RequestHead` (`head.content_length`, `-1` if chunked). |
| JSON response | `json_response(x; status, headers)` | Writes named tuples, structs, `Dict`s, vectors, strings, numbers, `Bool`, `nothing` into the bytes that are sent; sets `content-type: application/json`. `NaN`/`Inf` throw; invalid UTF-8 becomes U+FFFD. `Facil.json_bytes(x)` gives the bytes alone. Reading JSON needs a package (JSON.jl). |
| Body of unknown length | `stream(req) do io ... end` | Chunked on HTTP/1.1. `write`, `flush`; `isopen(io)` is false once the client left. |
| Server-sent events | `sse(req) do s ... end` | `write_event(s; data, event, id, retry)`, `last_event_id(s)`. Always on its own task. |
| WebSocket | `Facil.is_upgrade(req)` then `websocket(req; on_open, on_message, on_close)` | Callbacks run on the reactor and must not block; `spawn = true` moves them to tasks. `send(ws, msg)` from any thread. `ping_interval = 40` seconds of silence before a ping; `0` for none. Browsers on HTTP/2 open WebSockets as streams (RFC 8441): the request still arrives as `GET` with `upgrade: websocket`, so the same code and `GET` routes serve it; `version(req)` tells which. `http2_websockets = false` turns that off. |
| Fan-out to WebSocket clients | `subscribe(ws, channel)`, `publish(channel, msg)` | No Julia code runs per message. Process-local. |
| HTTPS | `tls = TLSConfig(cert, key; ...)` | Paths or PEM text, checked at construction. `reload!(server; cert, key)` rotates certificates live. |
| HTTP/2 | nothing: on by default (`http2 = false` turns it off) | Same port, same handlers. Browsers get it over HTTPS (ALPN); on plain HTTP `curl --http2-prior-knowledge` or `curl --http2`. `version(req) == Versions.HTTP_2`, `:authority` arrives as the `host` header. Task handlers of one connection run at the same time. `http2_max_concurrent_streams` (100), `http2_max_frame_size`, `http2_initial_window_size`. |
| HTTP/3 | `http3 = true` with `tls` | Off by default. A UDP socket on the listener's port number; HTTP/1.1 and HTTP/2 responses then carry `alt-svc`, which is how browsers and `curl --alt-svc` find it (`curl --http3-only` asks directly). `version(req) == Versions.HTTP_3`. Needs OpenSSL 3.5 (`Facil.http3_available()`), TLS 1.3 and the UDP port open. `http3_max_concurrent_streams` (100), `http3_retry` (`:auto`), `alt_svc_max_age` (86400). `Facil.http3_stats()`. |
| Static files | `public_folder = dir`, or `sendfile(path)` from a handler | ETag, `last-modified`, conditional (`If-None-Match`, `If-Modified-Since`) and single-range requests, `.gz` siblings. `public_folder` denies dotfiles by default (`dotfiles = :serve` to allow; `.well-known` always served), redirects `/dir` to `/dir/`, and takes `static_cache_control` (default `max-age=3600`). `symlinks = :inside` keeps it in the folder. |
| Compression | `compress = true` or `CompressOptions(...)` | zstd, brotli or gzip by `Accept-Encoding`; skips bodies under 1 KiB and non-text types. |
| Short waits, timers | `Facil.sleep(s)`, `every(f, s)`, `Facil.Timer(cb, delay; interval)` | All in seconds (`every(f, 0.1)` is 100 ms). Timed by a C timer thread. |
| Test a handler without a server | `Facil.test_response(app, "POST", "/users/7?x=1", "body"; headers, cookies)` | Returns the `Response` a client would get. `Facil.test_request(...; route_params)` builds the `Request{String}` for one handler. `Request(Methods.GET, "/x")` alone is a `Request{Nothing}`. |
| Shutdown | `close(server; grace = seconds)`, then `wait(server)` | Stops accepting, lets requests finish, sends WebSockets a `1001` close. `serve` does this on SIGTERM with `shutdown_grace` (10 s). |
| Several processes on one port | `Facil.cluster("app.jl", host, port; workers = 4)`; the app passes `listener = Facil.inherited_listener()` to `serve` | Fresh `julia` workers on one listening socket, no `fork`. A dead worker is replaced, SIGTERM drains all, SIGHUP replaces them one by one. Workers share no memory: sessions in a `MemoryStore`, pub/sub and WebSocket broadcasts stay in one worker. |

All `serve!` keywords and their defaults are in the `serve!` docstring
(`src/server.jl`): `max_header_size`, `max_body_size`, `timeout`,
`header_timeout`, `max_pending_output`, `verbose`, `gc_headroom`. An unknown
keyword throws an `ArgumentError` that names the closest valid one.

## Mistakes to avoid

- **`Response(404)` throws** (`Response(::Integer)` is ambiguous). Write
  `Response(StatusCodes.NOT_FOUND)` or `Response(StatusCode(404))`. With a body,
  `Response(404, "gone")` is accepted, but prefer the named constant.
- **Constants live in submodules:** `Methods.GET`, `StatusCodes.OK`,
  `Versions.HTTP_11`, `header.CONTENT_TYPE` (lower-case `header`). There is no
  bare `GET` or `OK`.
- **The method type is `HTTPMethod`.** `Method` is Julia's own reflection type.
- **Never mutate a body after returning it,** or a byte vector after writing it
  to a stream. Bodies are sent without a copy and may still be in flight.
- **Do not block on the reactor:** not in an `inline = true` handler, a WebSocket
  callback (without `spawn = true`), an `on_chunk` function, or a
  `subscribe(f, channel)` callback (without `spawn = true`).
- **`Base.sleep` is coarse** (about 2.5 ms for `sleep(0.001)` on macOS). Use
  `Facil.sleep` in task handlers. Neither belongs in an inline handler.
  `Facil.sleep`, `Facil.Timer` and `Facil.is_upgrade` are not exported; qualify them.
- **Start Julia with threads.** Without `-t N`, task handlers silently become
  inline handlers (`verbose = true` prints a note).
- **Send JSON with `json_response(x)`.** A JSON `String` you built another way
  needs its `content-type` set by you; a `String` body defaults to `text/plain`.
- **For fast JSON, build named tuples or structs, not `Dict{String,Any}`,** and
  join strings with `*` and `string(n)`: `"user$i"` costs three times as much.
- **Do not match WebSocket requests on `CONNECT`.** An HTTP/2 WebSocket
  request is delivered as `GET` with `upgrade: websocket`, like the HTTP/1.1
  one. Test `Facil.is_upgrade(req)`, never the method or a
  `sec-websocket-key` header (HTTP/2 has none).
- **A handler is not interrupted when its client disconnects;** it must ask.
  `isconnected(req)` works in task and inline handlers;
  `token = cancel_token(req)` gives `iscancelled(token)`,
  `wait(token; timeout)` and `on_cancel(f, token)` (the last two in task
  handlers). In `stream` and `sse`, check `isopen` or `cancel_token(io)`.
  Never interrupt a handler task with `schedule(task, e; error = true)`.
- **HTTP/1.1 and HTTP/2; HTTP/3 only with `http3 = true`.** No server push,
  no WebSockets over HTTP/3, no HTTP client, no templates, no authentication.
  A `Host` header is required (400 without it).
- **Worker processes share a port, nothing else.** Under `Facil.cluster`,
  `publish`, a `MemoryStore`, globals and `every` timers are per worker.
- **Session values are strings,** and a session is saved when the handler
  returns: `session(req)["n"] = string(n)`, and no changes inside a `stream`
  or `sse` body. Never write the session secret in the source.
- **HTTP.jl handlers do not port unchanged;** see
  [`docs/src/guide/from-http-jl.md`](docs/src/guide/from-http-jl.md).

## Where the full docs are

| Topic | File |
|---|---|
| Install, first server, tutorial | [`docs/src/getting-started/`](docs/src/getting-started/) |
| One page per feature, each with a tested example | [`docs/src/guide/`](docs/src/guide/) (`handlers`, `requests`, `urls-and-forms`, `cookies`, `sessions`, `responses`, `bodies`, `uploads`, `routing`, `json`, `streaming`, `sse`, `websockets`, `pubsub`, `tls`, `http2`, `static`, `compression`, `cancellation`, `timers`, `errors`, `shutdown`, `security`, `performance`, `testing-handlers`, `testing`, `deployment`, `from-http-jl`, `from-node`) |
| HTTPTypes names, Rust to Julia | [`docs/src/api/httptypes/`](docs/src/api/httptypes/index.md) |
| Limits and what is not included | [`docs/src/reference/limits.md`](docs/src/reference/limits.md) |
| Every keyword and its default | [`docs/src/reference/configuration.md`](docs/src/reference/configuration.md) |
| API reference (docstrings) | [`docs/src/api/`](docs/src/api/index.md), or `?serve!` in the REPL |
| The example programs the docs build runs | [`docs/examples/`](docs/examples/) (checks in `docs/examples/checks/`) |
| Benchmark numbers | [`bench/scoreboard/RESULTS.md`](bench/scoreboard/RESULTS.md) |

---

# Part 2: Changing Facil

## Repo map

| Path | What it is |
|---|---|
| `src/Facil.jl` | Module, exports, `__init__` order. One file per feature beside it. |
| `src/libfjl.jl` | Finds and loads the C library, ABI check, `@gcsafe_ccall`, C struct mirrors. |
| `src/reactor.jl`, `server.jl`, `async.jl` | Reactor lifecycle; `serve!` and the request callback; the task-handler worker pool. |
| `src/request.jl`, `response.jl` | Building a `Request` from C (header tables) and its connection: `client_address`, `client_certificate`, `isconnected`, `on_disconnect`, `cancel_token`. Pinned response bodies. |
| `src/cancel.jl` | `CancelToken`, `iscancelled`, `wait`, `on_cancel`. Pure Julia; setting a token never runs user code on the calling thread. |
| `src/body.jl`, `streaming.jl`, `sse.jl`, `websockets.jl`, `pubsub.jl`, `tls.jl`, `static.jl`, `compress.jl`, `timers.jl`, `signals.jl` | The features named. |
| `src/listener.jl`, `cluster.jl` | `Facil.Listener` (a listening socket `serve!` adopts) and the launcher for several worker processes on one port (`Facil.cluster`, `Facil.inherited_listener`). |
| `src/json.jl` | The JSON writer behind `json_response`, `Facil.json_bytes` and the `Facil.json_value` hook. Pure Julia. |
| `src/testing.jl` | `Facil.test_request` and `Facil.test_response`: handlers tested without a server. Pure Julia. |
| `src/url.jl`, `cookies.jl` | Query, path and form decoding (`query_param`, `decoded_path`, `parse_form`, `percent_decode`); cookie parsing and `set_cookie!`. Pure Julia. |
| `src/router.jl` | `Router`: the route tree, typed and regex parameters, `use!`, `mount!`, `group!`, `cors`, `access_log`. Pure Julia. |
| `src/multipart.jl` | `multipart/form-data`: one pull parser (`MultipartReader`) behind `multipart` and `multipart_parts`, `MultipartError`, `Facil.safe_filename`, `Facil.multipart_body`. Pure Julia; `test/multipart.jl` fuzzes it. |
| `src/signing.jl`, `sessions.jl` | HMAC-SHA256 signing (`Facil.sign`, signed cookies, `Facil.secure_compare`); the `sessions` middleware, `SessionStore` and `MemoryStore`, `csrf`. Pure Julia. |
| `src/precompile.jl` | PrecompileTools workload, including `serve!`'s keyword path. |
| `deps/facil.io` | facil.io at commit `51287473`, unpacked by `deps/fetch_facil.sh`. Not in git (ignored). Never edited. |
| `deps/patches/` | 38 patches, applied in the order of `series` by `apply.sh` to a copy. `README.md` has one row per patch. |
| `deps/shim/` | `fjl_*.c/h`: the C layer Julia calls (`fjl.h` holds `FJL_ABI`, currently 10). `fjl_listener.c` opens listening sockets no reactor owns and passes one to another process. `fjl_async.c` also watches connections for `isconnected` (a timer for paused requests, `fjl_req_client` on demand for inline handlers). `fjl_h2.c` is the HTTP/2 protocol (nghttp2; its 1.52 header is in `deps/shim/nghttp2`), with the WebSocket tunnels of RFC 8441, and `fjl_mux.h` the stream handles it registers. |
| `deps/build_local.jl` | Builds `deps/usr/lib/libfacil_julia.{dylib,so}` from the patched copy plus the shim. `src/libfjl.jl` includes it and runs it when Facil is precompiled. |
| `deps/build_tarballs.jl`, `deps/yggdrasil/` | Packaging for a future `facil_julia_jll`. |
| `lib/HTTPTypes/` | Separate package with its own `Project.toml` and tests. No dependencies; runs on Windows too. |
| `test/*.jl` | Facil suite; `runtests.jl` lists the files. Real servers on fixed ports, checked with `curl` and Node clients. |
| `test/patches/` | Suites that drive the patched facil.io objects directly, without Julia. |
| `bench/scoreboard/` | The Node.js comparison: `rows.json`, `run.sh`, `RESULTS.md`, `chart.py`. |
| `docs/` | Documenter site. `docs/src/assets/bench-*.svg` are generated by `chart.py`. |
| `scripts/linux_smoke.sh` | Build and test on a Linux box or container. |

## Build the C library

```sh
julia --project=. deps/build_local.jl             # no-op when inputs are unchanged
julia --project=. deps/build_local.jl --force --verbose
```

`build_local.jl` hashes the facil.io sources, `deps/patches/`, `deps/shim/`,
itself, the compiler and the OpenSSL paths, and skips the build when the hash
matches. It finds facil.io in `deps/facil.io` when `deps/fetch_facil.sh` put it
there, and otherwise downloads the same pinned tarball into `deps/build/`.

Precompiling Facil runs the same build, and the files in `deps/shim/` and
`deps/patches/` are precompile dependencies, so after editing C the next
`using Facil` rebuilds the library by itself. Run the script by hand to see
compiler output (`--verbose`), or when you switch Julia versions against one
checkout (the library links that Julia's OpenSSL; each version rebuilds it in
place, so do not run two Julia versions against one checkout at once).

The file is not named `deps/build.jl` on purpose: Pkg would run it through
`Pkg.build`, whose sandbox fails on Julia 1.11 to 1.13 for a package with a
`[sources]` path entry (HTTPTypes here). The repository also has no git
submodule, because `Pkg.add(url = ...)` cannot check out a tree that has one.

If a shim change alters a struct or signature Julia mirrors, change both sides
and bump `FJL_ABI` in `deps/shim/fjl.h` and `src/libfjl.jl` together; loading
refuses a mismatch. `Facil.fjl_build_id()` shows the facil.io commit and patch
hash of the loaded library. Needs zlib headers on Linux (`zlib1g-dev`).

## Change facil.io: the patch series

Never edit `deps/facil.io`. To change facil.io behaviour:

1. `deps/patches/apply.sh /tmp/fio` gives a patched copy in `/tmp/fio/lib`
   (it refuses an existing destination, and runs `deps/fetch_facil.sh` first
   when `deps/facil.io` is missing).
2. Copy it, edit the copy, and diff the two trees into
   `deps/patches/NN-short-name.patch` (`diff --git a/lib/facil/... b/lib/facil/...`,
   applied with `patch -p1`).
3. Append the file name to `deps/patches/series` and add a row to
   `deps/patches/README.md`: what it changes and which suite covers it.
4. Add or extend a suite under `test/patches/`, rebuild, run the patch suites
   and the Facil suite.

Add a new patch on top rather than rewriting an earlier one.

## Run the tests

| What | Command | Time |
|---|---|---|
| Facil, full suite | `julia -t 4 --project=. -e 'using Pkg; Pkg.test()'` | about 5 min |
| One file | `julia -t 4 --project=. test/timers.jl` | seconds |
| HTTPTypes | `julia --project=lib/HTTPTypes -e 'using Pkg; Pkg.test()'` | under 1 min |
| Patch suites, all | `test/patches/run.sh <scratch_dir>` | long |
| Patch suites, some | `test/patches/run.sh <scratch_dir> robust upload ws tls fdreuse` | |
| Hang check | `FDREUSE_RUNS=20 test/patches/run.sh <scratch_dir> fdreuse` | about 20 s for one run of each case |
| HTTP/2 against the bare C library | `H2SPEC=/path/to/h2spec test/patches/run.sh <scratch_dir> h2` | about 2 min; builds the shim with AddressSanitizer, covers WebSockets on streams, and skips h2spec when it is not found |
| Docs | `julia -t 4 --project=docs docs/make.jl` | about 3 min; warnings are errors |
| Linux box or container | `scripts/linux_smoke.sh --patches` | |

- The tests need `curl` (built with HTTP/2, as the system one is on macOS
  and Ubuntu), `lsof` and `node` on `PATH`. Most files run alone as
  shown; they bind fixed ports between 3400 and 4049, so run one suite at a
  time per machine.
- **A test file has 15 minutes** in the full suite (`test/watchdog.jl`;
  `FACIL_TEST_FILE_TIMEOUT` in seconds, `0` for no limit). A file still
  running then gets an error thrown into it, so the run goes on and names
  it; one that cannot be interrupted is killed a minute later. A file run
  alone has no limit: wrap it in `timeout`.
- **Julia 1.13.0 and 1.13.1** ship nghttp2 1.67.1, which closes the
  connection for a malformed HTTP/2 request where every other release resets
  the stream. `MALFORMED_ENDS_CONNECTION` in `test/h2_client.jl` and
  `test/http2.jl` picks the expected answer; a new test of a malformed
  request needs both branches.
- **Julia 1.10** ignores `[sources]` in `Project.toml`, so `--project=.` cannot
  find HTTPTypes. Develop both packages into a scratch environment, as CI does:

  ```sh
  julia +1.10 --project=/tmp/ci110 -e 'using Pkg
      Pkg.develop([PackageSpec(path="lib/HTTPTypes"), PackageSpec(path=".")])'
  julia +1.10 -t 4 --project=/tmp/ci110 -e 'using Pkg; Pkg.test("Facil")'
  ```

- **Patch suites** build facil.io with `clang` and need OpenSSL 3 headers:
  set `OPENSSL` to a prefix containing `include/openssl` (on macOS the default
  in `test/patches/env.sh` is a path from the original machine). After
  a build, find one with
  `find deps/build ~/.julia/artifacts -path '*/include/openssl/opensslv.h'`.
  Suites with Node clients read `NODE_MODULES` (default
  `bench/scoreboard/node/node_modules`, which `bench/scoreboard/build.sh` installs).
- **`fdreuse` matters on macOS.** With several reactor threads sharing one
  kqueue, `close()` on a socket could block in the kernel forever, leaving a
  process that ignores even SIGKILL. Patch 18 fixes it by giving each reactor
  thread its own kqueue. Run `fdreuse` (20 runs) after touching anything in the
  reactor, kqueue/epoll, close or wake paths. A run reported as "still running"
  is that hang.

## Threading model and invariants

```
Julia threads                          C threads (pthreads the shim creates)
  handler tasks, worker pool   <-->      reactor thread(s): facil.io event loop
  your code                              timer thread: Facil.sleep, Facil.Timer
        |   fjl_post + wake pipe  --->        |
        |   <--- @cfunction callbacks, uv_async_send
```

- **Reactor threads are not Julia threads.** The shim creates them with
  `pthread_create`; Julia adopts them when a callback first runs. They are in no
  Julia thread pool, and restarting the reactor makes Julia adopt new thread ids,
  so one reactor is kept for the life of the process.
- **Every `@cfunction` callback body is wrapped in `try`/`catch`** and reports
  through `callback_error`, which writes straight to fd 2 (Julia's `stderr`
  needs the event loop). An exception must never unwind into C, and Facil's own
  callbacks never yield or wait on a task while on a reactor thread.
- **A ccall that may block uses `@gcsafe_ccall`** (`src/libfjl.jl`), so a garbage
  collection never waits on it. Its arguments are converted before the call;
  no Julia code may run inside the GC-safe region.
- **Connections are addressed by uuid, never by pointer.** facil.io frees the
  connection object on close; a uuid that is no longer current is ignored. Keep
  `Int` uuids in Julia structs (`WebSocket`, `SSEStream`, `ResponseStream`).
  `http_s*` handles are valid only inside the callback that received them.
- **Julia threads do not touch a connection directly.** They post to the reactor
  with `fjl_post`, which pushes onto a lock-free queue and writes one byte to the
  wake pipe; the reactor drains the queue. A finished task handler goes through
  the resume queue (`fjl_resume`, `fjl_async_done`): only the reactor calls
  `http_resume`, and exactly one of `on_resume` or `on_drop` runs per request.
- **One kqueue per reactor thread on macOS** (patch 18): fd `n` belongs to kqueue
  `n % threads`, and only the owner registers, waits on and closes it. Other
  threads post to the owner's inbox. Linux uses epoll with uuid-tagged events.
- **A request on a multiplexed connection is reached through its stream
  handle, never through the connection's uuid.** An HTTP/2 connection carries
  many requests; each has its own `http_s`, with the vtable in `fjl_h2.c`.
  `fjl_stream_*`, `fjl_body_*` and the client watch take a uuid or a stream
  handle (`fjl_mux.h`) and dispatch on it. New shim code that sends a
  response, reads a body or probes a client goes through them; bytes written
  straight to such a connection's socket land between frames and end it.
  Another multiplexed protocol registers the same `fjl_mux_ops_s`.
- **A WebSocket on an HTTP/2 stream is facil.io's WebSocket protocol on a
  uuid of its own** (patch 36: an unpolled uuid on a placeholder descriptor)
  whose read and write hooks are the two ends of a tunnel in `fjl_h2.c`. The
  hooks run under that uuid's socket lock and take only the tunnel's lock;
  the connection's side never takes the socket lock, and reaches the
  WebSocket with `fio_force_event` or a deferred task. Keep both rules, or
  the two locks deadlock. Everything above the bytes (`fjl_ws.c`,
  `src/websockets.jl`) does not know which transport it has.
- **The nghttp2 session is used only on reactor threads,** under its
  connection's lock. Other threads queue bytes on a stream and a reactor task
  frames them, so no Julia callback runs on a thread that is inside a
  GC-safe ccall.
- **All QUIC state of a server (`fjl_h3.c`) is used only inside tasks that
  hold the protocol lock of its UDP socket:** reading datagrams, timers,
  resumed requests, drain and close all go through `fio_defer_io_task` on
  that uuid. The endpoint's mutex only arbitrates with Julia threads, which
  queue bytes through stream handles and never call back into Julia while
  they hold it. A reactor-side entry point that skipped the protocol lock
  could leave a thread inside a ccall waiting for the mutex while its holder
  waits for the garbage collector.
- **An HTTP/3 request handle outlives its QUIC connection.** Every stream's
  `http_s` points at the UDP socket's protocol, so `http_resume` reaches it
  after the connection has gone; the stream is kept, unreachable, until the
  application lets go of it. Response bytes are kept until the client has
  acknowledged them.
- **TLS is flushed only on reactor threads:** a write from any other thread
  leaves the flush to them. A connection's TLS state is used under its socket
  lock, so HTTPS runs on any number of reactor threads.
- **Anything C holds must stay rooted in Julia:** response bodies are pinned in
  `PINNED` until facil.io's dealloc callback, servers in `LIVE`, posted closures
  in `POSTED`. Use `GC.@preserve` around pointers passed to C.
- **Task handlers run on a small worker pool** (`src/async.jl`) whose idle
  workers wait in C. Do not replace it with a bare `Threads.@spawn` per request.
  A streamed body's handler task, and its reader each time a chunk arrives,
  are handed to that pool too (`submit_quiet`), so a chunk wakes one waiting
  worker rather than Julia's scheduler.

## Benchmarks

Numbers are only meaningful on a quiet machine, so:

- **One benchmark at a time,** and nothing else running: no test suite, no
  build, no second agent. The driver checks idle CPU before each run
  (`--idle-min`, default 90%) and marks a busy run NOISY.
- Never quote a number you did not measure with the scoreboard, and report
  failures as failures.

```sh
bench/scoreboard/build.sh                     # clients, pinned Node packages, payloads, certs
bench/scoreboard/run.sh --list                # the rows
bench/scoreboard/run.sh --rows A1,A4 --runs 3 --side both
bench/scoreboard/run.sh                       # all 100 rows, 3 runs per cell
python3 bench/scoreboard/chart.py data        # results/ + rows.json -> chart_data.csv
python3 bench/scoreboard/chart.py             # chart_data.csv -> docs/src/assets/bench-*.svg
```

`bench/http2/run.py` compares HTTP/2 with Node's `http2` module; it is apart
from the scoreboard, uses port 3710 and needs the same idle machine.

The scoreboard uses ports 3510 (Node) and 3520 (Facil) and kills only the
servers it started. The target for every row is at least 1.0× the fastest Node
option. A row under target is FAIL unless it carries an `exception` reason in
`rows.json`; those **approved exceptions** are listed in
[`docs/src/reference/limits.md`](docs/src/reference/limits.md). Only the maintainer approves a new
exception: do not add one to make a row stop failing. After new results, update
`RESULTS.md`, regenerate the charts with `chart.py`, and keep the README,
`docs/src/reference/benchmarks.md` and `docs/src/reference/limits.md` in step. Details:
[`bench/scoreboard/README.md`](bench/scoreboard/README.md).

## CI

`.github/workflows/CI.yml`, on every push to `main` and every pull request:

| Job | Runs |
|---|---|
| `test` | Julia 1.10 and latest 1.x on `ubuntu-latest`, `macos-latest` (arm64) and `macos-15-intel`: build the library, HTTPTypes tests, Facil tests with `-t 4`. The 1.10 legs use the developed environment above. |
| `httptypes-windows` | HTTPTypes tests on Windows; checks that building and loading Facil fail with the WSL2 message. |
| `patches-linux` | `test/patches/run.sh` with `robust upload ws tls fdreuse`, then `write`: the only run of the epoll, `sendfile` and timerfd paths against the bare C library. |

`BuildTarballs.yml` runs only when started by hand: it builds the
`facil_julia_jll` recipe in `deps/yggdrasil/` with BinaryBuilder and tests Facil
against the result. `CompatHelper.yml` and `TagBot.yml` are the usual package bots.

A run takes about 20 minutes, so batch pushes. Shared runners are slow and
jittery: with `CI=true`, `test/timers.jl` loosens its `Facil.sleep` medians
(1 ms sleep: 4 ms instead of 1.5 ms; 10 ms sleep: 25 ms instead of 11 ms).
Follow that pattern for a timing test: keep the tight local limit and add a
looser one under `CI=true`, rather than loosening it for everyone. Never let a
limit allow a wrong result (a sleep ending early, a lost message).

## Code style

- **Comments: none by default.** Add one only when the code cannot say it; at
  most three lines; say what the code does and the invariant it keeps. No bug
  history and no issue or PR numbers: those go in the commit message.
- **Naming:** Julia functions and keywords in `snake_case`, types in
  `CamelCase`, C shim symbols `fjl_*`, patch files `NN-short-name.patch`.
  HTTPTypes keeps the Rust crate's names (`HeaderMap`, `as_str`, `StatusCodes.NOT_FOUND`).
- **Public API** is what `src/Facil.jl` exports plus documented `Facil.name`
  functions. Give every export a docstring and list it on a page under
  `docs/src/api/`; the docs build fails on an exported docstring that no page
  includes. A documented name that is not exported goes in the `public` list
  in `src/Facil.jl` (HTTPTypes has its own in `src/HTTPTypes.jl`);
  `test/names.jl` fails when the API pages, the exports and the `public`
  lists disagree.
- **No new dependency without need.** Facil depends on HTTPTypes, standard
  libraries, a few JLLs and three small packages; HTTPTypes depends on nothing.
  HTTP.jl is not a dependency and must not become one.
- Check keyword arguments once, when the server starts, with an `ArgumentError`
  that names the keyword.
- A behaviour change comes with a test, and a `CHANGELOG.md` line when users
  can see it.

## Commits

- Subject: short, imperative, saying what changed for the reader
  (`Fix the GC-safe ccall ABI on Julia < 1.12`). A scope prefix where it helps
  (`CI:`, `Benchmarks:`, `Windows:`).
- Body: a few lines on why, wrapped near 72 columns. Measurements and bug
  history belong here, not in code comments.
- Stage only the files you changed (`git add <path>`, never `git add -A`);
  several agents may share the tree.
- Agent-written commits keep the human as author and carry `Agent-Harness`,
  `Agent-Model`, `Agent-Session`, `Agent-Review: unreviewed` and
  `Co-authored-by` trailers, with values supplied by the harness, not guessed.

## Never

- **Never define `FIO_IGNORE_TLS_IF_MISSING`** or build without OpenSSL: the
  server would silently serve plain HTTP on a port the user asked to be HTTPS.
- **Never fork workers.** facil.io starts with `workers = 1`; more would
  `fork()` a Julia process. `Facil.cluster` starts fresh `julia` processes
  that adopt one listening socket instead.
- **Never route HTTP compression through Julia's bundled zlib.** It uses
  libdeflate, zlib-ng, zstd and brotli (JLLs), and runs on the handler's thread.
- **Never edit `deps/facil.io`** or move the pinned commit (in
  `deps/build_local.jl`, `deps/fetch_facil.sh` and the JLL recipe) without
  re-checking every patch.
- **Never add a `deps/build.jl` or a git submodule:** either breaks
  `Pkg.add(url = ...)`.
- **Never call `http_resume`, or use an `http_s*`, from a Julia thread.**
- **Never call an nghttp2 function that 1.52 lacks.** Julia 1.10.0 ships
  1.52; the header in `deps/shim/nghttp2` is that version on purpose. Newer
  options are looked up with `dlsym`, as `h2_setup` does.
- **Never send QUIC `NEW_TOKEN` frames or enable 0-RTT** without a decision
  recorded in the HTTP/3 guide: OpenSSL 3.5's own QUIC client stalls on
  `NEW_TOKEN`, and 0-RTT requests can be replayed.
- **Never move the ngtcp2 version** (`deps/build_local.jl`) without the
  HTTP/3 tests against an independent client: its OpenSSL backend is marked
  experimental upstream.
- **Never stop and restart the reactor** between servers.
- **Never copy a response body "to be safe"** on the send path; the no-copy
  path is deliberate and tested.
- **Never loosen a test, or mark a scoreboard row an exception, to get green.**
- **Never run benchmarks beside other work,** and never start a second test
  suite on the same machine while one is running.
- **Do not create `CLAUDE.md`;** this file is the single entry point.
