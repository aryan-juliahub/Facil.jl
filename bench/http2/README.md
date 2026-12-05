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
