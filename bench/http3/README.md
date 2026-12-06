# HTTP/3 beside HTTPS/1.1 and HTTP/2

A small measurement beside the [scoreboard](../scoreboard/README.md), which
measures HTTP/1.1 against Node. It is not part of the scoreboard's rows, and
it is not a comparison with Node: Node has no stable HTTP/3 server.

```sh
python3 bench/http3/run.py --curl3 /path/to/curl-with-http3     # about 10 minutes
python3 bench/http3/run.py --curl3 ... --runs 1 --only "1 MiB down"
```

`run.py` starts `server.jl` (HTTPS with `http3 = true`, port 3896) with
inline handlers on one Julia thread and with task handlers on four, and asks
it over HTTP/3, HTTP/2 and HTTPS/1.1 with `curl`, waiting for the machine to
be 90% idle before every run. Run nothing else meanwhile.

## What the numbers are, and are not

- **The client is `curl`,** one thread, because no HTTP/3 load generator is
  installed here. `--curl3` must be a curl built with HTTP/3 (ngtcp2); HTTP/2
  and HTTPS/1.1 use `--curl` (default: the system curl). The two curls are
  different builds.
- For small replies the client is the limit, not the server. Each cell
  therefore has a second number: **CPU time the server process spent per
  request or per megabyte** (`getrusage`, user plus system, read over
  HTTPS/1.1 before and after each run). That number does not depend on how
  fast the client is.
- Loopback on macOS. macOS sends one UDP datagram per system call; Linux can
  hand the kernel a burst (`UDP_SEGMENT`), which Facil uses when it can and
  which is **not measured here**.
- The baseline for "what the QUIC libraries cost by themselves" is a bare C
  server on the same ngtcp2, nghttp3 and OpenSSL with a constant reply, no
  facil.io and no Julia. It is not in this repository.

## Results

What curl saw, and the server's CPU time per megabyte or per request. Median
of 3 runs, inline handlers on one Julia thread. Apple M5 Pro, macOS 27.2,
Julia 1.13.4, OpenSSL 3.5.8, ngtcp2 1.26.0, nghttp3 1.19.0, curl 8.23.0
(HTTP/3) and the system curl (HTTP/2, HTTPS/1.1), client and server on one
machine over loopback, 5 December 2026. The machine was 95% to 98% idle
before every run.

| Shape | HTTP/3 | HTTP/2 | HTTPS/1.1 |
|:--|--:|--:|--:|
| 1 MiB down, one after another | 323 MB/s, 3.06 ms/MB | 503 MB/s, 0.73 ms/MB | 428 MB/s, 0.56 ms/MB |
| 1 MiB down, 50 at once on one connection | 316 MB/s, 3.14 ms/MB | 532 MB/s, 0.68 ms/MB | 529 MB/s, 0.68 ms/MB |
| 5 MB up, one after another | 517 MB/s, 1.48 ms/MB | 456 MB/s, 0.94 ms/MB | 478 MB/s, 0.87 ms/MB |
| 13-byte reply, 100 at once on one connection | 44,128 req/s, 9.3 µs | 37,598 req/s, 8.3 µs | 23,704 req/s, 19.4 µs |
| 13-byte reply, 4 curl processes × 100 at once | 83,947 req/s, 6.9 µs | 108,556 req/s, 5.4 µs | see below |

With task handlers on four threads: 314 and 312 MB/s down, 481 MB/s up,
45,757 and 73,651 requests per second; the CPU per megabyte is the same and
the CPU per small request is 31 and 13 µs (HTTP/2: 29 and 18 µs).

- **Large responses cost HTTP/3 about four times the CPU of HTTP/2** and
  reach about 60% of its rate. A profile of the server during the first
  shape has 85% of the reactor thread's samples in `sendto`: one system call
  for every 1.4 kB datagram. AES-GCM is 4%, `recvfrom` 4%, and everything in
  ngtcp2, nghttp3 and Facil's own code together under 5%. macOS offers no
  call that sends several datagrams at once, so there is nothing left to
  save in user space; Linux has one (`UDP_SEGMENT`), which is not measured.
- **Uploads are not behind:** the client does the sending.
- **Small replies:** on one connection HTTP/3 is ahead of both TCP protocols
  with this client, and the server's CPU per request is within 15% of
  HTTP/2. With four curl processes HTTP/2 is 29% ahead.
- **HTTPS/1.1 with four curl processes is not in the table:** curl opens 100
  connections per process for it and about a third of the requests failed
  in every run (13,341 to 13,859 of 20,000 answered). Not looked into; the
  HTTP/2 and HTTP/3 runs had no failed request.
- **The bare C server** on the same libraries, with a constant reply:
  284 and 270 MB/s down, 41,303 requests per second on one connection and
  115,757 with four processes. Facil is 14% and 17% ahead for large
  responses and 7% ahead on one connection, and 27% behind with four
  processes. Its CPU time was not captured reliably and is not quoted.
- One client program, one machine, loopback, no packet loss, no handshake
  rate. These numbers say what HTTP/3 costs next to the other protocols of
  the same server; they do not rank it against other HTTP/3 servers.
