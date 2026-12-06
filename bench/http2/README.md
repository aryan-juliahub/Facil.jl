# HTTP/2 throughput: Facil and Node's `http2` module

A small comparison beside the [scoreboard](../scoreboard/README.md), which
measures HTTP/1.1. It is not part of the scoreboard's 100 rows.

```sh
python3 bench/http2/run.py                 # 3 runs of 8 s per cell, about 12 minutes
python3 bench/http2/run.py --runs 1 --seconds 4
```

`run.py` builds the load client, starts each server in turn on port 3710 and
waits for the machine to be 90% idle before every run. Run nothing else
meanwhile.

| File | What it is |
|:--|:--|
| `h2bench.c` | Load client on nghttp2 (the library Julia ships): plain TCP, prior knowledge, one thread per connection, a fixed number of `GET` requests in progress on each. Counts a stream that is reset or not `200` as an error. |
| `server.mjs` | Node `http2.createServer` with the `stream` event (Node's fastest API) |
| `server_compat.mjs` | Node `http2.createServer` with a `(req, res)` handler, as Express-style code uses it |
| `server.jl` | Facil; `inline = true` on one Julia thread, or task handlers with `-t 4` |

Both Node servers raise `maxSessionMemory`; with the default 10 MB Node resets
about 2% of the streams in the last shape. All servers allow 1000 concurrent
streams. A "tiny reply" is 13 bytes of text.

## Results

Requests per second, median of 3 runs (min–max). Apple M5 Pro, macOS 27.2,
Julia 1.13.4, Node v22.23.2, nghttp2 1.70 as shipped with that Julia, client and server on one
machine over loopback, 5 December 2026. No run had an error.

| Shape | Node `http2`, stream API | Node `http2`, compat API | Facil, inline | Facil, task handlers | Facil inline ÷ best Node | Facil tasks ÷ best Node |
|:--|--:|--:|--:|--:|--:|--:|
| Tiny reply, 100 connections × 1 stream | 119,422 (119,191–120,385) | 73,247 (73,162–73,679) | 215,469 (215,284–216,207) | 142,095 (141,887–142,938) | 1.80× | 1.19× |
| Tiny reply, 1 connection × 100 streams | 258,663 (256,777–259,482) | 166,979 (155,060–168,691) | 576,136 (574,036–580,145) | 526,649 (525,614–529,690) | 2.23× | 2.04× |
| Tiny reply, 8 connections × 100 streams | 252,112 (251,726–252,651) | 161,039 (151,077–162,302) | 744,790 (738,316–747,879) | 520,205 (514,745–526,063) | 2.95× | 2.06× |
| 100 KB reply, 100 connections × 1 stream | 64,488 (64,351–64,555) | 46,889 (45,919–46,945) | 83,375 (79,526–84,966) | 75,734 (74,403–77,989) | 1.29× | 1.17× |
| 100 KB reply, 1 connection × 100 streams | 96,798 (96,117–97,219) | 78,198 (77,646–79,543) | 136,055 (135,792–136,257) | 113,530 (113,255–113,626) | 1.41× | 1.17× |

99th percentile latency in milliseconds, median of 3 runs:

| Shape | Node `http2`, stream API | Node `http2`, compat API | Facil, inline | Facil, task handlers |
|:--|--:|--:|--:|--:|
| Tiny reply, 100 connections × 1 stream | 1.00 | 1.90 | 0.56 | 0.90 |
| Tiny reply, 1 connection × 100 streams | 0.95 | 1.24 | 0.30 | 0.34 |
| Tiny reply, 8 connections × 100 streams | 5.96 | 8.21 | 1.72 | 1.79 |
| 100 KB reply, 100 connections × 1 stream | 1.85 | 3.11 | 1.35 | 1.54 |
| 100 KB reply, 1 connection × 100 streams | 2.12 | 2.29 | 0.81 | 1.04 |

What the numbers do not say:

- Node runs JavaScript on one thread. Facil with inline handlers also uses
  one thread (the reactor) plus Julia's garbage collector; with task handlers
  it uses four Julia threads beside the reactor, so that column compares
  more cores.
- With one connection the load client is one thread. It is close to its limit
  in the 100-stream shapes, so those numbers are lower bounds for every
  server.
- Everything is plain TCP on loopback, on macOS. Nothing here was measured
  over TLS or on Linux.

## WebSocket echo: HTTP/1.1 upgrade and HTTP/2 streams

```sh
python3 bench/http2/ws_run.py              # 3 runs of 6 s per cell, about 8 minutes
```

`ws_run.py` starts one Facil server (`ws_server.jl`: one Julia thread, one
reactor, callbacks on the reactor) and drives it with `wsbench.c`, which
speaks both transports with the same frames: every WebSocket sends a binary
message, waits for its echo and sends the next. Over HTTP/1.1 each WebSocket
has its own connection and three client threads share them; over HTTP/2
(RFC 8441) each connection has one client thread and carries the given
number of WebSockets as streams.

Messages per second, median of 3 runs (min-max). Same machine and software
as above, loopback, 5 December 2026, machine 94% to 97% idle before each run.

| Message | Shape | msgs/s, median (min-max) | MiB/s | p99 ms | errors |
|:--|:--|--:|--:|--:|--:|
| 64 B | HTTP/1.1, 10 connections | 255,849 (254,022-256,339) | 15.6 | 0.07 | 0 |
| 64 B | HTTP/2, 1 connection x 10 streams | 179,297 (178,184-179,489) | 10.9 | 0.08 | 0 |
| 64 B | HTTP/2, 10 connections x 1 stream | 203,859 (203,473-204,446) | 12.4 | 0.09 | 0 |
| 64 B | HTTP/1.1, 100 connections | 266,904 (246,225-267,669) | 16.3 | 0.68 | 0 |
| 64 B | HTTP/2, 1 connection x 100 streams | 381,219 (374,881-382,474) | 23.3 | 0.30 | 0 |
| 64 B | HTTP/2, 10 connections x 10 streams | 426,352 (426,004-426,628) | 26.0 | 0.29 | 0 |
| 16 KB | HTTP/1.1, 10 connections | 181,868 (181,444-182,099) | 2841.7 | 0.11 | 0 |
| 16 KB | HTTP/2, 1 connection x 10 streams | 127,553 (127,500-128,106) | 1993.0 | 0.11 | 0 |
| 16 KB | HTTP/2, 10 connections x 1 stream | 120,558 (120,484-120,934) | 1883.7 | 0.13 | 0 |
| 16 KB | HTTP/1.1, 100 connections | 189,773 (188,963-189,857) | 2965.2 | 0.86 | 0 |
| 16 KB | HTTP/2, 1 connection x 100 streams | 153,522 (151,970-153,908) | 2398.8 | 0.80 | 0 |
| 16 KB | HTTP/2, 10 connections x 10 streams | 177,536 (176,748-177,667) | 2774.0 | 0.71 | 0 |
| 256 KB | HTTP/1.1, 10 connections | 31,434 (31,425-31,514) | 7858.5 | 0.39 | 0 |
| 256 KB | HTTP/2, 1 connection x 10 streams | 13,948 (13,939-13,967) | 3487.1 | 0.80 | 0 |
| 256 KB | HTTP/2, 10 connections x 1 stream | 14,864 (14,819-14,903) | 3716.0 | 0.79 | 0 |
| 256 KB | HTTP/1.1, 100 connections | 26,452 (26,356-26,472) | 6613.0 | 4.41 | 0 |
| 256 KB | HTTP/2, 1 connection x 100 streams | 13,950 (13,946-13,980) | 3487.4 | 2.26 | 0 |
| 256 KB | HTTP/2, 10 connections x 10 streams | 14,204 (14,193-14,265) | 3551.0 | 7.82 | 0 |

What the numbers say, and do not:

- Small messages cost about the same either way. Ten sockets on HTTP/2 are
  0.70x to 0.80x of ten HTTP/1.1 connections: each message takes a task hop
  between the stream and the WebSocket. A hundred sockets on one or ten
  HTTP/2 connections are 1.4x to 1.6x of a hundred HTTP/1.1 connections,
  because many messages share each read and write of the socket.
- Large messages are slower over HTTP/2: 0.66x to 0.94x at 16 KB and 0.44x to
  0.54x at 256 KB. A message is cut into 16 KiB frames in both directions and
  copied between the stream and the WebSocket, where HTTP/1.1 reads it from,
  and writes it to, the socket directly.
- With one HTTP/2 connection the load client is one thread and is part of
  what is measured; the HTTP/1.1 client has three.
- Plain TCP on loopback, macOS. Not measured over TLS or on Linux.
