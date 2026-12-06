# [Limits](@id limits-reference)

This page states plainly what Facil does not do, where its limits are and
what happens at each one. Read it before you commit to Facil for a project;
nothing here is hidden elsewhere.

## Protocol and platform

- **HTTP/1.0, HTTP/1.1 and HTTP/2; HTTP/3 with `http3 = true`.** HTTP/3 is
  off by default, needs HTTPS and OpenSSL 3.5, and is new: see the list
  below and the [HTTP/3 guide](../guide/http3.md).
- **HTTP/3 without** 0-RTT, WebSockets (RFC 9220), WebTransport, QUIC
  datagrams, server push, priorities and trailers. All QUIC connections of a
  server are processed on one reactor thread at a time, whatever `reactors`
  is, and HTTP/3 cannot be served by the workers of `Facil.cluster`. On a host with several
  addresses replies leave from the address the routing table picks, so bind
  the address clients use. `max_pending_output` does not apply. Connection
  migration and QUIC version 2 are ngtcp2's and are not covered by Facil's
  tests. Large responses cost about four times the CPU of HTTP/2 on macOS
  (323 MB/s against 503 MB/s from one connection on loopback), because macOS
  takes one UDP datagram per system call; Linux segmentation offload is used
  when the kernel has it and has not been measured.
- **HTTP/2 without** server push, priorities, trailers, and `Upgrade: h2c`
  for a request that has a body (such a request is answered over HTTP/1.1).
  See [HTTP/2](../guide/http2.md).
- **WebSockets over HTTP/1.1 and over HTTP/2** (RFC 8441). On HTTP/2 each
  WebSocket takes one stream of its connection, counted in
  `http2_max_concurrent_streams`, and one file descriptor on the server.
  Other `CONNECT` protocols get `501`.
- **Linux and macOS only.** On Windows, run Facil inside WSL2. facil.io's
  `0.7.x` branch has a MinGW port meant for development only, without TLS;
  Facil does not use it. See [Platform support](platforms.md).
- **A C compiler is needed to install**, until the prebuilt library is
  published, and the package is not in the General registry yet
  ([Install](../getting-started/install.md)).

## Request limits

| Limit | Default | Over the limit | Connection |
|:--|:--|:--|:--|
| Whole request head | `max_header_size = 32 KiB` | `431` | closed |
| One header line | about 8 KiB (facil.io) | `431` | closed |
| Number of headers | 128 (facil.io) | `431` | closed |
| Request body | `max_body_size = 50 MiB` | `413` | closed |
| Body held in memory by `Buffer()` | `body_in_memory = 16 MiB` | `413` | closed |
| Time to send the request head | `header_timeout = 30 s` | `408` | closed |
| Idle connection | `timeout = 40 s` | closed silently | closed |
| `Host` header | required, for HTTP/1.0 too | `400` | kept |
| Request target or header name that HTTPTypes rejects | | `400` | kept |
| Distinct header names in a `HeaderMap` | 24,576 | [`MaxSizeReached`](@ref) | |

The keyword limits are per server; see [Configuration](configuration.md).

Over HTTP/2 the same keywords apply to each request (stream), and a request
over a limit does not cost the connection:

| Limit (HTTP/2) | Default | Over the limit | Connection |
|:--|:--|:--|:--|
| Request head, as name and value bytes plus 32 per field | `max_header_size = 32 KiB` | `431` | kept |
| Number of header fields | 128 | `431` | kept |
| Compressed request head | 4 × `max_header_size` (at least 64 KiB), in at most 16 `CONTINUATION` frames | `GOAWAY` (`ENHANCE_YOUR_CALM`) | closed |
| Request body | `max_body_size = 50 MiB` | `413`, then the stream is reset | kept |
| Body held in memory by `Buffer()` | `body_in_memory = 16 MiB` | `413` | kept |
| Requests in progress on a connection | `http2_max_concurrent_streams = 100` | `REFUSED_STREAM` | kept |
| WebSockets and requests open on a connection, together | `http2_max_concurrent_streams = 100` | `REFUSED_STREAM` | kept |
| WebSocket request (extended `CONNECT`) with `http2_websockets = false` | | stream reset (`PROTOCOL_ERROR`) | kept (closed on Julia 1.13.0 and 1.13.1) |
| Extended `CONNECT` for another protocol than `websocket` | | `501` | kept |
| Bytes a WebSocket client may send ahead of its handler | `http2_initial_window_size = 1 MiB` | the client waits for the window | kept |
| Frame size | `http2_max_frame_size = 16384` | `GOAWAY` (`FRAME_SIZE_ERROR`) | closed |
| `RST_STREAM` frames | 1000 at once, then 33 per second | `GOAWAY` (`ENHANCE_YOUR_CALM`) | closed |
| `PING`, `SETTINGS`, `PRIORITY`, empty and unknown frames | 1000 at once, then 100 per second | `GOAWAY` (`ENHANCE_YOUR_CALM`) | closed |
| Idle connection, nothing in progress | `timeout = 40 s` | `GOAWAY` | closed |
| `host` header that differs from `:authority` | | `400` | kept |
| Malformed request: no `:authority` and no `host`, an upper-case field name, a `connection` field | | stream reset (`PROTOCOL_ERROR`) | kept (closed on Julia 1.13.0 and 1.13.1) |
| A final status below 200 from a handler | | sent as `500` | kept |

`header_timeout` applies to HTTP/1.1 request heads only; a stalled HTTP/2
connection is closed by `timeout`.

Over HTTP/3 (`http3 = true`) the keywords apply to each request as well:

| Limit (HTTP/3) | Default | Over the limit | Connection |
|:--|:--|:--|:--|
| Request head, as name and value bytes plus 32 per field | `max_header_size = 32 KiB` | `431` | kept |
| Number of header fields | 128 | `431` | kept |
| Request head, decoded | 4 × `max_header_size` (at least 64 KiB) | `CONNECTION_CLOSE` (`H3_EXCESSIVE_LOAD`) | closed |
| Request body | `max_body_size = 50 MiB` | `413`, then `STOP_SENDING` | kept |
| Body held in memory by `Buffer()` | `body_in_memory = 16 MiB` | `413` | kept |
| Requests in progress on a connection | `http3_max_concurrent_streams = 100` | the client cannot open more streams | kept |
| Request-body bytes not yet taken, per stream and per connection | `http3_initial_window_size = 1 MiB`, `http3_connection_window_size = 4 MiB` | the client waits | kept |
| QUIC connections of a server | `http3_max_connections = 10000` | first packets are ignored | |
| Handshakes in progress before clients must prove their address | 64 (`http3_retry = :auto`) | Retry packet | |
| Streams cancelled by the client | 1000 at once, then 33 per second | `CONNECTION_CLOSE` (`H3_EXCESSIVE_LOAD`) | closed |
| Stateless resets and version negotiations sent | 100 per second | the packet is ignored | |
| Nothing received from the client | `timeout = 40 s` | dropped silently | closed |
| `host` header that differs from `:authority` | | `400` | kept |
| Malformed request | | stream reset (`H3_MESSAGE_ERROR`) | kept |

Julia 1.13.0 and 1.13.1 ship nghttp2 1.67.1, which answers a malformed
request with `GOAWAY` (`PROTOCOL_ERROR`) and closes the connection rather
than resetting the stream; see
[Conformance](@ref http2-conformance) in the HTTP/2 guide.

- The `408` is sent to a client that is still trickling its request head when
  `header_timeout` expires. A client that sends part of a head and then
  nothing is closed without a response when the idle `timeout` expires.
- **`path(uri(req))` and `query(uri(req))` are what the client sent**: not
  percent-decoded, not split, not normalised. [`decoded_path`](@ref) and
  [`query_param`](@ref) decode them; `decoded_path` returns `nothing` for an
  encoded `/` or NUL, a bad escape or invalid UTF-8, and does not resolve
  `..` ([Query strings and forms](../guide/urls-and-forms.md)).
- A request line must be `method SP target SP version`: one with a further
  space (`GET /a b HTTP/1.1`) gets a `400`.

### Multipart forms

Limits of [`multipart`](@ref) and [`multipart_parts`](@ref), all keywords of
both; a body over one gets a `413` ([Uploads](../guide/uploads.md)):

| Limit | Default |
|:--|:--|
| Parts in a body | `max_parts = 1000` |
| Files in a body | `max_files = max_parts` |
| One field's value | `max_field_size = 1 MiB` |
| One file | `max_file_size`: none, the body limits above apply |
| Headers of one part | `max_header_size = 8 KiB` |
| Boundary | 1 to 70 characters (RFC 2046) |

## Response behaviour to know about

- **Every status from 100 to 999 is sent as given**, with HTTPTypes'
  `canonical_reason` as the reason phrase, or `Unknown` for a code that has
  none (`299`, `599`).
- **`1xx`, `204` and `304` responses are sent without a body** and without
  `content-length` or a default `content-type`, even when the `Response` has
  a body. Other headers are sent as set.
- **`date` and `connection` are added** to every response that does not set
  them, streamed ones and event streams included. **`last-modified` is added**
  to every non-streamed one: it is the time of the response, which tells
  caches the content just changed; set your own `last-modified` or
  `cache-control` on anything you want cached.
- **`content-length` and `transfer-encoding` are set by Facil.** Values you
  set are ignored.
- **A `204` or `304` response keeps a body if you give it one.** Do not give
  it one.
- **Response bodies are sent without a copy.** Do not change a `Vector{UInt8}`
  after returning it from a handler or writing it to a stream.
- **Each `write` to a streamed response is one chunk on the wire.**
- **Over HTTP/2** `connection`, `keep-alive`, `transfer-encoding` and
  `upgrade` headers of a response are dropped, a body of unknown length is
  sent as DATA frames without `transfer-encoding`, and a streamed body that
  fails resets its stream instead of closing the connection.
- **A streamed response keeps the connection** for the next request on
  HTTP/1.1, pipelined ones included, unless the client or the handler sent
  `connection: close` or the body function threw. To an HTTP/1.0 client it
  ends by closing the connection.
- After an event stream ([`sse`](@ref)) the connection is closed; over
  HTTP/2 only its stream ends. An event
  stream has no end marker, and `EventSource` reads a close as the end.

## Handlers, threads and the reactor

- **One reactor per process**, shared by every server. `reactors` is fixed by
  the first server started.
- **Task handlers need more than one Julia thread.** With `julia -t 1` every
  handler runs inline on the reactor thread, whatever `inline` says.
- **Anything that runs on the reactor thread must not block**: inline
  handlers, `before_body`, `Stream(on_chunk)`, WebSocket callbacks without
  `spawn = true`, `subscribe(f, channel)` callbacks without `spawn = true`.
  One that blocks stalls every connection on that thread.
- **Cancellation is cooperative.** A handler whose client goes away is never
  interrupted: it runs to the end and its result is discarded, unless it
  checks for itself and stops (see
  [Stopping work when the client leaves](../guide/cancellation.md)):
  - A task handler can ask [`isconnected`](@ref), check or wait on its
    [`cancel_token`](@ref), or register [`on_disconnect`](@ref). The
    connection is checked every 200 ms once something watches it, so a close
    is seen within about half a second, not at once.
  - An **inline handler is told only when it asks**: `isconnected` and
    [`iscancelled`](@ref) look at the connection on each call (one system
    call). Nothing can run beside it, so `on_disconnect` does nothing, a
    token cannot be waited on, and over HTTP/2 a reset of the handler's own
    stream is not seen (the end of the connection is).
  - TCP does not tell a client that closed from one that only shut down its
    write side (a half-close) and still waits for the answer. For an HTTP/1.1
    request Facil sends one `100 Continue` interim response to find out: a
    closed client answers it with a reset. **HTTP/1.0 and upgrade requests**
    cannot be sent one, so for them only a reset or a server-side close
    counts as gone; a client that sent its FIN is treated as still there.
  - Over HTTP/2 a client can cancel one request and keep the connection:
    that counts as gone too. A request cancelled before its handler started
    never reaches the handler.
  - Streamed responses and event streams notice through `isopen` and
    `cancel_token(io)`, at once. A body function that runs on the reactor
    thread (an inline server without `spawn = true`) notices at its next
    write over HTTP/1.1, and over HTTP/2 not before it returns. See
    [A client that goes away](../guide/handlers.md#A-client-that-goes-away).
- **Garbage collection pauses request handling.** A collection stops every
  thread, the reactor included. See
  [Performance tuning](../guide/performance.md) for sizes and remedies.
- **On Julia 1.10 and 1.11 the SIGTERM drain does not finish handlers that
  are waiting on I/O.** There Julia's event loop no longer runs after the
  signal, so a handler waiting on a socket, a process or `Base.sleep` is lost
  after the grace period, and on 1.10 other handlers are not reliable
  either. Call `close(server; grace)` before stopping the process. Julia 1.12
  and later drain every handler. See
  [Shutdown and signals](@ref shutdown-drain-io).
- **Ctrl-C stops `serve` cleanly only at the REPL.** In a script Julia prints
  its interrupt report first; under `julia -e`, or with
  `Base.exit_on_sigint(false)`, Ctrl-C does not stop the server at all. Use
  SIGTERM. See [Shutdown and signals](../guide/shutdown.md).

## Static files

Behaviour of `public_folder` and [`sendfile`](@ref):

- `cache-control: max-age=3600` by default. `static_cache_control` changes
  it (or drops it) for `public_folder` files; a file from `sendfile` always
  gets `max-age=3600`.
- `If-None-Match` and `If-Modified-Since` are honoured; when both are sent,
  `If-None-Match` decides.
- One byte range is served (`206`); a request for several ranges gets the
  whole file (`200`).
- `public_folder`: a directory with an `index.html`, asked for without its
  trailing slash, gets a `301` to the path with the slash.
- `public_folder`: paths with a part that starts with a dot are not served
  by default (`dotfiles = :deny`), except under `/.well-known`. Symbolic
  links are followed by default, including links that point outside the folder
  (`symlinks = :inside` stops that).
- The `etag` is derived from size and modification time, not the content.

See [Static files](../guide/static.md).

## Not included

- **A small router.** [`Router`](@ref) has literal, `:name`, typed
  (`:id::Int`, `:id::UUID`), regex (`:year([0-9]{4})`), `*` and `**`
  segments, middleware, groups, mounting and a CORS helper
  ([Routing](../guide/routing.md)). It has no named routes or URL
  generation, no per-host routing, and a regex cannot span `/`.
- **No templates.** A handler returns a string; build HTML with a package
  such as [Mustache.jl](https://github.com/jverzani/Mustache.jl),
  [HypertextLiteral.jl](https://github.com/JuliaPluto/HypertextLiteral.jl)
  or [OteraEngine.jl](https://github.com/MommaWatasu/OteraEngine.jl).
- **No authentication, password hashing or rate limiting.** Sessions, signed
  cookies and CSRF tokens are included
  ([Sessions](../guide/sessions.md)); who a user is and how they prove it is
  yours ([Security](../guide/security.md)).
- **Cookies are signed, not encrypted.** A cookie session's data is readable
  by the client and limited to 4096 bytes; session values are strings.
  [`MemoryStore`](@ref) is the only store included: it is per process and
  lost on restart. A database or Redis store is a
  [`SessionStore`](@ref) subtype you write.
- **Multipart is `multipart/form-data` only** ([Uploads](../guide/uploads.md)):
  no `multipart/mixed` or `multipart/byteranges` bodies, no nested multipart,
  and no `content-transfer-encoding` decoding (browsers do not use it).
  Of the charsets a part can declare, ISO-8859-1 is converted to UTF-8 and
  the others are left as sent. Percent escapes in file names (`%22`) are
  kept as sent.
- **No HTTP client.** Use `Downloads` (bundled with Julia) or HTTP.jl as a
  client.
- **Worker processes share a port and nothing else.**
  [`Facil.cluster`](@ref) runs several processes on one listening socket
  ([guide](../guide/cluster.md)); nothing is forked, each worker is a full
  Julia process, and sessions in a [`MemoryStore`](@ref), pub/sub and
  WebSocket broadcasts stay inside the worker they happen in.
- **Pub/sub is local to the process.** facil.io's Redis engine is not wrapped.
- **Existing HTTP.jl handlers and routers do not plug in.** They need porting
  to HTTPTypes; see [Coming from HTTP.jl](../guide/from-http-jl.md).

## Where Facil is slower than Node.js

The project's target is at least 1.0× Node.js on every row of the
[scoreboard](benchmarks.md). These rows are under it and are listed as
exceptions:

| Rows | What | Why |
|:--|:--|:--|
| 10, 10-sysimg, 11 | Memory, idle and with 10,000 connections | The Julia runtime: about 370 MB idle against Node's 50 MB |
| 12, 12-sysimg, 12-json, 13, 13-sysimg, 13-json | Start-up and first request | Julia start-up and compilation: 0.71 s to first response, 0.27 s for a first request |
| 25 | 1 MB upload streamed through a task | 0.98× since 30 November (0.21× before). The reactor's socket reads are about two thirds of the server's CPU, and each chunk is still handed to a worker thread; `Stream(on_chunk)` avoids the hand-offs |
| 31-p99, 31-cpu | Task handler at a light 10,000 req/s | Two thread crossings per request; `inline = true` avoids them |
| 26 | WebSocket broadcast to 10,000 subscribers | macOS socket memory. On a Linux runner both servers deliver the whole offered load (1.00×) |
| 21a-p99, 21a-p999, 32 | Tail latency and longest pause at 10,000 req/s | Julia GC pauses |

Two more rows fail: two latency tails, at a light load and with 10 KB of
garbage per request (0.80×, 0.55×). They are listed on the
[benchmarks](benchmarks.md#Failing-rows) page. Row A17 (10,000 keep-alive
connections) passes but is unstable on macOS, from loopback stalls that a
minimal C server shows too. The verdicts are the ones measured on macOS. A
subset of the rows (A17, 1, 2, 7-c10 to 7-c1000, 23a, 23b, 26) was also run
on a Linux GitHub runner on 30 November; those numbers are indicative, and
are in `bench/scoreboard/RESULTS.md` under "Linux (GitHub Actions)".
