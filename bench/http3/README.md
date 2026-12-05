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

None recorded yet: the driver has not had a quiet machine.
