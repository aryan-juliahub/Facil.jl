# [HTTP/3](@id http3-guide)

This page explains how Facil serves HTTP/3: how to turn it on, how clients
find it, what a handler sees, how streams, flow control, shutdown and address
validation behave, which limits apply, and what is not implemented.

HTTP/3 is HTTP over QUIC, which runs on UDP. It is off by default. With
`http3 = true` an HTTPS server also opens a UDP socket on the port number of
its TCP listener and calls the same handler for all three protocols:

```@eval
Main.example("http3_server.jl")
```

```sh
$ curl --http3-only https://example.com:8443/
you spoke HTTP/3.0
$ curl --http2 https://example.com:8443/
you spoke HTTP/2.0
$ curl --http1.1 https://example.com:8443/
you spoke HTTP/1.1
```

## What it needs

| Requirement | Why | What happens without it |
|:--|:--|:--|
| `tls = TLSConfig(...)` | HTTP/3 has no unencrypted form | `serve!` throws an `ArgumentError` |
| TLS 1.3 allowed (`max_version` not below `v"1.3"`) | QUIC carries TLS 1.3 only | `serve!` throws an `ArgumentError` |
| OpenSSL 3.5 or newer in the Julia process | Facil drives OpenSSL's QUIC TLS interface | `Facil.http3_available()` is `false` and `serve!` throws an `ArgumentError` |
| The UDP port reachable from clients | QUIC is UDP | clients stay on HTTP/2 or HTTP/1.1; nothing fails |

Julia 1.13 ships OpenSSL 3.5. On older Julia versions `OpenSSL_jll` comes from
the package manager, which picks 3.5 unless something in the environment holds
it back. Facil's C library is built without HTTP/3 when it finds an older
OpenSSL, and says so in the build log.

Open the UDP port in the firewall, the security group and the container
port mapping (`-p 8443:8443/udp`), beside the TCP port.

## How a client gets HTTP/3

A client cannot know that a server speaks HTTP/3 before it has asked. It
opens a TCP connection first, and the server tells it:

1. Every HTTP/1.1 and HTTP/2 response of an `http3 = true` server carries
   `alt-svc: h3=":8443"; ma=86400`: HTTP/3 is on UDP port 8443 of this host,
   for the next 86,400 seconds.
2. The client remembers that and makes later requests over QUIC. If QUIC does
   not get through, it goes on with TCP.

| Client | Moves to HTTP/3 |
|:--|:--|
| Browsers | by `alt-svc`, for certificates they trust. A self-signed or pinned-by-exception certificate keeps a browser on HTTP/2. |
| `curl` built with HTTP/3 | `--http3` (tries QUIC and TCP together), `--http3-only`, or `--alt-svc cache.txt` to follow the header |
| HTTP libraries | most need HTTP/3 switched on |

`alt_svc_max_age` sets the lifetime in the header; `0` sends no header, for a
server whose clients are told about HTTP/3 another way. HTTP/3 responses carry
the header too, which renews what the client remembers. A handler that sets
its own `alt-svc` header replaces Facil's.

While a server is closing with a grace period it stops sending the header.

## What a handler sees

Everything in the other guides applies unchanged: the [`Router`](@ref),
bodies, streamed responses, event streams, static files, compression,
sessions, task and inline handlers, [`isconnected`](@ref) and the test
helpers. The differences are these:

| | HTTP/1.1 | HTTP/3 |
|:--|:--|:--|
| `version(req)` | `Versions.HTTP_11` | `Versions.HTTP_3` |
| Host | the `host` header | the `:authority` field, delivered as the `host` header |
| `uri(req)` | path and query | path and query (`:path`); `:scheme` is not passed on |
| `cookie` | one header | several `cookie` fields are joined with `"; "` into one |
| `connection`, `keep-alive`, `transfer-encoding`, `upgrade` on a response | sent | dropped: they describe an HTTP/1.1 connection |
| Body of unknown length | chunked | DATA frames; no `transfer-encoding` |
| [`client_address`](@ref) | the TCP peer | the UDP address the connection is on now |
| [`client_certificate`](@ref) | from the TLS connection | from the QUIC handshake |
| `Facil.is_upgrade(req)` | `true` for a WebSocket request | always `false` |

A request whose `host` header names another host than its `:authority` gets a
`400`. One that HTTP/3 itself calls malformed (no `:method`, an upper-case
field name, a `connection` field, a body longer or shorter than its
`content-length`) has its stream reset with `H3_MESSAGE_ERROR` and never
reaches the handler. A final status below 200 is sent as `500`.

## Many requests on one connection

A QUIC connection carries many requests at once, each on its own stream, and
a lost packet delays only the streams whose bytes were in it.

- **Task handlers** (the default) run at the same time, on the worker pool.
- **Inline handlers** run one after another on the reactor thread, for all
  HTTP/3 connections of the server together.

A client may have `http3_max_concurrent_streams` requests in progress on a
connection (100 by default). QUIC enforces this itself: a client cannot open
a stream beyond the limit, so nothing is refused; it queues the rest. A
stream counts until both its response is delivered and its handler has
returned, so cancelling requests does not buy more handlers.

## Streamed responses and event streams

[`stream`](@ref) and [`sse`](@ref) each use one stream of the connection.

- `write` blocks, on a task, while more than the stream's `high_water` bytes
  wait for that stream. The client's flow-control windows and QUIC's
  congestion control decide how fast it drains.
- When the body ends, the stream ends; the connection goes on.
- A body function that throws resets its stream (`H3_INTERNAL_ERROR`), so the
  client sees an incomplete response. Other streams are not affected.
- Event streams share the connection; there is no six-connection limit as
  with HTTP/1.1 in browsers.

Response bytes stay in memory until the client has acknowledged them, because
QUIC may have to send them again. Do not change a `Vector{UInt8}` after
returning it or writing it to a stream.

## Uploads

Every [`before_body`](@ref bodies-guide) choice works: `Buffer()`, `Stream()`,
`Stream(on_chunk)`, `Spool()` and `Reject(status)`. `max_body_size` and
`body_in_memory` apply per request.

With `Stream()` on a task handler, the client may send only as fast as the
handler reads: Facil stops extending that stream's flow-control window while
the handler is behind, and extends it as the handler catches up.

When a request is answered before its body has arrived (a `Reject`, a `413`,
a `431`), Facil sends the response and asks the client to stop sending
(`STOP_SENDING` with `H3_NO_ERROR`). The connection stays open.

## A client that goes away

- A client can cancel one request and keep the connection. A request
  cancelled before its handler started never reaches the handler.
- A task handler that is already running is not stopped.
  [`isconnected`](@ref) turns `false` and [`on_disconnect`](@ref) callbacks
  run. Its response is discarded.
- `isopen(io)` of a streamed response or event stream turns `false` and the
  next `write` throws `Base.IOError`.
- A client that vanishes without closing (a phone leaving Wi-Fi, a killed
  process) is noticed when nothing has arrived from it for `timeout` seconds.
  Facil then forgets the connection; its handlers see the client as gone.

QUIC names a connection by connection IDs, not by address, so a client whose
address changes (Wi-Fi to mobile data) can keep its connection: ngtcp2 checks
that the client is really at the new address and Facil then answers there.
Facil's tests do not cover such a move.

## Shutdown and idle connections

`close(server; grace = n)` sends each HTTP/3 connection a `GOAWAY` frame.
Requests in progress finish and are answered, new ones are refused, and a
connection is closed (`CONNECTION_CLOSE` with `H3_NO_ERROR`) as soon as its
last stream is done. New connections are not accepted. See
[Shutdown and signals](shutdown.md).

A connection on which nothing has arrived for `timeout` seconds is dropped
without a packet; the client learns of the same timeout in the handshake and
does the same. While a handler runs or a response stream is open, Facil sends
`PING` frames, so a long event stream with no events is kept as long as the
client answers.

## Addresses, Retry and stateless reset

UDP has no handshake of its own, so a QUIC server must not send much to an
address it has not checked: an attacker could name a victim's address and
have the server flood it.

| Mechanism | What Facil does |
|:--|:--|
| Amplification limit | Until a client's address is validated the server sends at most three times what it received from it. |
| Retry (`http3_retry`) | The server answers a first packet with a token and creates the connection only when the client comes back with it, which proves the address. `:auto` (the default) does this while more than 64 handshakes are in progress; `true` always, at the cost of one round trip per connection; `false` never. |
| Connection limit (`http3_max_connections`) | First packets beyond the limit are ignored. |
| Version negotiation | A first packet of a QUIC version Facil does not speak is answered with the versions it does (1 and 2), if the packet is at least 1200 bytes. |
| Stateless reset | A packet for a connection the server no longer knows (it timed out, or the server restarted) is answered with a reset the client can recognise, shorter than the packet and at most 100 per second. The tokens last as long as the process: after a restart, clients of the old process time out instead. |
| 0-RTT | Off: requests sent in a client's first flight could be replayed by an attacker. Every connection completes its handshake first. |
| `NEW_TOKEN` | Not sent; a returning client is treated as a new one. |

## Certificates

The QUIC handshake uses the `TLSConfig` of the server: the same certificates,
the choice by server name (`sni`), client certificates (`client_ca`,
`require_client_cert`) and cipher suites. [`reload!`](@ref) changes the
certificate for new connections of all three protocols at once.

## Threads

One UDP socket carries every QUIC connection of a server, and Facil reads it
on one reactor thread at a time. Encryption and QUIC bookkeeping for all
HTTP/3 clients of a server therefore share one core, whatever `reactors` is;
task handlers run on the worker pool as usual. `reactors = N` is allowed and
tested with 2 and 4: the TCP connections spread over the reactor threads,
and the QUIC work moves between them one thread at a time.

HTTP/3 cannot be combined with the `listener` keyword, and so not with
[`Facil.cluster`](@ref): each worker process would need the UDP port, and
the packets of one QUIC connection would reach different processes.
`serve!` throws an `ArgumentError` for the combination.

## Settings and limits

```@eval
Main.example("http3_limits.jl")
```

| Keyword | Default | What it limits | At the limit |
|:--|:--|:--|:--|
| `http3` | `false` | | |
| `http3_max_concurrent_streams` | `100` | requests in progress on a connection | the client waits to open more |
| `http3_initial_window_size` | 1 MiB | request-body bytes a client may send on a stream before the server has taken them | the client waits |
| `http3_connection_window_size` | 4 MiB | the same, for all streams of a connection together | the client waits |
| `http3_max_connections` | `10000` | QUIC connections of the server | first packets are ignored |
| `http3_retry` | `:auto` | | see above |
| `alt_svc_max_age` | `86400` | seconds a client may remember the `alt-svc` header | |
| `max_header_size` | 32 KiB | request head (announced as `SETTINGS_MAX_FIELD_SECTION_SIZE`) | `431`; the connection stays. Four times that ends the connection (`H3_EXCESSIVE_LOAD`). |
| `max_body_size` | 50 MiB | request body | `413`, and the client is asked to stop; the connection stays |
| `timeout` | 40 s | silence from the client | the connection is dropped |

A request head is measured as HTTP/2 does it: the bytes of every name and
value plus 32 per field. At most 128 fields are taken. The windows grow up to
four times their initial size on connections that keep them full.

A client that cancels more than 1000 streams at once, or more than 33 per
second after that, has its connection closed with `H3_EXCESSIVE_LOAD`.
`max_pending_output` does not apply: a QUIC connection sends only what its
congestion window allows, and a response waits in the memory the handler
gave it.

[`Facil.http3_stats()`](@ref Facil.http3_stats) counts connections,
handshakes, streams, requests, resets, Retry packets, stateless resets and
datagrams for the process.

## Performance

Measured against the same server's HTTP/2 and HTTPS/1.1, with `curl` as the
client on loopback on macOS (median of 3 runs, inline handlers; the second
number is the server's CPU time per megabyte or per request):

| Shape | HTTP/3 | HTTP/2 | HTTPS/1.1 |
|:--|--:|--:|--:|
| 1 MiB down, one after another | 323 MB/s, 3.06 ms/MB | 503 MB/s, 0.73 ms/MB | 428 MB/s, 0.56 ms/MB |
| 1 MiB down, 50 at once on one connection | 316 MB/s, 3.14 ms/MB | 532 MB/s, 0.68 ms/MB | 529 MB/s, 0.68 ms/MB |
| 5 MB up, one after another | 517 MB/s, 1.48 ms/MB | 456 MB/s, 0.94 ms/MB | 478 MB/s, 0.87 ms/MB |
| 13-byte reply, 100 at once on one connection | 44,128 req/s, 9.3 µs | 37,598 req/s, 8.3 µs | 23,704 req/s, 19.4 µs |
| 13-byte reply, 4 curl processes × 100 at once | 83,947 req/s, 6.9 µs | 108,556 req/s, 5.4 µs | see below |

- Large responses cost about four times the CPU of HTTP/2 and reach about
  60% of its rate. QUIC encrypts and sends every packet from the server
  process, and macOS takes one UDP datagram per system call: a profile has
  85% of the reactor thread in `sendto` and under 5% in Facil, ngtcp2 and
  nghttp3 together. Linux can take a burst in one call (`UDP_SEGMENT`);
  Facil uses that when the kernel accepts it, and it has not been measured.
- Uploads and small replies on one connection are level with the TCP
  protocols: there the server's CPU per small request is within 15% of
  HTTP/2. With four client processes HTTP/2 answers 29% more.
- All QUIC connections of a server share one reactor thread (see
  [Threads](#Threads)).
- A response body is not copied: packets are built from the memory the
  handler returned, which stays pinned until the client has acknowledged it.

There is no Node.js column: Node has no stable HTTP/3 server. The conditions,
the task-handler numbers and a comparison with a bare C server on the same
QUIC libraries are in
[`bench/http3/README.md`](https://github.com/aryan-juliahub/Facil.jl/blob/main/bench/http3/README.md).

## Not implemented

- **0-RTT and session-ticket address tokens**, as described above.
- **WebSockets over HTTP/3** (RFC 9220) and **WebTransport**. A browser opens
  a WebSocket over HTTP/1.1 or HTTP/2, which works as before.
- **Server push**, **priorities** (the `priority` header and
  `PRIORITY_UPDATE` are accepted and ignored) and **trailers**.
- **QUIC datagrams.**
- **QUIC on several threads at once** (a UDP socket per reactor thread), and
  HTTP/3 in the workers of [`Facil.cluster`](@ref).
- **Replies from the address a packet was sent to.** On a host with several
  addresses, bind the one clients use rather than `0.0.0.0`; otherwise the
  operating system picks the source address of replies by its routing table.
- **ECN** marks are not reported to the client.
- **Connection migration and QUIC version 2** are ngtcp2's; version 2 is
  tested with one client, a migration with none.
- **`max_pending_output`**, and the access log's client address (it shows
  `[unknown]` for HTTP/3 requests).
- **Linux has not been run.** The Linux code paths (epoll, and bursts sent
  with `UDP_SEGMENT`) were written and not yet built or tested; everything
  on this page was verified on macOS.

## What it is built on

QUIC is [ngtcp2](https://github.com/ngtcp2/ngtcp2) 1.26, compiled into
Facil's C library; HTTP/3 framing and QPACK are
[nghttp3](https://github.com/ngtcp2/nghttp3) (`nghttp3_jll`); the handshake is
OpenSSL's. ngtcp2 calls its OpenSSL backend experimental.

Tested against `curl` 8.23 (ngtcp2), Chrome 158 (its own QUIC stack, with
`--origin-to-force-quic-on`), aioquic 1.2 (Python, its own QUIC and TLS
stacks) and OpenSSL 3.5's QUIC client.

## See also

- [HTTPS](tls.md) for certificates, and [HTTP/2](http2.md).
- [Deployment](deployment.md) for proxies and ports.
- [Limits](../reference/limits.md) and
  [Configuration](../reference/configuration.md).
