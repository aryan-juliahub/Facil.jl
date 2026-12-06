# Facil.jl

[![Docs: dev](https://img.shields.io/badge/docs-dev-blue.svg)](https://aryan-juliahub.github.io/Facil.jl/dev/)
[![CI](https://github.com/aryan-juliahub/Facil.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/aryan-juliahub/Facil.jl/actions/workflows/CI.yml)

An HTTP/1.1, HTTP/2 and (opt-in) HTTP/3 server for Julia built on [facil.io](https://github.com/boazsegev/facil.io).
You write a function from a request to a response; Facil serves it, with
HTTPS, WebSockets, server-sent events, streaming, static files and compression.

```julia
using Facil

serve("127.0.0.1", 8080) do req
    Response(StatusCodes.OK, "hello")
end
```

- **facil.io** (C) does the sockets, the event loop, HTTP/1.1 parsing, static files,
  WebSockets, server-sent events, pub/sub, timers and TLS. HTTP/2 framing is
  [nghttp2](https://nghttp2.org), the copy Julia ships. HTTP/3 is
  [ngtcp2](https://github.com/ngtcp2/ngtcp2) and
  [nghttp3](https://github.com/ngtcp2/nghttp3) on OpenSSL's QUIC interface.
- **HTTPTypes** (pure Julia, in `lib/HTTPTypes`) supplies the request and response
  types. It is a port of the Rust [`http`](https://github.com/hyperium/http) crate,
  version 1.5.0, with the crate's validation rules and tests. Facil re-exports it.
- Facil is the Julia layer between them: handlers, threads, request bodies,
  streaming, compression.

HTTP.jl is not a dependency.

**Documentation: <https://aryan-juliahub.github.io/Facil.jl/dev/>**

| If you are | Start with |
|---|---|
| new to Facil | [Install](https://aryan-juliahub.github.io/Facil.jl/dev/getting-started/install/), [Your first server](https://aryan-juliahub.github.io/Facil.jl/dev/getting-started/first-server/), [Tutorial: a JSON API](https://aryan-juliahub.github.io/Facil.jl/dev/getting-started/tutorial/) |
| coming from HTTP.jl or Node.js | [Coming from HTTP.jl](https://aryan-juliahub.github.io/Facil.jl/dev/guide/from-http-jl/), [Coming from Node.js](https://aryan-juliahub.github.io/Facil.jl/dev/guide/from-node/) |
| looking something up | [API reference](https://aryan-juliahub.github.io/Facil.jl/dev/api/), [Configuration](https://aryan-juliahub.github.io/Facil.jl/dev/reference/configuration/), [FAQ](https://aryan-juliahub.github.io/Facil.jl/dev/reference/faq/) |

## Install

Facil is not registered yet, and the prebuilt C library (`facil_julia_jll`) is not
published. Until then, installing needs a C compiler (`clang` or `gcc`): the first
`using Facil` downloads the pinned facil.io sources (and, for HTTP/3, the
ngtcp2 sources) and compiles the library.

From your own project (Julia 1.10 or later):

```sh
julia --project=. -e 'using Pkg; Pkg.add([PackageSpec(url="https://github.com/aryan-juliahub/Facil.jl", subdir="lib/HTTPTypes"), PackageSpec(url="https://github.com/aryan-juliahub/Facil.jl")])'
```

On Julia 1.13, `Pkg.add(url="https://github.com/aryan-juliahub/Facil.jl")` alone is enough.

To work on Facil itself, clone it:

```sh
git clone https://github.com/aryan-juliahub/Facil.jl
julia --project=Facil.jl -e 'using Pkg; Pkg.instantiate(); using Facil'
```

Julia 1.10 or later on Linux or macOS; CI tests Linux x86_64 and macOS (arm64 and
x86_64). Windows is not supported (the facil.io it pins is POSIX-only): on Windows, run
Facil inside WSL2. HTTPTypes (`lib/HTTPTypes`) is pure Julia and works natively on
Windows. The [install page](https://aryan-juliahub.github.io/Facil.jl/dev/getting-started/install/) covers what can go wrong.

## Quick start

Save the five lines at the top of this page as `hello.jl` and run them with
more than one Julia thread:

```
$ julia -t 4 --project=. hello.jl &
$ curl http://127.0.0.1:8080/
hello
```

`serve` blocks until the server is stopped. `serve!` takes the same arguments
and returns a `Server` at once (`close(server)` stops it; port `0` picks a free
port, which is what tests want). A handler gets a `Request{String}` and returns
a `Response` (body `String`, `Vector{UInt8}` or `nothing`) or a `String`. A
handler that throws gives a 500.

By default a handler runs on a task of Facil's worker pool, on Julia's threads,
so it may block. `inline = true` runs handlers on the event-loop thread instead:
faster, but a handler that blocks then stalls every connection. With one Julia
thread, handlers always run inline. See
[Handlers and concurrency](https://aryan-juliahub.github.io/Facil.jl/dev/guide/handlers/).

A handler can branch on the method and the path itself (or use the built-in
`Router`, see [Routing](https://aryan-juliahub.github.io/Facil.jl/dev/guide/routing/)):

```julia
using Facil

function app(req)
    m, p = method(req), path(uri(req))
    if p == "/"
        m == Methods.GET || return not_allowed("GET")
        Response(StatusCodes.OK, "home\n")
    elseif startswith(p, "/users/")
        m == Methods.GET || return not_allowed("GET")
        id = tryparse(Int, chopprefix(p, "/users/"))
        id === nothing && return Response(StatusCodes.BAD_REQUEST, "bad id\n")
        Response(StatusCodes.OK, "user $id\n")
    else
        Response(StatusCodes.NOT_FOUND, "not found\n")
    end
end

not_allowed(allow) = Response(StatusCodes.METHOD_NOT_ALLOWED, "method not allowed\n"; headers = [header.ALLOW => allow])

serve(app, "127.0.0.1", 8080)
```

WebSockets are accepted from the same handler:

```julia
using Facil

serve("127.0.0.1", 8080) do req
    Facil.is_upgrade(req) || return Response(StatusCodes.UPGRADE_REQUIRED, "WebSocket only";
                                             headers = [header.UPGRADE => "websocket"])
    websocket(req;
              on_open = ws -> send(ws, "welcome"),
              on_message = (ws, msg) -> send(ws, msg),
              on_close = ws -> println("client gone"))
end
```

Every code block in this README is a file in [`docs/examples`](docs/examples),
which the documentation build and the test suite start on a free port and check
with a client.

## What is in the box

| Feature | Guide |
|---|---|
| Task and inline handlers, reactor threads | [Handlers and concurrency](https://aryan-juliahub.github.io/Facil.jl/dev/guide/handlers/) |
| Reading requests, client address, disconnect detection; limits | [Reading requests](https://aryan-juliahub.github.io/Facil.jl/dev/guide/requests/) |
| Query strings, decoded paths, URL-encoded forms; cookies | [Query strings and forms](https://aryan-juliahub.github.io/Facil.jl/dev/guide/urls-and-forms/), [Cookies](https://aryan-juliahub.github.io/Facil.jl/dev/guide/cookies/) |
| Uploads: buffered, streamed, spooled to disk, rejected early | [Request bodies](https://aryan-juliahub.github.io/Facil.jl/dev/guide/bodies/) |
| `multipart/form-data`: forms with files in memory, large uploads streamed part by part, with limits | [Forms with files and uploads](https://aryan-juliahub.github.io/Facil.jl/dev/guide/uploads/) |
| Signed cookies, sessions (cookie or store backed), CSRF tokens | [Sessions](https://aryan-juliahub.github.io/Facil.jl/dev/guide/sessions/) |
| Responses, redirects, headers | [Sending responses](https://aryan-juliahub.github.io/Facil.jl/dev/guide/responses/) |
| Routing without a framework; JSON | [Routing](https://aryan-juliahub.github.io/Facil.jl/dev/guide/routing/), [JSON](https://aryan-juliahub.github.io/Facil.jl/dev/guide/json/) |
| Chunked streaming and server-sent events | [Streaming](https://aryan-juliahub.github.io/Facil.jl/dev/guide/streaming/), [SSE](https://aryan-juliahub.github.io/Facil.jl/dev/guide/sse/) |
| Static files with ETag, `If-Modified-Since`, ranges, `.gz` siblings, cache policy | [Static files](https://aryan-juliahub.github.io/Facil.jl/dev/guide/static/) |
| zstd, brotli and gzip compression | [Compression](https://aryan-juliahub.github.io/Facil.jl/dev/guide/compression/) |
| WebSockets and process-local pub/sub | [WebSockets](https://aryan-juliahub.github.io/Facil.jl/dev/guide/websockets/), [Pub/sub](https://aryan-juliahub.github.io/Facil.jl/dev/guide/pubsub/) |
| HTTPS with SNI, client certificates, live certificate reload | [HTTPS](https://aryan-juliahub.github.io/Facil.jl/dev/guide/tls/) |
| Accurate timers and `Facil.sleep` | [Timers](https://aryan-juliahub.github.io/Facil.jl/dev/guide/timers/) |
| Graceful shutdown on SIGTERM | [Shutdown and signals](https://aryan-juliahub.github.io/Facil.jl/dev/guide/shutdown/) |
| Errors, logging, testing | [Errors](https://aryan-juliahub.github.io/Facil.jl/dev/guide/errors/), [Testing handlers](https://aryan-juliahub.github.io/Facil.jl/dev/guide/testing-handlers/), [Testing end to end](https://aryan-juliahub.github.io/Facil.jl/dev/guide/testing/) |
| systemd, containers, reverse proxies, system images | [Deployment](https://aryan-juliahub.github.io/Facil.jl/dev/guide/deployment/) |
| Several worker processes on one port (`Facil.cluster`), rolling restarts | [Several processes on one port](https://aryan-juliahub.github.io/Facil.jl/dev/guide/cluster/) |
| Tuning and security | [Performance](https://aryan-juliahub.github.io/Facil.jl/dev/guide/performance/), [Security](https://aryan-juliahub.github.io/Facil.jl/dev/guide/security/) |

## Benchmarks

Facil against Node.js v22.23.2 on a 100-row scoreboard, each row against the
fastest Node option for that job (`node:http`, `node:https`, `cluster` for
several cores, uWebSockets.js or `ws` for WebSockets). Apple M5 Pro (15 cores,
macOS), Julia 1.13.0, client and server on one machine over loopback, 3 runs per
cell on a machine checked idle before each run, Facil servers with
`JULIA_NUM_GC_THREADS=4`. Measured 29 November 2026 at `d685ea7`.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/src/assets/bench-throughput-dark.svg">
  <img alt="Dumbbell chart of requests per second for Facil.jl and Node.js on 23 scoreboard rows. Facil is ahead on all 23, from 1.01× to 1.60×." src="docs/src/assets/bench-throughput-light.svg" width="830">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/src/assets/bench-ratio-dark.svg">
  <img alt="Facil ÷ Node ratio for all 100 scoreboard rows, sorted, log scale: 82 rows at or above 1.0×, 2 failing rows (0.80× and 0.55×), and 16 approved exceptions, the lowest being start-up (0.041×) and first request (0.0073×)." src="docs/src/assets/bench-ratio-light.svg" width="830">
</picture>

**82 pass, 2 fail, 16 approved exceptions.** The two failing rows are latency
tails (22 0.80×, 21c 0.55×), where Julia's GC pauses show; 21b-p99 passes
(2.00×) with the server started with `--heap-target-increment=64M`.
The 256 KB WebSocket echo rows (7-c10, 7-c100, 7-c1000) pass at 1.03×, 1.03×
and 1.01× since facil.io patch 29 unmasks on aligned addresses; 7-c1000 is
still close to Node, as are four other rows that pass (A6, A7, A15c, 29). A new connection per request (23a 1.04×, 23b 1.08×) passes since
facil.io patch 30 sends a closing reply and its FIN in one segment. A17 (10,000 keep-alive connections) passes
at 1.46× but is unstable on macOS (1.67×, 0.66×, 0.94× and 1.46× in four
sessions), from loopback stalls that a minimal C server shows too. Memory per
idle WebSocket (A28) is 351 bytes against Node's 639: the 1,653 measured
earlier was garbage from the upgrades not yet collected, and the row now
samples after a full collection on both sides. The exceptions are Julia
start-up, memory and first-request compile time, GC tail latency, task
hand-offs and the macOS WebSocket broadcast row (26 at 0.88×). See Known limits below.

| Row | Facil | Node | Ratio | Verdict |
|---|---|---|---|---|
| A1 Tiny reply, 1 core | 227,856 | 164,839 | 1.38× | PASS |
| A2 150-byte JSON, 1 core | 220,812 | 149,007 | 1.48× | PASS |
| A3 POST echo | 200,890 | 129,989 | 1.55× | PASS |
| A4 100 KB response | 102,752 | 79,854 | 1.29× | PASS |
| A20c Pipelining, depth 16 | 373,910 | 242,160 | 1.54× | PASS |
| A16 Keep-alive, 1,000 connections | 209,003 | 132,794 | 1.57× | PASS |
| 2 Tiny JSON, 4 cores (Node `cluster`) | 185,503 | 179,116 | 1.04× | PASS |
| A27 HTTPS JSON, keep-alive | 139,099 | 123,682 | 1.12× | PASS |
| A12b Upload 64 KB | 108,692 | 70,389 | 1.54× | PASS |
| 27 Streamed gzip, 100 KB JSON | 11,093 | 6,932 | 1.60× | PASS |
| 19a Build a 1 KB JSON response (`json_response`) | 173,265 | 128,711 | 1.35× | PASS |
| 19 Build a 50 KB JSON response (`json_response`) | 15,423 | 11,961 | 1.29× | PASS |
| 17a Handler waits 1 ms (`Facil.sleep`), 100 connections | 85,011 | 56,266 | 1.51× | PASS |
| A29 WebSocket echo 64 B, 100 connections (msgs/s, vs uWebSockets.js) | 270,300 | 264,963 | 1.02× | PASS |
| A19d 100 request headers | 72,052 | 32,665 | 2.21× | PASS |
| A17 Keep-alive, 10,000 connections (unstable on macOS) | 173,886 | 118,918 | 1.46× | PASS |
| A28 Memory per idle WebSocket, 10,000 open (bytes, lower is better) | 351 | 639 | 1.82× | PASS |
| 21c p99.9 at 10k req/s, 10 KB garbage per request (ms, lower is better) | 0.288 | 0.157 | 0.55× | FAIL |
| 25 1 MB upload streamed through a task (requests per CPU-second) | 10,345 | 10,570 | 0.98× | EXCEPTION |
| 12 Start-up to first response (ms, lower is better) | 705 | 29.1 | 0.041× | EXCEPTION |
| 10 Memory, idle (MB, lower is better) | 373 | 50.8 | 0.14× | EXCEPTION |

Requests per second (median of 3 runs) unless noted. Rows come from a full
run on 29 November 2026 at `d685ea7`, a rerun (both sides, 3 runs) of every
row whose verdict changed or whose spread passed 5%, a third run of the four
rows those two disagreed on (A10, A17, 11, A22), and a rerun of 19 rows the
same day after the A28 measurement change and facil.io patch 28 (A14, A16,
A17, A18, A26 to A30, 7-c*, 7b-*, 8, 23a, 23b, 26); 23a and 23b again on
30 November after facil.io patch 30. Rows 19 and 19a
pass since `json_response` (they were 0.19× and 0.53× with a JSON package on
`Dict`s), and A19d since request headers stopped being looked up one by one
(0.98× to 2.21×). Row 25 (30 November, both sides in one session) went from
0.21× to 0.98×: a streamed body's chunks are now read straight into the
chunk's memory, 512 KiB at a time, and each is handed to a waiting pool worker
instead of Julia's scheduler, whose idle threads spun between chunks.

On Apple silicon Julia 1.12 and 1.13 can crash in GC marking with more than one
GC thread, so the [deployment guide](docs/src/guide/deployment.md) recommends
`JULIA_NUM_GC_THREADS=1` there. With one GC thread throughput barely changes
(21b 180,158 against 196,665 req/s) but allocation-heavy tails grow: 21a p99
3.15 ms against 0.22 ms, the longest pause (32) 9.7 ms against 5.4 ms. No
verdict changes.

All 100 rows with min–max ranges are in
[bench/scoreboard/chart_data.csv](bench/scoreboard/chart_data.csv) and
[bench/scoreboard/RESULTS.md](bench/scoreboard/RESULTS.md) (with what changed
since 26 November and the one-GC-thread table); method and caveats in
[docs/src/reference/benchmarks.md](docs/src/reference/benchmarks.md). The charts are drawn by
`python3 bench/scoreboard/chart.py`.

Against HTTP.jl 2.16 there is only a measurement from the validation run, with a
prototype Facil server and `autocannon -c 100 -w 4`: empty reply 236,422 against
52,540 req/s (4.50×), 150-byte JSON 230,452 against 51,619 (4.46×).

## Known limits

- HTTP/1.1 and HTTP/2 (with WebSockets over both), and HTTP/3 with
  `http3 = true` (off by default, new, needs HTTPS and OpenSSL 3.5); no
  server push, and no WebSockets over HTTP/3.
  Linux and macOS only; on Windows use WSL2 (HTTPTypes alone runs
  natively on Windows).
- Not registered yet; installing is `Pkg.add` by URL and needs a C compiler.
- No HTTP client, Redis engine, templates or authentication; sessions are in
  cookies or in one process's memory unless you write a store. Worker
  processes (`Facil.cluster`) share a port, not memory: pub/sub and
  in-memory sessions stay inside each worker. HTTP.jl handlers need porting to HTTPTypes.
- facil.io limits: about 8 KiB per header line and 128 headers (431 above them);
  a `Host` header is required (400 without it).
- On Julia 1.10 and 1.11 the SIGTERM drain cannot finish handlers that wait on
  I/O; Julia 1.12 and later drain every handler.
- `date`, `last-modified` and `connection` are added when absent; Facil always
  sets `content-length`.
- A handler is never interrupted when its client disconnects; it stops when
  it asks: `isconnected(req)`, or `cancel_token(req)` with `iscancelled`,
  `wait` and `on_cancel`.
- Response bodies are sent without a copy and must not be changed afterwards.
- One reactor per process, shared by every server in it.
- Task handlers need more than one Julia thread; with one, handlers run inline.
- A garbage collection pauses request handling, the reactor included.
- Ctrl-C stops `serve` cleanly only at the REPL; use SIGTERM for a running
  script.
- Approved exceptions to the "faster than Node on every row" target (2026-11-25):
  start-up, memory and first request (Julia runtime cost); task handlers at light load and streamed uploads through a task
  (use `inline = true` or `Stream(on_chunk)`, which beat Node); two WebSocket
  rows on macOS; GC tail latency.

The full list, with what happens at each limit, is on the
[Limits](https://aryan-juliahub.github.io/Facil.jl/dev/reference/limits/) page.

## Documentation

The site at <https://aryan-juliahub.github.io/Facil.jl/dev/> is built from `docs/` with Documenter.jl on every push to
`main`. To build it locally:

```sh
julia --project=docs -e 'using Pkg; Pkg.instantiate()'
julia -t 4 --project=docs docs/make.jl
```

The build runs every example program in `docs/examples` against a client, runs
the doctests in the docstrings, and fails on any warning.

Contributors and coding agents: start with [AGENTS.md](AGENTS.md).

## Licence

- Facil.jl: MIT.
- facil.io: MIT, Copyright (c) 2016-2019 Boaz Segev (text in `THIRD_PARTY_NOTICES.md`).
- HTTPTypes.jl: MIT or Apache-2.0, at your option, the same as the Rust `http`
  crate it is ported from (`lib/HTTPTypes/LICENSE-MIT`, `lib/HTTPTypes/LICENSE-APACHE`).
