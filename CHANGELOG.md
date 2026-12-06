# Changelog

## Unreleased

First version. Nothing has been released or registered yet.

> **Behaviour change:** `public_folder` no longer serves dotfiles by default.
> `dotfiles = :deny` is now the default: a path with a part that starts with
> a dot (`/.env`, `/.git/config`) reaches the handler as if the file did not
> exist, except under `/.well-known`. Pass `dotfiles = :serve` for the
> earlier behaviour.

> **Behaviour change:** `every(f, seconds)` takes its period in seconds, like
> `Facil.sleep`, `Facil.Timer` and `Base.Timer`. It took milliseconds before,
> so `every(f, 100)` must become `every(f, 0.1)`. Nothing warns about an old
> call: `every(f, 100)` now means every 100 seconds.

> **Behaviour change:** servers answer HTTP/2 as well as HTTP/1.1. An HTTPS
> server now offers `h2` before `http/1.1` through ALPN, so browsers and
> `curl` switch to HTTP/2; a plain-HTTP request with `Upgrade: h2c` is
> upgraded (it got a `400` before), and a connection that opens with the
> HTTP/2 preface is served instead of closed. Pass `http2 = false` to keep a
> server on HTTP/1.1.

### HTTP/3

- `serve!(...; tls, http3 = true)` also serves HTTP/3 (RFC 9114) over QUIC,
  on a UDP socket of the listener's port number. Off by default. The same
  handlers run: `version(req)` is `Versions.HTTP_3`, and the Router,
  `public_folder`, `sendfile`, `stream`, `sse`, request-body modes,
  compression, `isconnected`, `client_address` and `client_certificate` work
  as on the other protocols.
- HTTP/1.1 and HTTP/2 responses of such a server carry
  `alt-svc: h3=":port"; ma=86400`, which is how browsers and
  `curl --alt-svc` find it. `alt_svc_max_age` sets the lifetime; `0` sends
  none. A handler's own `alt-svc` replaces it.
- Keywords `http3` (`false`), `http3_max_concurrent_streams` (100),
  `http3_initial_window_size` (1 MiB), `http3_connection_window_size`
  (4 MiB), `http3_max_connections` (10000), `http3_retry` (`:auto`) and
  `alt_svc_max_age` (86400). `Facil.http3_stats()` and
  `Facil.http3_available()`.
- Needs HTTPS, TLS 1.3 and OpenSSL 3.5 or newer (Julia 1.13 ships it; older
  Julia versions get it from the package manager). With an older OpenSSL the
  C library is built without HTTP/3 and `http3 = true` throws.
- The certificates, `sni`, client certificates and `reload!` of the
  `TLSConfig` apply to QUIC handshakes as well.
- `close(server; grace)` sends `GOAWAY`, lets requests in progress finish
  and closes each connection after its last stream. A client that goes
  silent is dropped after `timeout`; a connection with a handler or an open
  stream is kept alive with `PING`.
- Address validation: the QUIC amplification limit, Retry packets
  (`http3_retry`: under load, always or never), version negotiation and
  stateless reset. 0-RTT is off and `NEW_TOKEN` is not sent.
- A malformed request resets its stream (`H3_MESSAGE_ERROR`); a request head
  over `max_header_size` gets `431`, four times over ends the connection; a
  body over `max_body_size` gets `413` and `STOP_SENDING`; more than 1000
  cancelled streams at once, or 33 per second after, end the connection
  (`H3_EXCESSIVE_LOAD`).
- Not included: 0-RTT, WebSockets over HTTP/3 (RFC 9220), WebTransport, QUIC
  datagrams, server push, priorities, trailers, QUIC work on several reactor
  threads at once (`reactors = N` is allowed; the QUIC connections share one
  thread at a time), HTTP/3 with `listener` or `Facil.cluster`, replies from the address a packet was sent to on a multi-homed
  wildcard bind, and `max_pending_output`.
- QUIC is ngtcp2 1.26, fetched as a pinned tarball and compiled into the C
  library; framing is nghttp3 (`nghttp3_jll`, a new dependency).
- Tested with `curl` 8.23, Chrome 158 (QUIC forced for the origin), aioquic
  1.2 and OpenSSL 3.5's QUIC client; `test/http3.jl` runs the curl and
  aioquic clients when they are installed (`FACIL_H3_CURL`,
  `FACIL_H3_PYTHON`) and skips them otherwise.
- Against the same server's HTTP/2 with `curl` on loopback (`bench/http3`,
  macOS): 1 MiB responses at 323 MB/s against 503 MB/s and four times the
  CPU per megabyte (85% of it in `sendto`, one call per datagram); 5 MB
  uploads at 517 MB/s against 456 MB/s; 13-byte replies on one connection at
  44,128 against 37,598 requests per second. Verified on macOS only: the
  Linux paths have not been built or run.

### Several processes on one port

- `Facil.cluster(script, host, port; workers = N)` runs N Julia processes
  that serve one port together, the counterpart of Node's `cluster`. The
  launcher opens the listening socket and starts each worker as a fresh
  `julia` process that adopts it (nothing is forked). It replaces a worker
  that ends, forwards SIGTERM so that every worker drains, and on SIGHUP
  replaces the workers one at a time without refusing a connection.
  `Facil.cluster!` returns a `Facil.Cluster` instead of blocking
  (`Facil.restart!`, `Facil.worker_pids`, `close`).
- `serve` and `serve!` take `listener`, a `Facil.Listener`: a socket that is
  already listening, served instead of binding an address.
  `Facil.inherited_listener()` is the launcher's socket in a worker and
  `nothing` elsewhere, so one program runs both ways;
  `Facil.open_listener(host, port)` and `Facil.Listener(fd)` make one by
  hand (a launcher of your own, systemd socket activation).
  `Facil.worker_id()` is the worker's number.
- Workers share the port and nothing else: pub/sub, WebSocket broadcasts and
  sessions in a `MemoryStore` stay inside one worker. See the new guide,
  "Several processes on one port".
- facil.io patch 38 (`fio_listen` adopts a listening socket) and shim ABI 8.

### HTTP/2

- Every server answers HTTP/2 (RFC 9113) beside HTTP/1.1 on the same port:
  by ALPN (`h2`) on HTTPS, by prior knowledge and by `Upgrade: h2c` on plain
  HTTP. An upgrade request with a body stays on HTTP/1.1.
- The same handlers run for both. `version(req)` is `Versions.HTTP_2`,
  `:authority` arrives as the `host` header, split `cookie` fields are joined,
  and `connection`, `keep-alive`, `transfer-encoding` and `upgrade` response
  headers are dropped.
- Requests on one connection run at the same time on a server with task
  handlers. Streamed responses, event streams, `sendfile`, `public_folder`,
  compression and every `before_body` choice work per stream.
- Flow control is tied to the existing back-pressure: `write` on a streamed
  response blocks at its `high_water` while the client's window is closed,
  and a `Stream()` upload gets window only as its handler reads.
- A cancelled request (`RST_STREAM`) that has not started never reaches the
  handler; for one that is running, `isconnected` turns `false`. A response
  given before the request body has arrived resets the stream with
  `NO_ERROR` and keeps the connection.
- `close(server; grace)` sends `GOAWAY` and lets streams in progress finish.
  An idle connection is closed with `GOAWAY` after `timeout`; a connection
  with a handler or an open stream gets a `PING` instead.
- Keywords `http2` (default `true`), `http2_max_concurrent_streams` (100),
  `http2_max_frame_size` (16384), `http2_initial_window_size` (1 MiB) and
  `http2_connection_window_size` (4 MiB). `max_header_size` is announced as
  the header list size; a larger request head gets `431` and keeps the
  connection.
- Floods end the connection with `GOAWAY` (`ENHANCE_YOUR_CALM`): rapid reset
  (1000 `RST_STREAM` at once, 33 per second after), `CONTINUATION` (16 frames
  per head), `PING`, `SETTINGS`, `PRIORITY`, empty and unknown frames (1000
  at once, 100 per second), and HPACK bombs (four times `max_header_size`).
  A reader that never opens its window is dropped by `max_pending_output`.
- WebSockets over HTTP/2 (RFC 8441): the server announces
  `SETTINGS_ENABLE_CONNECT_PROTOCOL` and accepts a `CONNECT` with
  `:protocol: websocket` on a stream, which is what a browser sends once it
  has an HTTP/2 connection to the server. Handlers do not change: the
  request arrives as `GET` with `upgrade: websocket`, so `websocket(req)`,
  `Facil.is_upgrade(req)` and Router routes for `GET` serve both forms, and
  `version(req)` tells them apart. Callbacks, `spawn = true`, `send`,
  `subscribe`/`publish`, `ping_interval`, `deflate`, subprotocols, close
  codes and `max_message_size` work as over HTTP/1.1; back-pressure follows
  the stream's flow control in both directions. `close(server; grace)` sends
  such WebSockets a `1001` close and the connection a `GOAWAY`. Another
  `:protocol` gets `501`. `http2_websockets = false` turns it off (browsers
  then use HTTP/1.1 for WebSockets). `Facil.http2_stats().websockets` counts
  them.
- Not included: server push, priorities, trailers.
- h2spec 2.6.0 passes 145 of 146 cases over TLS and 144 on a plain port; the
  [HTTP/2 guide](docs/src/guide/http2.md) names the two.
- Framing is nghttp2, the library Julia ships (`nghttp2_jll`); Facil gains
  that dependency and no other.
- On Julia 1.13.0 and 1.13.1 a malformed HTTP/2 request (no `:authority`
  and no `host`, an upper-case field name, a WebSocket request with
  `http2_websockets = false`, ...) closes its connection with `GOAWAY`
  (`PROTOCOL_ERROR`) instead of resetting its stream: those two releases
  ship nghttp2 1.67.1, and nghttp2 1.67.0 to 1.68.1 do that. Use Julia
  1.13.2 or later of the 1.13 series. The tests expect either answer by
  the nghttp2 version loaded.
- The Router (typed and regex parameters, `group!`, middleware, `cors`),
  `public_folder`, multipart forms, sessions, signed cookies, CSRF, `HEAD`
  and bodiless responses are tested over HTTP/2 against their HTTP/1.1
  answers (`test/http2_features.jl`), with several reactor threads and with
  both protocols under load on one port.
- Against Node's `http2` module (`bench/http2`, loopback, macOS): 1.29× to
  2.95× the requests per second with inline handlers and 1.17× to 2.06× with
  task handlers, for 13-byte and 100 KB replies on 1 to 100 connections with
  1 to 100 streams each. On a plain connection a body of 4 KiB or more is
  sent without a copy.

### Security

- `public_folder` checks request paths more strictly: a path that does not
  start with `/`, or that has `.` or `..` as its last part, is no longer
  looked up in the folder and goes to the handler instead. Before, some such
  request targets could be answered with a file from outside the folder.
  Servers with `symlinks = :inside` were not affected. facil.io patch 33.
- A `HEAD` request for a `public_folder` file that has a `.gz` sibling, from
  a client that accepts gzip, crashed the server process. It now gets the
  head the `GET` gets, with `content-encoding: gzip`. HTTP/1.1 and HTTP/2
  were both affected. A `HEAD` for a file of unknown type now also carries
  the `application/octet-stream` its `GET` does. facil.io patch 35.

### Server

- `serve` (blocking) and `serve!` (returns a `Server`), with `close`, `wait`,
  `isopen` and `port`. Port 0 picks a free port.
- Handlers take an HTTPTypes `Request{String}` and return a `Response` or a
  `String`. A handler that throws gives a 500; errors are logged once per type
  every 10 seconds. Requests HTTPTypes rejects get a 400.
- Task handlers by default (`inline = false`), inline handlers on the reactor
  thread with `inline = true`; handlers run inline when Julia has one thread.
- `reactors = N` reactor threads, shared by every server in the process.
- Response bodies are sent without a copy (headers and body in one `writev`).
- HEAD is answered with headers only.
- Limits: `max_header_size`, `max_body_size`, `body_in_memory`, `timeout`,
  `header_timeout` (408), `max_pending_output` (slow readers are disconnected).
- Request bodies chosen per request with `before_body`: `Buffer`, `Stream`
  (with `body_chunks`, `body_stream` or an `on_chunk` callback), `Spool`,
  `Reject`.
- Graceful shutdown with `close(server; grace)`; SIGTERM drains servers run with
  `serve` (`shutdown_grace`).
- `Facil.sleep` and `Facil.Timer` / `every`, timed by a C timer thread.
- Streaming responses with `stream` (chunked on HTTP/1.1, keep-alive kept:
  the next request on the connection, pipelined or not, is served after the
  last chunk, over plain HTTP and HTTPS).
- Server-sent events with `sse`, `write_event`, `last_event_id`.
- Streamed responses and event streams carry a `date` header, like the others.
- A client that closes while a streamed response or event stream is waiting
  for it to read is dropped at once, with the response's queued buffers;
  before, a reset seen on a write was ignored and the connection was held
  until `timeout` (patch 28).
- Compression with `compress = true` or `CompressOptions`: zstd, brotli and gzip
  (libdeflate, zlib-ng for long streams), also for streamed responses.
- WebSockets with `websocket`: callbacks on the reactor or on tasks, `send` from
  any thread, close codes, message size limit, UTF-8 check, permessage-deflate,
  subprotocols.
- `websocket(req; ping_interval = 40)`: seconds an idle WebSocket waits before
  it is pinged (`1` to `255`), per connection; `0` sends no pings and never
  closes a silent connection. Needs patch 27 and shim ABI 4.
- Pub/sub with `subscribe`, `unsubscribe` and `publish`; WebSocket subscribers
  receive shared frames without Julia code per message; slow-subscriber policies.
- HTTPS with `TLSConfig` (chains, encrypted keys, SNI, protocol range, ciphers,
  client certificates) and `reload!` for certificate rotation.
- HTTPS on several reactor threads: `tls` together with `reactors = N` is
  accepted (it threw an `ArgumentError` before). HTTP/1.1, HTTP/2 and
  WebSockets over TLS are tested on 2, 4 and 8 reactor threads
  (`test/tls_reactors.jl`). Needs patch 37.
- Callbacks precompiled with PrecompileTools.

#### Requests: queries, forms, cookies, the client

- Query strings, paths and forms: `query_param`, `query_params`,
  `decoded_path` (returns `nothing` for `%2F`, `%00`, bad escapes or invalid
  UTF-8), `parse_form`, `parse_query`, `percent_decode` and `percent_encode`.
  WHATWG `URLSearchParams` rules; the names do not clash with URIs.jl's.
- Cookies: `cookies(req)` (RFC 6265 lenient parsing, first value wins),
  `set_cookie!` with `Path`, `Domain`, `Max-Age`, `Expires`, `Secure`,
  `HttpOnly`, `SameSite`, `Partitioned`, and `delete_cookie!`. Invalid names,
  values and attribute combinations throw an `ArgumentError`.
- The client of a request: `client_address(req)` gives `(ip, port)` (IPv4 and
  IPv6, HTTP and HTTPS, captured when the request arrives) and
  `client_certificate(req)` the PEM certificate of a mutual-TLS client.
- A task handler can learn that its client left: `isconnected(req)` and
  `on_disconnect(f, req)`, within about half a second (the connection is
  checked every 200 ms while watched). A half-close is told apart from a close
  with one `100 Continue` interim response on HTTP/1.1; for HTTP/1.0 and
  upgrade requests only a reset counts.
- `isconnected(req)` also works in inline handlers: each call looks at the
  connection (one system call), with the same `100 Continue` probe. It was
  always `true` there before.
- Cancel tokens: `cancel_token(req)` returns a `CancelToken` that is set when
  the client goes away, with `iscancelled(token)`, `wait(token; timeout)` and
  `on_cancel(f, token)`. Over HTTP/2 a reset stream sets only its own
  request's token. `cancel_token(io)` does the same for a streamed response
  or event stream, and a request's token carries over to the stream that
  answers it. Handlers are never interrupted; see the new guide
  "Stopping work when the client leaves".

#### Testing handlers

- `Facil.test_request(method, target, body = ""; headers, cookies,
  route_params)` builds the `Request{String}` the server would pass (body
  `""` when there is none), and `Facil.test_response(handler, method, target,
  body; ...)` calls a handler or a `Router` with it and returns the response a
  client would get: a `String` result becomes a `200`, and `content-length`
  and the default `content-type` are set. Both also take a request built by
  hand (`Request{Nothing}`, byte bodies) and convert it. Guide page "Testing
  handlers". `parse_form`, `body_stream` and `body_chunks` take a request
  built without a body (`Request{Nothing}`) as an empty one instead of
  throwing a `MethodError`.

#### Names

- Documented names that are not exported are declared `public` on Julia 1.11
  and later, in Facil (`Facil.sleep`, `Facil.Timer`, `Facil.is_upgrade`,
  `Facil.json_bytes` and the others on the API pages) and in HTTPTypes
  (`HTTPTypes.Error`, `get_ref`, `standard_header`, `standard_index`,
  `STANDARD_HEADER_TABLE`, `unchecked`, `uri_from_target`). Julia 1.10 loads
  both packages as before. Facil re-exports only what HTTPTypes exports.

#### Forms with files, sessions, signed cookies

All of this is pure Julia: no change to the C library or its ABI, and no new
dependency beyond the `Random` standard library.

- `multipart(req)` parses a `multipart/form-data` body into a
  `MultipartForm`: `form.fields` (pairs, as `parse_form` gives) and
  `form.files` (`FormFile`s with `filename`, `content_type`, `data`).
  `multipart_parts(req)` iterates the parts as `FormPart`s, each an `IO`;
  with a streamed request body (`before_body = head -> Stream()`) a part is
  read from the connection while it uploads, so a file of any size passes
  through a few megabytes of memory. Both take `max_parts`, `max_files`,
  `max_field_size`, `max_file_size` and `max_header_size`, and also parse a
  string, bytes or an `IO` given with its `content-type`.
- The parser is strict: CRLF line ends, one `content-disposition: form-data`
  with one `name` per part, no control characters or folded lines in part
  headers. It reads `filename*=UTF-8''...` (RFC 5987), reads names that are
  not valid UTF-8 as ISO-8859-1, honours `_charset_` and a part's ISO-8859-1
  charset, and strips the directory from file names. Its boundary scan is
  linear in the size of the body for any input. Fuzzed with generated and
  damaged bodies under every chunking.
- `bench/multipart/run.sh` measures the parser against busboy 1.6.0 (the
  parser under multer). Fed from memory in 64 KiB pieces, `multipart_parts`
  read 7,772 to 8,762 MiB/s and busboy 3,877 to 4,617 (1 MiB and 100 MiB
  bodies, random bytes and text); real 100 MiB uploads with `curl -F` over
  loopback ran at 4,755 MiB/s against 3,680 for Node with busboy, and 1 MiB
  uploads at 2,277 against 2,106 (Apple M5 Pro, 5 December 2026, medians
  of three runs).
- `MultipartError` carries the status to answer with (`400`, `413` or
  `415`). **A `MultipartError` that leaves a handler is answered with that
  status instead of a `500`**, and is not logged.
- `Facil.safe_filename(name)` makes a client's file name safe to create in a
  directory; `Facil.multipart_body(parts)` builds a body for tests.
- Signed cookies: `set_signed_cookie!(res, name, value, secret)` and
  `signed_cookie(req, name, secret)`, HMAC-SHA256 over the value and the
  cookie's name, compared in constant time. A vector of secrets rotates
  them: the first signs, all verify. `Facil.sign` and `Facil.unsign` do the
  same for values outside cookies, `Facil.secure_compare` is the
  constant-time comparison, `Facil.random_secret()` makes a secret. Secrets
  shorter than 32 bytes are refused.
- Sessions: `use!(app, sessions(secret))` and `session(req)`, a dictionary
  of strings loaded on first use and saved when changed. The data is kept in
  the signed cookie by default, or on the server with
  `store = MemoryStore()` (time to live, `max_entries` with
  least-recently-used eviction) or any `SessionStore` subtype
  (`Facil.load_session`, `Facil.save_session!`, `Facil.delete_session!`).
  The cookie is `HttpOnly`, `SameSite=Lax` and, when the request came over
  the server's TLS, `Secure`. `regenerate!(session)` gives a new id at
  login; `empty!(session)` logs out.
- CSRF: `csrf_token(req)` and the `csrf()` middleware, which answers `403`
  to a `POST`, `PUT`, `PATCH` or `DELETE` without the session's token in the
  `x-csrf-token` header or the `_csrf` form field.

#### Routing

- Typed and regex route parameters: `:id::Int` and `:id::UUID` match only
  segments of that form (anything else falls through to the next route or a
  `404`), and `:year([0-9]{4})` matches by regular expression.
  `route_param(Int, req, "id")` returns the value parsed.
- `group!(router, prefix, middleware...) do g ... end` adds routes that
  share a prefix and middleware; groups nest.
- Fixed: a request path with a raw non-ASCII segment (`/users/café`, not
  percent-encoded) made `route_param` throw, and made a router with more
  than eight literal routes at one level throw while matching; both gave a
  `500`.
- `Router`, a handler that routes by method and path: `route!(r, method,
  pattern, handler)` with literal, `:name`, `*` and tail `**` segments
  (literal wins over parameter over wildcard, whatever the order of
  registration), `route_param` and `route_params` (percent-decoded on read).
  It answers `404`, `405` with `allow`, `HEAD` through `GET` and `OPTIONS`
  with `204` by itself. Middleware (`handler -> handler`) with `use!`,
  sub-routers and handlers under a prefix with `mount!`, and two built-in
  middleware: `cors` and `access_log`. A literal route is found in about
  40 ns without allocating (50 routes).

#### JSON

- `json_response(x; status, headers)` writes `x` as JSON into the bytes that
  are sent and sets `content-type: application/json`. It takes named tuples,
  structs, dictionaries, vectors, tuples, strings, numbers, `Bool`, `nothing`,
  dates and enums. `Facil.json_bytes(x)` returns the bytes alone, and a
  method of `Facil.json_value` gives a type another form. Strings are escaped
  and invalid UTF-8 becomes U+FFFD; floats are written so that they read back
  as the same number; `NaN` and `Inf` throw an `ArgumentError`. Reading JSON
  still takes a JSON package.
- **Name to check:** `json_response` is now exported. A helper of the same
  name defined after `using Facil` still works, but it replaces Facil's.

#### Static files

- `public_folder` and `sendfile`: ETag, `Last-Modified`, conditional and
  single-range requests, precompressed `.gz` files, `Facil.register_mime!`.
- `If-Modified-Since` is honoured (`If-None-Match` wins when both are sent).
- `static_cache_control` sets (or with `nothing` drops) the `cache-control`
  of `public_folder` files; the default stays `max-age=3600`.
- A directory asked for without its trailing slash gets a `301` to the path
  with the slash when it has an `index.html`, query kept.
- `dotfiles = :serve | :deny` (default `:deny`, `.well-known` always served;
  see the behaviour change above) and `symlinks = :follow | :inside` (default
  `:follow`).

#### Performance

- Task-handler worker pool fixes: a steady stream of newly spawned tasks can no
  longer starve older ones (Julia's run queue is not first-in first-out), and a
  runner yields its thread when other tasks wait for one. Streamed gzip (row 27)
  went from 2.8k to 10.3k req/s.
- Streamed request-body chunks come from a pool of reused buffers instead of a
  new array per chunk.
- Removed the idle-thread spin override: Facil no longer reads Julia's symbol
  table or changes Julia runtime variables. For light-load handlers use
  `inline = true`, and for streamed uploads `Stream(on_chunk)`; or start Julia
  with `JULIA_THREAD_SLEEP_THRESHOLD=0` (row 25: 2.5k to 8.8k requests per
  CPU-second).
- Streamed request bodies on task handlers: the handler task, and its reader
  each time a chunk arrives, are handed to a waiting pool worker instead of
  Julia's scheduler (whose idle threads spun between chunks), and a body with a
  `content-length` is read straight into the chunks, up to 512 KiB per read
  (facil.io patch 32). Row 25 (1 MB upload streamed through a task) went from
  2,246 to 10,345 requests per CPU-second, 0.98× of Node in the same session.
- Pooled chunk memory is invisible to the collector, so chunks that were
  garbage could hold the whole pool while no collection came, and later chunks
  became plain arrays on top. While more than three quarters of the pool is
  out, a young collection is asked for after every 8 MiB handed out. On Julia
  1.10 the streamed-upload memory test (200 MB, growth must stay under 150 MB)
  grew by 118 to 135 MB in 8 runs, against 131 to 144 MB before.
- A second task waiting on the same `BodyStream` gets an error instead of
  waiting for ever.
- A request's headers are copied into its `HeaderMap` without a lookup per
  header (facil.io already holds one entry per name). A request with 100
  headers went from 34,173 to 69,445 req/s (row A19d).
- `serve!` hands its keywords to code compiled in the package image, so a
  script's first `serve!` call compiles about 60 ms instead of 230 ms
  (start-up row 12: 868 to 701 ms).

#### Fixes

- Fixes and behaviour changes after the first documentation pass:
  - Every status from 100 to 999 is sent with its own number. Before, `418`,
    `451` and every code without a registered phrase went out as `500`. The
    phrase is `canonical_reason(status)`, or `Unknown`.
  - `1xx`, `204` and `304` responses are sent without a body, without
    `content-length` and without a default `content-type`; before, a body
    given with them was sent.
  - A request line with a space inside the target (`GET /a b HTTP/1.1`) gets a
    `400`; before, the handler saw the target up to the space.
  - `public_folder`: a path with an encoded NUL (`%00`) gets a `400`; before,
    the NUL cut the file name short (`/a.txt%00.png` served `a.txt`).
  - An unknown `serve` or `serve!` keyword throws an `ArgumentError` that names
    the closest valid keyword; before, a `MethodError` about
    `Facil.ServerOptions`.
  - `close(server)` and `close(server; grace)` call `on_shutdown` for the
    server's WebSockets and send them a `1001` close; before, they were
    dropped without a close frame. With `grace` this happens when the drain
    starts.
  - SIGTERM (and Ctrl-C in a script) under `serve`: on Julia 1.12 and later
    handlers waiting on I/O (`Base.sleep`, sockets, child processes) finish
    within `shutdown_grace`; before, they never returned. The first `serve`
    now moves Julia's event loop to its own thread
    (`Base.Experimental.make_io_thread`), every server of the process is
    drained with its own `shutdown_grace`, and the verbose log has one more
    line per server. Julia 1.10 and 1.11 keep the old limits, but the process
    no longer hangs at exit when a handler is stuck.
  - The error log limit is per error type and call site (innermost four
    frames), no longer per type alone.
  - `Facil.Timer` has a `show` method.
- A client that writes its request and closes, or shuts down its write side,
  at once is read and answered. Before, the connection was closed unread
  whenever the client's FIN was already there at the first poll: the handler
  did not run and no response was sent (3 of 200 such requests were handled
  on macOS and on x86-64 Linux). Now every request that arrived is handled,
  pipelined ones included; a client that only shut down its write side gets
  the responses and then the connection is closed; for one that closed
  completely the handler still runs and the response is dropped. The same
  holds over TLS, and for WebSocket frames sent just before a close.
- aarch64 Linux is tested in CI. There the brotli decoder of `brotli_jll`
  (every version from 1.0.9 to 1.2.1) rejects valid streams, also from a C
  program, while its encoder's output is byte-identical to other platforms.
  `Facil.unbrotli` checks the decoder once and throws a clear error there
  (`Facil.brotli_decoder_works()` tells in advance); the tests record their
  brotli round trips as broken on that platform. Compression is not affected.
- `close(server; grace)` no longer leaves a monitor task to be compiled when
  the server finishes closing; a program that exited at that moment could
  hang in Julia's exit (seen about once in 20 runs of the shutdown examples).
- Installing: `Pkg.add` by URL works. The facil.io git submodule is gone (Pkg
  cannot check out a repository that has one); the pinned sources are
  downloaded and verified instead (`deps/fetch_facil.sh` for the patch
  tooling). `deps/build.jl` is now `deps/build_local.jl` and runs when Facil
  is precompiled, so the library is built on first load and rebuilt after a
  change in `deps/shim` or `deps/patches`; `Pkg.build("Facil")` does nothing.
- Memory and thread safety (tests in `test/safety.jl`):
  - `send(ws, msg)` from another thread no longer hangs the process when an
    `on_ready` callback of that WebSocket starts a garbage collection, and
    `unsubscribe(sub)` no longer hangs when that subscription's function does.
  - Ctrl-C at the REPL can no longer land inside one of Facil's lock sections,
    which left the lock held and stopped the reactor.
  - A `Vector{UInt8}` body resized while it was still being sent no longer
    sends freed memory: on Julia 1.11 and later the old memory is kept until
    it is sent; on 1.10 the resize throws.
  - A compressed `ResponseStream` written by two tasks, or written while it
    closes, no longer corrupts or crashes its encoder: its writes take turns,
    and a write after the close throws `Base.IOError`.
  - A task handler that reads a streamed body (`Stream()`) owns its request's
    `extensions`; the reactor no longer adds an internal entry after the
    handler has started.
  - `Facil.connections`, `close`, `reload!` and draining no longer read a
    server's C state after facil.io has freed it.
  - A task handler that finishes after its connection was closed (by
    `close(server)` or a reactor stop) no longer answers another client whose
    connection reused the descriptor and got the same facil.io id (it wraps
    after 128 reuses); that crashed the process.

### HTTPTypes

- The package is named `HTTPTypes` (it was `HttpTypes`), in `lib/HTTPTypes`,
  matching the acronym spelling of `HTTP.jl`. The UUID is unchanged. It was
  never registered under the old name, so there is no alias.
- The method type is `HTTPMethod` (it was `HttpMethod`) and the error supertype
  is `HTTPError` (it was `HttpError`), with the same acronym spelling. There
  are no aliases.
- `isequal` between a `HeaderName` or `HeaderValue` and a string (or bytes) is
  `false`, so that values that are `isequal` hash alike; `==` still compares
  across types. `HTTPTypes.standard_header(i)` checks its index.
- Port of the Rust `http` crate 1.5.0 in `lib/HTTPTypes`: `HTTPMethod`,
  `StatusCode`, `Version`, `HeaderName`, `HeaderValue`, `HeaderMap`, `Uri` and
  its parts, `Extensions`, `Request`, `Response`, and the crate's error types,
  with the crate's tests translated.

### C library

- facil.io pinned at `51287473` with 31 patches (`deps/patches`): temp-file
  cleanup, exact timers, gather-write send path, close races, TLS layer,
  HTTP robustness, file-descriptor capacity, request bodies, WebSocket fixes and
  controls, TLS write buffer, WebSocket performance, kqueue re-arm batching,
  epoll uuid events, a shared HTTP/1.1 read buffer, close-marker race, reactor
  thread wake-up, per-thread kqueues, the slow-reader guard for writes that
  would block, HTTP conformance, WebSocket shutdown, half-closed clients,
  peer info, static files, pipelined requests, file dates, the WebSocket ping
  interval, a reset found by a write, aligned WebSocket unmasking, and final
  replies sent with their FIN.
- Patch 40 (`quic-tls-and-request-hook`) and `deps/shim/fjl_h3.c`: HTTP/3.
  The patch lets the TLS object hand out an `SSL` for a QUIC connection from
  its own contexts and adds a hook that runs before every request is routed
  (used for `alt-svc`). The protocol is in the shim: one UDP socket per
  server attached to the reactor, ngtcp2 connections found by connection ID,
  a timer heap, and one `http_s` per request stream behind the same stream
  handles as HTTP/2 (the backend gains an optional `peer` operation). Shim
  ABI 10 (`fjl_listen_s` has the HTTP/3 settings; `fjl_h3_stats`,
  `fjl_h3_available`). The library now links `libnghttp3` and contains
  ngtcp2.
- Shim ABI 9: `fjl_req_client(h, probe)` reads the state of the client of
  the request an inline handler is answering, on the reactor thread, for
  `isconnected` and cancel tokens there. No facil.io patch.
- Patch 37 (`tls-several-threads`): the faults of TLS on more than one
  reactor thread. A request sent right behind the handshake by a client
  without ALPN could stay unanswered until the connection timed out;
  reading a client certificate could use TLS state that another thread was
  freeing; and the timeout review could take a connection accepted that
  instant for an idle one and close it during its handshake, which could
  also crash the server.
- Patch 36 (`unpolled-uuid`): `fio_unpolled_set` marks a connection whose
  bytes travel only through its read/write hooks; its placeholder descriptor
  is never polled and its events are forced. A WebSocket on an HTTP/2 stream
  is facil.io's WebSocket protocol on such a uuid, with the two ends of a
  tunnel in `deps/shim/fjl_h2.c` as its hooks, so framing, deflate, pings,
  pub/sub and the closing handshake are the same code for both transports.
  Shim ABI 7 (`fjl_listen_s.h2_websockets`; `fjl_h2_stats` fills nine
  counters).
- Patch 34 (`http2-hooks`) and `deps/shim/fjl_h2.c`: HTTP/2. The patch gives
  facil.io the hand-over points (the HTTP/2 preface, `Upgrade: h2c`, a vtable
  entry for the no-copy send); the protocol itself is in the shim and frames
  with nghttp2. Requests on a multiplexed connection are reached through
  stream handles (`deps/shim/fjl_mux.h`) that the stream, body and
  client-watch calls accept in place of a connection uuid. Shim ABI 6
  (`fjl_listen_s` has the HTTP/2 settings; `fjl_stream_pending`,
  `fjl_stream_drain_notify`, `fjl_stream_abort`, `fjl_body_info`,
  `fjl_body_uuid`). The library now links `libnghttp2`.
- Patch 32 (`stream-body-direct`): a streamed body with a `content-length`
  is read straight into memory Facil lends for each read (a pooled block), so
  the bytes are not copied again and no read buffer is allocated per body.
  Shim ABI 5 (`fjl_body_configure` takes the lending callback;
  `fjl_work_offer_quiet`, `fjl_work_queued`).
- Patch 30 (`final-reply-with-fin`): a whole reply that ends its connection
  (`connection: close`, HTTP/1.0) leaves in one segment with the FIN instead of
  two. A new connection per request went from 35.6k to 38.7k req/s (row 23b).
- Patch 29 (`websocket-unmask-aligned`): WebSocket unmasking runs its vector
  loop on aligned addresses. A client frame over 64 KiB has a 14-byte head, so
  its payload was never aligned; unmasking 256 KiB is about 25% faster.
- Patch 26 (`last-modified`): `last-modified` on a file is its modification
  time to the second (never later than now); before, a file changed in the
  last few seconds was dated with the current time.
- Patch 25 (`pipelined-requests`): requests read behind a queued reply are
  always answered, also when the queue drains while the parser stops, and a
  peer's end of stream reaches an HTTP/1.1 connection's parser instead of
  closing it while it still holds requests.
- Patch 24 (`static-files`): `If-Modified-Since`, the directory `301`, a
  settable `cache-control` for the public folder, and `.well-known` under
  dotfile denial.
- Patch 23 (`peer-info`): the peer's TCP port at accept, a connection's hook
  state, and the certificate of a TLS client as PEM.
- Patch 22 (`half-close`): the poll loops read what a peer sent before its
  FIN (or reset) instead of closing the connection unread; the C side of the
  half-close fix listed under Server.
- Patch 20 (`http-conformance`) and patch 21 (`websocket-shutdown`): the C
  side of the status line, bodyless status, request line, static file and
  WebSocket close fixes listed under Server.
- Patch 19 (`slow-reader-would-block`): a client that never reads is also
  dropped when a write takes nothing at all, which is what happens on Linux
  loopback.
- Patch 18 (`kqueue-per-thread`): with more than one reactor thread on macOS,
  each thread owns a kqueue and closes only its own descriptors. This fixes a
  `close()` that could hang in the kernel forever (an unkillable process).
- `deps/shim/fjl_async.c`: a paused request is linked to its connection and
  dropped when that closes, instead of being resumed by its id.
- `deps/shim`: the client of a request (`fjl_req_peer`), connection watching
  for disconnect detection (`fjl_async_watch`), a per-server public-folder
  `cache-control`, and `date` on streamed heads. Shim ABI 3.
- A C shim (`deps/shim`) for request reading, no-copy sends, task hand-off,
  bodies, streaming, timers, WebSockets and TLS.
- `deps/build_local.jl` builds the library with the system C compiler.

### Benchmarks and docs

- `bench/scoreboard`: the Node.js comparison (Node `http`/`https`/`cluster`,
  uWebSockets.js, `ws`); see `docs/src/reference/benchmarks.md`. Rows with an approved
  exception carry an `exception` reason in `rows.json` and read EXCEPTION, not
  FAIL. Facil servers start with `JULIA_NUM_GC_THREADS=4` by default
  (`--facil-env` overrides it). Row A15c uses 6 client workers.
- README and a Documenter.jl site in `docs/`, published at
  <https://aryan-juliahub.github.io/Facil.jl/dev/>: getting started and a
  tutorial, task guides, an API reference generated from the docstrings, and
  reference pages. Every example is run by the docs build (`docs/examples`).

### Known problems

- Approved exceptions to the "faster than Node" target: start-up, memory and
  first request (10–13 and variants), task handlers at
  light load and uploads through a task (25, 31-p99, 31-cpu), macOS networking
  (7-c10, 26), GC tails (21a-p99, 21a-p999, 32). See `docs/src/reference/limits.md`.
- Julia's garbage collector can free memory that is in use on Apple silicon
  when it has more than one GC thread (seen with Julia 1.13.4; a script
  without packages reproduces it). Run with `--gcthreads=1` there. CI does.
  See the deployment guide.
