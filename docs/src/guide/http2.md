# [HTTP/2](@id http2-guide)

This page explains how Facil serves HTTP/2: how clients reach it, what a
handler sees, how streams, WebSockets, flow control and shutdown behave,
which limits apply, and what is not implemented.

HTTP/2 needs no setup. A server answers HTTP/1.1 and HTTP/2 on the same port
and calls the same handler for both:

```@eval
Main.example("http2_server.jl")
```

```sh
$ curl --http2-prior-knowledge http://127.0.0.1:8080/
you spoke HTTP/2.0
$ curl --http1.1 http://127.0.0.1:8080/
you spoke HTTP/1.1
```

## How a client gets HTTP/2

| Connection | How HTTP/2 is chosen | Who does this |
|:--|:--|:--|
| HTTPS ([`TLSConfig`](@ref)) | ALPN: the server offers `h2` and `http/1.1`, and the client picks | Browsers, `curl`, every HTTP/2 library |
| Plain HTTP, prior knowledge | The client starts with the HTTP/2 preface | `curl --http2-prior-knowledge`, gRPC-style clients, proxies |
| Plain HTTP, upgrade | An HTTP/1.1 request with `Upgrade: h2c` is answered with `101` and then served as HTTP/2 | `curl --http2` |

Browsers use HTTP/2 only over HTTPS. A client that offers no `h2`, or sends an
ordinary HTTP/1.1 request, is served over HTTP/1.1 as before.

An upgrade request that carries a body is answered over HTTP/1.1 and the
connection stays on HTTP/1.1; `curl --http2 -d ...` shows this. Send bodies
with prior knowledge or over HTTPS.

`http2 = false` turns HTTP/2 off for a server: ALPN then offers only
`http/1.1`, an `Upgrade: h2c` request is served as HTTP/1.1, and a connection
that opens with the HTTP/2 preface is closed.

## What a handler sees

Everything in the other guides applies unchanged: routing, bodies, streamed
responses, event streams, files, compression, task and inline handlers,
[`isconnected`](@ref) and the test helpers. The differences are these:

| | HTTP/1.1 | HTTP/2 |
|:--|:--|:--|
| `version(req)` | `Versions.HTTP_11` | `Versions.HTTP_2` |
| Host | the `host` header | the `:authority` field, delivered as the `host` header |
| `uri(req)` | path and query | path and query (`:path`); `:scheme` is not passed on |
| `cookie` | one header | several `cookie` fields are joined with `"; "` into one |
| `connection`, `keep-alive`, `transfer-encoding`, `upgrade` on a response | sent | dropped: they describe an HTTP/1.1 connection |
| Body of unknown length | chunked | DATA frames; no `transfer-encoding` |
| A WebSocket request | `GET` with `upgrade: websocket` | `CONNECT` with `:protocol: websocket`, delivered as `GET` with `upgrade: websocket` ([below](@ref http2-websockets)) |

A request whose `host` header names another host than its `:authority` gets a
`400`. One that HTTP/2 itself calls malformed (neither `:authority` nor
`host`, an upper-case field name, a `connection` field) has its stream reset
and never reaches the handler (on Julia 1.13.0 and 1.13.1 the whole
connection is closed instead: see [Conformance](@ref http2-conformance)). A
final status below 200 has no meaning in HTTP/2 and is sent as `500`.

## Many requests on one connection

An HTTP/2 connection carries many requests at once, each on its own stream.
Facil runs their handlers the way it runs handlers of separate connections:

- **Task handlers** (the default) run at the same time, on the worker pool. A
  hundred slow requests on one connection take as long as one.
- **Inline handlers** run one after another on the reactor thread, as they do
  for HTTP/1.1.

A client may have `http2_max_concurrent_streams` requests in progress on a
connection (100 by default). It queues the rest itself; a client that sends
more anyway has the extra ones refused (`REFUSED_STREAM`), which tells it to
retry.

Responses are sent as they are ready, in any order. One slow response does
not hold back the others.

## Streamed responses and event streams

[`stream`](@ref) and [`sse`](@ref) each use one stream of the connection.

- `write` blocks, on a task, while more than the stream's `high_water` bytes
  wait for that stream. The client's flow-control window decides how fast a
  stream drains, so a client that stops reading one response slows only that
  response's handler.
- When the body ends, the stream ends; the connection goes on.
- A body function that throws resets its stream (`RST_STREAM`), so the client
  sees an incomplete response. Other streams of the connection are not
  affected. On HTTP/1.1 the same failure closes the connection.
- `close(s)` on an event stream ends that stream. `EventSource` treats it as a
  dropped connection and reconnects, as on HTTP/1.1.
- Browsers open six connections per host for HTTP/1.1, so six open event
  streams use them all up. Over HTTP/2 the streams share one connection and
  the limit is `http2_max_concurrent_streams`.

## [WebSockets](@id http2-websockets)

A browser that already has an HTTP/2 connection to a server opens its
WebSockets on that connection, one stream each (RFC 8441), when the server
allows it. Facil does, and your code does not change: the handler, its
routes and [`websocket`](@ref) are the same for both protocols.

```@eval
Main.example("http2_websocket.jl")
```

Over HTTP/2 the request is a `CONNECT` with a `:protocol` field instead of a
`GET` with an `Upgrade` header. Facil hands it to the handler **as the
HTTP/1.1 request it stands for**, so nothing written for HTTP/1.1 misses it:

| | HTTP/1.1 upgrade | HTTP/2 stream |
|:--|:--|:--|
| On the wire | `GET /chat`, `upgrade: websocket`, `connection: Upgrade`, `sec-websocket-key` | `:method: CONNECT`, `:protocol: websocket`, `:path: /chat` |
| `method(req)` | `Methods.GET` | `Methods.GET` |
| `Facil.is_upgrade(req)` | `true` | `true` |
| `headers(req)` | as sent | `upgrade: websocket` and `connection: Upgrade` are added; there is no `sec-websocket-key` |
| `version(req)` | `Versions.HTTP_11` | `Versions.HTTP_2`: the way to tell the two apart |
| `origin`, `cookie`, `sec-websocket-protocol`, `sec-websocket-extensions`, `sec-websocket-version` | as sent | as sent |
| Accepted with | `101 Switching Protocols` | `200` |
| A handler that returns another response | that response | that response, and the stream ends |

A route for `GET` therefore matches both, `Facil.is_upgrade` is true for
both, and an origin check reads the same `origin` header. `13` is the only
`sec-websocket-version` accepted, as for HTTP/1.1; another gets `400`. A
`CONNECT` that names another protocol than `websocket` gets `501` and never
reaches the handler.

After the `200`, the stream carries WebSocket frames in both directions and
everything in the [WebSockets guide](websockets.md) applies: the callbacks,
`spawn = true`, [`send`](@ref) from any thread, [`subscribe`](@ref) and
[`publish`](@ref), `ping_interval`, `deflate`, `subprotocol`,
`max_message_size`, close codes and the closing handshake. The differences
are in how the bytes travel:

- **Many WebSockets share one connection.** Each uses one stream, so
  `http2_max_concurrent_streams` (100) bounds the WebSockets and requests a
  client may have open on a connection together. Each also uses one file
  descriptor on the server, as a WebSocket over HTTP/1.1 does.
- **Back-pressure is the stream's flow control.** A client that stops
  reading stops opening its stream's window; what you `send` then waits in
  the WebSocket's queue, [`Facil.pending_bytes`](@ref) grows and `on_ready`
  runs when it has drained, as with a full socket. Up to 256 KiB already
  handed to the stream is not counted. In the other direction a paused or
  slow `spawn = true` handler stops Facil from opening the stream's window,
  and the client can send no more than `http2_initial_window_size` ahead.
- **Closing** ends the stream, not the connection. After the closing
  handshake Facil ends its side of the stream; a client that cancels the
  stream (`RST_STREAM`) or ends it without a Close frame is seen as a
  dropped connection: `on_close` runs.
- **When the connection goes,** every WebSocket on it is closed and each
  `on_close` runs.
- **Idle time.** `ping_interval` pings each WebSocket inside its stream. The
  connection's own `timeout` does not close a connection that carries an
  open WebSocket; Facil sends an HTTP/2 `PING` instead.
- **`close(server; grace)`** sends every WebSocket a `1001` close (after
  `on_shutdown`) and the connection a `GOAWAY`; the connection closes when
  its last stream has ended.

`http2_websockets = false` stops announcing the feature
(`SETTINGS_ENABLE_CONNECT_PROTOCOL`). Browsers then open a separate HTTP/1.1
connection for each WebSocket, as they do for servers without RFC 8441, and
a client that sends the `CONNECT` anyway has its stream reset. Use it when a
proxy in front of Facil mishandles extended `CONNECT`, or to keep long-lived
WebSockets off the connection that carries your page loads.

[`Facil.http2_stats`](@ref)`().websockets` counts the WebSockets accepted on
streams.

## Uploads

Every [`before_body`](@ref bodies-guide) choice works: `Buffer()`, `Stream()`,
`Stream(on_chunk)`, `Spool()` and `Reject(status)`. `max_body_size` and
`body_in_memory` apply per request.

With `Stream()` on a task handler, the client may send only as fast as the
handler reads: Facil stops opening that stream's flow-control window while
more than the stream's `high_water` bytes wait to be read, and opens it again
as the handler catches up. Other streams keep their own windows.

When a request is answered before its body has arrived (a `Reject`, a `413`,
a `431`), Facil sends the response and then resets the stream with `NO_ERROR`,
which tells the client to stop sending. The connection stays open. On
HTTP/1.1 the connection is closed instead.

## A client that goes away

Closing the connection ends every stream on it. A client can also cancel one
request and keep the connection; browsers do this when a page is left.

- A request that is cancelled before its handler started never reaches the
  handler.
- A task handler that is already running is not stopped.
  [`isconnected`](@ref) turns `false`, the request's [`cancel_token`](@ref)
  is set and [`on_disconnect`](@ref) callbacks run, as for a closed HTTP/1.1
  connection; the other requests of the connection are not affected. Its
  response is discarded. An inline handler does not see the reset of its
  own stream, only the end of the connection.
- `isopen(io)` of a streamed response or event stream turns `false` and the
  next `write` throws `Base.IOError`.

## Shutdown and idle connections

`close(server; grace = n)` sends each HTTP/2 connection a `GOAWAY` frame.
Requests in progress finish and are answered, new ones are refused, and a
connection closes as soon as its last stream is done. WebSockets on streams
are sent a `1001` close first. See
[Shutdown and signals](shutdown.md).

A connection with no request in progress and no bytes in either direction
for `timeout` seconds gets a `GOAWAY` and is closed. While a handler runs, or
a response stream or a WebSocket is open, Facil sends a `PING` instead, so a
long event stream with no events is not cut.

## Settings and limits

```@eval
Main.example("http2_limits.jl")
```

| Keyword | Default | Announced as | What happens at the limit |
|:--|:--|:--|:--|
| `http2_max_concurrent_streams` | `100` | `SETTINGS_MAX_CONCURRENT_STREAMS` | further requests are refused with `REFUSED_STREAM` |
| `http2_max_frame_size` | `16384` | `SETTINGS_MAX_FRAME_SIZE` | a larger frame ends the connection (`FRAME_SIZE_ERROR`) |
| `http2_initial_window_size` | 1 MiB | `SETTINGS_INITIAL_WINDOW_SIZE` | bytes of request body a client may send on a stream before the server has taken them |
| `http2_connection_window_size` | 4 MiB | a `WINDOW_UPDATE` on the connection | the same, for all streams of a connection together |
| `http2_websockets` | `true` | `SETTINGS_ENABLE_CONNECT_PROTOCOL` | `false`: not announced; an extended `CONNECT` has its stream reset |
| `max_header_size` | 32 KiB | `SETTINGS_MAX_HEADER_LIST_SIZE` | a larger request head gets `431`; the connection stays |
| `max_body_size` | 50 MiB | | `413`, then the stream is reset; the connection stays |
| `max_pending_output` | 16 MiB | | a connection holding more unsent response bytes than this for about 3 seconds is closed |
| `timeout` | 40 s | | idle connections are closed with `GOAWAY` |

A request head is measured as HTTP/2 does it: the bytes of every name and
value plus 32 per field. At most 128 fields are taken.

Larger windows let uploads run faster on connections with a long round trip
and let a client send more before a slow handler reads it. The memory a
connection can make the server hold for request bodies is bounded by the
stream windows, the handlers' `high_water` and `max_body_size`.

## Protection against HTTP/2 attacks

HTTP/2 lets a client make a server work with very few bytes. Facil counts
those frames before they are processed and ends the connection with
`GOAWAY` (`ENHANCE_YOUR_CALM`) when a budget is spent:

| Attack | What Facil does |
|:--|:--|
| Rapid reset (CVE-2023-44487): requests opened and cancelled at once | A cancelled request that has not started never reaches the handler. `RST_STREAM` frames are limited to 1000 at once and 33 per second after that. Handlers still running for cancelled requests count against the stream limit, so cancelling does not buy more of them. |
| CONTINUATION flood (CVE-2024-28182 and others) | A request head may span 16 `CONTINUATION` frames and four times `max_header_size` (at least 64 KiB) of compressed bytes. |
| HPACK bomb: a small frame that expands into huge headers | Decoding stops storing fields at `max_header_size` (the request gets `431`) and ends the connection at four times that. |
| `PING`, `SETTINGS`, `PRIORITY` and empty-frame floods (CVE-2019-9512, -9513, -9515, -9518) | These frames, unknown frame types and frames nghttp2 rejects share a budget of 1000 at once and 100 per second. Unanswered acknowledgements are capped as well. |
| Slow or stalled reader (CVE-2019-9511, -9517): large responses requested, nothing read | A stream stays open until its response is sent, so a connection holds at most `http2_max_concurrent_streams` unsent responses; one with more than `max_pending_output` bytes waiting that does not drain for about 3 seconds is closed. |
| Slow sender | A connection with nothing in progress is closed after `timeout` seconds without bytes. |
| Frames on a stream the client already closed | Connection error (`STREAM_CLOSED`), as the protocol requires. |
| The same through WebSocket streams | The budgets count frames of every stream, so opening and resetting WebSocket streams, or empty `DATA` frames on one, spend them as requests do. Inside a stream the WebSocket limits apply (`max_message_size`, the ping check, [`Facil.slow_subscribers!`](@ref)), and unsent output of a WebSocket counts toward `max_pending_output` on its own. |

The budgets are not keywords. [Security](security.md) lists the limits that
apply to both protocols.

## Performance

Against Node's `http2` module on the same machine, Facil answered 1.3 to 3.0
times as many requests per second with inline handlers and 1.2 to 2.1 times
with task handlers, for 13-byte and 100 KB replies on 1 to 100 connections.
The table and its conditions are on the
[benchmarks page](../reference/benchmarks.md#HTTP/2).

A response body of 4 KiB or more is sent from its own memory on a plain
connection, as on HTTP/1.1; over TLS it is copied once into the frames. Do
not change a `Vector{UInt8}` after returning it.

## Not implemented

- **Server push.** Browsers have removed it; `103 Early Hints` is its
  replacement, and Facil does not send interim responses for a handler.
- **`CONNECT` for anything but WebSockets.** Facil is not a proxy; an
  extended `CONNECT` that names another protocol gets `501`.
- **Priorities.** `PRIORITY` frames and the `priority` header are accepted and
  ignored; streams are served in the order their data is ready.
- **Trailers.** Request trailers are read and dropped. Responses have none.
- **`Upgrade: h2c` with a request body**, as described above.
- **HTTP/3.** Put a reverse proxy in front for it
  ([Deployment](deployment.md)).

HTTPS still needs `reactors = 1`, for HTTP/2 as for HTTP/1.1.

## [Conformance](@id http2-conformance)

The HTTP/2 framing is [nghttp2](https://nghttp2.org), the library Julia ships
for its own downloads. [h2spec](https://github.com/summerwind/h2spec) 2.6.0
passes 145 of its 146 cases over TLS and 144 on a plain port. The two it
reports:

- *Invalid connection preface* (plain port only): bytes that are not the
  HTTP/2 preface are read as an HTTP/1.1 request and answered with `400`,
  because the port serves both protocols.
- *WINDOW\_UPDATE that overflows a stream's window*: nghttp2 ends the
  connection with `FLOW_CONTROL_ERROR`; h2spec expects only the stream to be
  reset. The specification allows either.

!!! note "Julia 1.13.0 and 1.13.1: a malformed request closes its connection"
    What happens to a malformed request is decided by nghttp2, and Facil
    uses the copy that comes with Julia. nghttp2 1.67.0 to 1.68.1 answer one
    with `GOAWAY` (`PROTOCOL_ERROR`) and close the connection, so the other
    requests and WebSockets in progress on that connection end with it. Every
    earlier and later release resets only the stream concerned. Both are
    allowed (RFC 9113, section 5.4.1), and a browser or `curl` does not send
    such requests, but a proxy that puts several clients on one connection
    to Facil lets one client's malformed request end the others'. This
    covers a request with neither `:authority` nor `host`, an upper-case
    field name, a `connection` field, a `content-length` that is not a
    number, `:protocol` on a method other than `CONNECT`, and a WebSocket
    request when `http2_websockets = false`.

    Julia 1.13.0 and 1.13.1 ship nghttp2 1.67.1. No other release from 1.10
    on ships a version in that range: 1.10 to 1.12 have 1.64 or earlier (or
    1.70), and 1.13.2 and later have 1.70. Of the 1.13 series, use 1.13.2 or
    later. `pkgversion(Facil.nghttp2_jll)` shows the version in use.

## See also

- [HTTPS](tls.md) for certificates; browsers need HTTPS for HTTP/2.
- [Streaming responses](streaming.md) and [Server-sent events](sse.md).
- [WebSockets](websockets.md).
- [Request bodies and uploads](bodies.md).
- [Limits](../reference/limits.md) and
  [Configuration](../reference/configuration.md).
