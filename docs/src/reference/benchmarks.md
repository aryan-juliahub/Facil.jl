# [Benchmarks](@id benchmarks)

This page is the full record of how Facil performs against Node.js: all 100
rows of the scoreboard, including the ones where Facil is behind, the
conditions they were measured under, and how to reproduce them. For advice
drawn from these numbers, see [Performance tuning](../guide/performance.md).

Facil is compared against Node.js on every row of a scoreboard, using for each
row the fastest Node option for that job: `node:http` (with `cluster` for several
cores), `node:https`, uWebSockets.js or `ws` for WebSockets. The target for every
row is at least 1.0× Node.

![Dumbbell chart of requests per second for Facil.jl and Node.js on 23 scoreboard rows, log scale. Facil is ahead on 21 rows, from 1.01× to 1.60×, and behind on 256 KB WebSocket echo with 10 connections (0.98×, approved exception) and 100 connections (0.98×).](../assets/bench-throughput-light.svg)

![Facil ÷ Node ratio for all 100 scoreboard rows, sorted, log scale: 79 rows at or above 1.0×, 4 failing rows (2 within 5% of Node, the worst 0.55×), and 17 approved exceptions, the lowest being start-up (0.041×) and first request (0.0073×).](../assets/bench-ratio-light.svg)

The charts are drawn by `python3 bench/scoreboard/chart.py` from
`bench/scoreboard/chart_data.csv` (light and dark variants in
`docs/src/assets/`).

## Conditions

- Machine: Apple M5 Pro, 15 cores, macOS. Julia 1.13.0, Node v22.23.2.
- Client and server on the same machine, over loopback.
- 3 runs per cell. Each cell shows the median and, in brackets, the min–max.
- Before each run the driver checks that the machine is at least 90% idle, that
  the port belongs to the server it started, and that the endpoint returns the
  right status and body.
- Ratio is Facil/Node when higher is better (↑) and Node/Facil when lower is better
  (↓), so above 1 favours Facil.
- Clients, parameters and the Facil setup (handler mode, Julia threads, reactor
  threads) for each row are in `bench/scoreboard/rows.json`.
- Flags: `client` means the load client reached 90% of its cores, so the number
  is a lower bound; `errors` means non-2xx, reset or stuck responses were seen.
- Every Facil server runs with `JULIA_NUM_GC_THREADS=4`, the scoreboard default.
  See [One GC thread on Apple silicon](@ref bench-gc1) for the setting the
  deployment guide recommends on that hardware.

Every row comes from one tree (`d685ea7`, 29 November 2026): the full run [1],
except rows that a rerun re-measured on both sides [2] (every row whose verdict
differed from the numbers published before, and every row with a spread above
5% on either side) and four rows that a third run settled because [1] and [2]
disagreed on them [3]. Later the same day 19 rows were rerun on the tree with
the A28 measurement change and facil.io patch 28 ([5] to [8]). The Run column
names the source. No Facil server crashed in any run.

The four rows with 100 KB of garbage per request (21a-p99, 21a-p999, 21b,
21b-p99) were rerun on 30 November with the Facil server started with
`--heap-target-increment=64M` [9]; see
[Tuning the collector](@ref perf-gc-increment). Rows 23a and 23b were rerun the
same day after facil.io patch 30 [11].

Rows 25, 31-p99 and 31-cpu were rerun on 30 November after the streamed-body
changes [12]. Row 25 went from 0.21× to 0.98× (2,246 requests per CPU-second
on the previous `main` in the same session, 10,345 now); rows 31 did not move.

Rows 7-c10, 7-c100, 7-c1000, 7b-64, 7b-1k, 7b-16k, A26, A27 and 26 were rerun
on 30 November with facil.io patch 29 [13]; the three 256 KB echo rows pass.

## Scoreboard

82 rows pass, 2 fail and 16 are approved exceptions.

| Row | Name | Metric | Facil | Node | Node opponent | Ratio | Verdict | Flags | Run |
|---|---|---|---|---|---|---|---|---|---|
| A1 | Tiny reply, 1 core | rps (↑) | 227,856 (227,272–227,961) | 164,839 (163,880–166,251) | node:http | 1.38× | PASS |  | [1] |
| A2 | 150-byte JSON, 1 core | rps (↑) | 220,812 (220,523–221,490) | 149,007 (148,739–150,252) | node:http | 1.48× | PASS |  | [1] |
| A3 | POST echo | rps (↑) | 200,890 (194,730–201,251) | 129,989 (129,154–130,828) | node:http | 1.55× | PASS |  | [1] |
| A4 | 100 KB response | rps (↑) | 102,752 (100,609–103,123) | 79,854 (79,852–81,465) | node:http | 1.29× | PASS |  | [1] |
| A5 | 1 MB response | rps (↑) | 16,161 (16,132–16,265) | 15,483 (15,458–15,490) | node:http | 1.04× | PASS |  | [1] |
| A6 | CPU-bound handler (FNV 3x16 KB), 1 core | rps (↑) | 16,990 (15,155–17,029) | 16,917 (16,425–17,015) | node:http | 1.00× | PASS |  | [2] |
| A7 | CPU-bound handler, 2 cores | rps (↑) | 36,618 (35,985–36,923) | 36,027 (35,973–36,067) | cluster W=2 | 1.02× | PASS |  | [1] |
| A8 | CPU-bound handler, 4 cores | rps (↑) | 68,732 (68,436–68,919) | 63,564 (63,464–63,590) | cluster W=4 | 1.08× | PASS |  | [1] |
| A9 | 1M requests, 10 per connection (client resets) | rps (↑) | 186,987 (186,951–187,343) | 146,959 (146,910–147,869) | node:http | 1.27× | PASS |  | [1] |
| A9-p99 | 1M requests, 10 per connection: p99 | p99_ms (↓) | 1.21 (1.19–1.23) | 6.26 (6.23–6.48) | node:http | 5.17× | PASS |  | [1] |
| A10 | 10,000 keep-alive connections: server CPU per request | cpu_us_per_req (↓) | 5.91 (5.25–6.54) | 8.56 (8.56–8.85) | node:http | 1.45× | PASS | facil:errors | [3] |
| A11 | gzip responses (100 KB JSON, level 6, off the event loop) | rps (↑) | 12,044 (11,880–12,277) | 7,663 (7,530–7,688) | node:http | 1.57× | PASS |  | [1] |
| A12a | Upload 1 KB, in memory | rps (↑) | 203,473 (203,080–205,679) | 138,202 (136,355–138,544) | node:http | 1.47× | PASS |  | [1] |
| A12b | Upload 64 KB, in memory | rps (↑) | 108,692 (107,741–109,265) | 70,389 (70,326–70,431) | node:http | 1.54× | PASS |  | [1] |
| A12c | Upload 1 MB, in memory | rps (↑) | 12,669 (12,655–12,695) | 9,174 (9,158–9,186) | node:http | 1.38× | PASS |  | [1] |
| A13a | TLS handshakes, ECDSA full, 10 clients | rps (↑) | 7,199 (7,057–7,223) | 6,702 (6,695–6,725) | node:https | 1.07× | PASS |  | [1] |
| A13b | TLS handshakes, RSA full, 10 clients | rps (↑) | 2,252 (2,248–2,269) | 2,205 (2,201–2,207) | node:https | 1.02× | PASS |  | [1] |
| A13c | TLS handshakes, RSA resumed, 10 clients | rps (↑) | 8,200 (8,094–8,204) | 7,957 (7,853–8,002) | node:https | 1.03× | PASS |  | [1] |
| A14 | WebSocket broadcast, 1,000 subscribers x 1,000 Hz | deliveries_per_s (↑) | 999,948 (839,124–999,951) | 654,232 (451,196–879,396) | uWebSockets.js | 1.53× | PASS |  | [5] |
| A15a | Streaming 10 x 1 KB chunks, no delay, 50 conns | rps (↑) | 163,157 (161,515–163,264) | 92,032 (90,635–92,117) | node:http | 1.77× | PASS | facil:client | [1] |
| A15b | Streaming 100 x 16 KB chunks, no delay | rps (↑) | 3,835 (3,712–3,859) | 3,825 (3,787–3,838) | node:http | 1.00× | PASS | facil:client, node:client | [1] |
| A15c | Streaming 10 x 1 MB chunks, no delay | rps (↑) | 1,348 (1,324–1,348) | 1,334 (1,332–1,357) | node:http | 1.01× | PASS |  | [1] |
| A16 | Keep-alive, 1,000 connections | rps (↑) | 209,003 (206,619–210,393) | 132,794 (122,326–135,431) | node:http | 1.57× | PASS |  | [7] |
| A17 | Keep-alive, 10,000 connections | rps (↑) | 173,886 (75,274–292,069) | 118,918 (116,922–122,429) | node:http | 1.46× | PASS | facil:errors | [7] |
| A18 | Keep-alive, 5,000 connections: p99 | p99_ms (↓) | 28.4 (28.3–28.8) | 61.3 (60.0–61.8) | node:http | 2.16× | PASS |  | [7] |
| A19a | 2 request headers | rps (↑) | 213,825 (213,734–217,712) | 150,087 (149,639–150,912) | node:http | 1.42× | PASS |  | [1] |
| A19b | 12 request headers | rps (↑) | 184,516 (183,977–184,601) | 119,901 (119,241–121,155) | node:http | 1.54× | PASS |  | [1] |
| A19c | 40 request headers | rps (↑) | 125,385 (124,354–125,946) | 65,050 (64,852–65,247) | node:http | 1.93× | PASS |  | [1] |
| A19d | 100 request headers | rps (↑) | 72,052 (70,444–72,236) | 32,665 (32,590–32,722) | node:http | 2.21× | PASS |  | [1] |
| A19e | 4 KB cookie | rps (↑) | 198,990 (197,888–199,400) | 144,304 (144,160–145,115) | node:http | 1.38× | PASS |  | [1] |
| A19f | 2 KB query string, parsed | rps (↑) | 40,038 (39,274–40,137) | 38,036 (37,719–38,094) | node:http | 1.05× | PASS |  | [1] |
| A20a | Pipelining depth 1 | rps (↑) | 230,405 (229,307–232,349) | 160,232 (157,953–160,313) | node:http | 1.44× | PASS | facil:client | [1] |
| A20b | Pipelining depth 4 | rps (↑) | 346,357 (345,418–348,243) | 224,526 (223,253–225,211) | node:http | 1.54× | PASS |  | [1] |
| A20c | Pipelining depth 16 | rps (↑) | 373,910 (370,701–378,774) | 242,160 (239,408–242,480) | node:http | 1.54× | PASS |  | [1] |
| A21 | Fixed 50k req/s: p99 | p99_ms (↓) | 0.0561 (0.0558–0.0569) | 0.0626 (0.0623–0.0632) | node:http | 1.12× | PASS |  | [1] |
| A22 | Fixed 100k req/s: p99 | p99_ms (↓) | 0.0588 (0.0555–0.0602) | 0.091 (0.0903–0.0911) | node:http | 1.55× | PASS |  | [3] |
| A24 | JSON parse 1 KB POST | rps (↑) | 135,959 (135,638–136,514) | 110,912 (110,362–111,367) | node:http | 1.23× | PASS |  | [1] |
| A25a | Float sum handler (1e5 floats) | rps (↑) | 87,466 (87,457–87,628) | 15,479 (15,386–15,566) | node:http | 5.65× | PASS |  | [1] |
| A25b | FNV-1a over 4 KB handler | rps (↑) | 128,470 (128,045–128,544) | 102,126 (101,322–102,214) | node:http | 1.26× | PASS |  | [1] |
| A26 | Task-based tiny handler, 4 Julia threads | rps (↑) | 195,346 (194,416–196,060) | 169,071 (168,223–169,189) | node:http | 1.16× | PASS |  | [13] |
| A27 | HTTPS JSON, keep-alive | rps (↑) | 143,687 (142,277–145,387) | 125,001 (124,751–125,034) | node:https | 1.15× | PASS |  | [13] |
| A28 | Memory per idle WebSocket (10,000 open) | bytes_per_conn (↓) | 351 (310–360) | 639 (632–644) | uWebSockets.js | 1.82× | PASS |  | [5] |
| A29 | WebSocket echo 64 B, 100 connections | msgs_per_s (↑) | 270,300 (268,102–275,038) | 264,963 (261,535–270,780) | uWebSockets.js | 1.02× | PASS |  | [5] |
| A30 | WebSocket echo 64 B, 100 connections, vs ws | msgs_per_s (↑) | 270,300 (268,102–275,038) | 210,840 (209,472–212,777) | ws | 1.28× | PASS |  | [5] |
| 1 | CPU-bound handler, 8 cores | rps (↑) | 125,531 (125,389–125,863) | 122,345 (120,926–123,354) | cluster W=8 | 1.03× | PASS |  | [1] |
| 2 | Tiny reply (JSON), 4 cores | rps (↑) | 185,503 (185,364–186,503) | 179,116 (178,977–179,502) | cluster W=4 | 1.04× | PASS |  | [1] |
| 3 | Tiny reply (JSON), 8 cores | rps (↑) | 170,659 (169,829–170,769) | 168,489 (168,355–169,130) | cluster W=8 | 1.01× | PASS |  | [1] |
| 4 | Async (task) handler, tiny reply, 1 reactor + 2 Julia threads | rps (↑) | 208,510 (206,502–209,001) | 155,141 (153,256–155,406) | node:http | 1.34× | PASS |  | [1] |
| 5a | HTTPS 100 KB, no-copy body | rps (↑) | 37,265 (37,217–37,339) | 30,048 (30,013–30,074) | node:https | 1.24× | PASS |  | [1] |
| 5b | HTTPS 1 MB, no-copy body | rps (↑) | 4,670 (4,648–4,683) | 4,058 (4,037–4,069) | node:https | 1.15× | PASS |  | [1] |
| 6a | Paced streaming from a Julia task, 10 x 1 KB, 1 ms apart | rps (↑) | 19,141 (19,088–19,144) | 8,230 (8,134–8,356) | node:http | 2.33× | PASS | facil:client | [1] |
| 6b | Paced streaming from a Julia task, 100 x 16 KB, 1 ms apart | rps (↑) | 1,878 (1,871–1,885) | 833 (825–833) | node:http | 2.25× | PASS | facil:client | [1] |
| 6c | Paced streaming from a Julia task, 1000 x 1 KB, 1 ms apart | rps (↑) | 183 (183–183) | 66.7 (66.7–66.7) | node:http | 2.75× | PASS |  | [1] |
| 7-c10 | WebSocket echo 256 KB, 10 connections | msgs_per_s (↑) | 36,844 (36,793–37,015) | 35,683 (35,451–36,114) | uWebSockets.js | 1.03× | PASS |  | [13] |
| 7-c100 | WebSocket echo 256 KB, 100 connections | msgs_per_s (↑) | 30,404 (30,399–30,452) | 29,625 (29,573–29,894) | uWebSockets.js | 1.03× | PASS |  | [13] |
| 7-c1000 | WebSocket echo 256 KB, 1000 connections | msgs_per_s (↑) | 20,263 (17,701–20,293) | 20,033 (19,889–20,439) | uWebSockets.js | 1.01× | PASS |  | [13] |
| 7b-64 | WebSocket echo 64 B, 10 connections | msgs_per_s (↑) | 250,765 (250,345–251,205) | 244,935 (244,017–245,350) | uWebSockets.js | 1.02× | PASS |  | [13] |
| 7b-1k | WebSocket echo 1 KB, 10 connections | msgs_per_s (↑) | 249,650 (248,070–251,584) | 242,462 (241,330–242,764) | uWebSockets.js | 1.03× | PASS |  | [13] |
| 7b-16k | WebSocket echo 16 KB, 10 connections | msgs_per_s (↑) | 192,527 (192,165–193,756) | 186,524 (185,895–187,132) | uWebSockets.js | 1.03× | PASS |  | [13] |
| 8 | WebSocket permessage-deflate, 4 KB JSON echo, 100 connections | msgs_per_s (↑) | 58,944 (58,770–59,292) | 54,721 (54,619–54,814) | uWebSockets.js | 1.08× | PASS |  | [6] |
| 9 | 10 MB chunked upload, buffered | rps (↑) | 718 (713–734) | 490 (489–495) | node:http | 1.47× | PASS |  | [1] |
| 10 | Memory, idle | rss_mb (↓) | 373 (373–374) | 50.8 (50.7–51.0) | node:http | 0.136× | EXCEPTION |  | [1] |
| 10-sysimg | Memory, idle (Facil: PackageCompiler sysimage, /json-only server) | rss_mb (↓) | 326 (326–326) | 50.8 (50.7–51.0) | node:http | 0.156× | EXCEPTION |  | [1] |
| 11 | Memory, 10,000 keep-alive connections under load | rss_max_mb (↓) | 423 (417–439) | 237 (197–242) | node:http | 0.562× | EXCEPTION | facil:errors | [3] |
| 12 | Start-up to first response | startup_ms (↓) | 705 (703–711) | 29.1 (28.7–29.1) | node:http | 0.0413× | EXCEPTION |  | [1] |
| 12-sysimg | Start-up to first response (Facil: PackageCompiler sysimage, /json-only server) | startup_ms (↓) | 273 (273–275) | 29.1 (28.7–29.1) | node:http | 0.106× | EXCEPTION |  | [1] |
| 12-json | Start-up to first response (Facil: plain julia, /json-only server) | startup_ms (↓) | 435 (432–437) | 29.1 (28.7–29.1) | node:http | 0.0669× | EXCEPTION |  | [1] |
| 13 | First request | first_req_ms (↓) | 274 (273–274) | 2.00 (1.99–2.01) | node:http | 0.00733× | EXCEPTION |  | [1] |
| 13-sysimg | First request (Facil: PackageCompiler sysimage, /json-only server) | first_req_ms (↓) | 6.49 (6.28–6.74) | 2.08 (2.03–2.11) | node:http | 0.32× | EXCEPTION |  | [2] |
| 13-json | First request (Facil: plain julia, /json-only server) | first_req_ms (↓) | 6.18 (5.88–6.39) | 2.08 (2.03–2.11) | node:http | 0.336× | EXCEPTION |  | [2] |
| 14 | 200 slow-header connections (slowloris), held after 150 s | held (↓) | 0 (0–0) | 0 (0–0) | node:http | 1.00× | PASS |  | [1] |
| 15 | 200 slow readers of 8 x 1 MB: RSS growth | rss_growth_mb (↓) | 2.10 (1.90–2.20) | 10.1 (9.10–10.2) | node:http | 4.81× | PASS |  | [2] |
| 17a | Handler waits 1 ms (Facil.sleep), 100 connections | rps (↑) | 85,011 (84,337–85,912) | 56,266 (55,217–59,768) | node:http | 1.51× | PASS |  | [2] |
| 17b | Handler waits 1 ms (Facil.sleep), 1000 connections | rps (↑) | 160,048 (158,352–162,003) | 132,388 (130,144–133,137) | node:http | 1.21× | PASS |  | [1] |
| 18a | Handler waits 10 ms (Facil.sleep), 100 connections | rps (↑) | 9,833 (9,827–9,844) | 7,621 (7,608–7,628) | node:http | 1.29× | PASS |  | [1] |
| 18b | Handler waits 10 ms (Facil.sleep), 1000 connections | rps (↑) | 95,453 (94,828–95,612) | 80,120 (79,842–80,761) | node:http | 1.19× | PASS |  | [1] |
| 19 | Build a 50 KB JSON response | rps (↑) | 15,423 (14,897–15,530) | 11,961 (11,810–12,089) | node:http | 1.29× | PASS |  | [2] |
| 19a | Build a 1 KB JSON response | rps (↑) | 173,265 (172,723–174,586) | 128,711 (128,633–129,832) | node:http | 1.35× | PASS |  | [1] |
| 20 | Task-based handler on 1 Julia thread | rps (↑) | 244,732 (244,596–246,066) | 180,170 (179,699–181,436) | node:http | 1.36× | PASS | facil:client | [1] |
| 21a-p99 | 100 KB garbage per request at 10k req/s: p99 | p99_ms (↓) | 0.157 (0.139–0.157) | 0.154 (0.143–0.448) | node:http | 0.984× | EXCEPTION |  | [9] |
| 21a-p999 | 100 KB garbage per request at 10k req/s: p99.9 | p999_ms (↓) | 0.561 (0.385–0.606) | 0.307 (0.205–6.60) | node:http | 0.547× | EXCEPTION |  | [9] |
| 21b | 100 KB garbage per request, max rate | rps (↑) | 203,408 (196,714–209,006) | 127,534 (125,687–132,102) | node:http | 1.59× | PASS |  | [9] |
| 21b-p99 | 100 KB garbage per request, max rate: p99 | p99_ms (↓) | 0.622 (0.611–1.19) | 1.24 (0.922–1.51) | node:http | 2.00× | PASS |  | [9] |
| 21c | 10 KB garbage per request at 10k req/s: p99.9 | p999_ms (↓) | 0.288 (0.288–0.292) | 0.157 (0.156–0.159) | node:http | 0.545× | FAIL |  | [2] |
| 22 | p99.9 at a light 10k req/s | p999_ms (↓) | 0.194 (0.181–0.204) | 0.155 (0.152–0.157) | node:http | 0.798× | FAIL |  | [2] |
| 23a | New connection per request, 100 clients | rps (↑) | 36,743 (36,205–37,542) | 35,425 (33,907–38,129) | node:http | 1.04× | PASS | facil:errors | [11] |
| 23b | New connection per request, 10 clients | rps (↑) | 38,697 (37,981–39,089) | 35,884 (35,489–36,814) | node:http | 1.08× | PASS |  | [11] |
| 24a | Upload 10 MB, default body handling (no spooling) | rps (↑) | 1,004 (1,000–1,007) | 702 (696–707) | node:http | 1.43× | PASS |  | [1] |
| 24b | Upload 100 MB, default body handling (no spooling) | rps (↑) | 121 (121–122) | 74.8 (74.7–75.1) | node:http | 1.62× | PASS |  | [1] |
| 25 | Upload 1 MB streamed through a task: requests per server CPU-second | req_per_cpu_s (↑) | 10,345 (10,258–10,695) | 10,570 (9,945–10,646) | node:http | 0.979× | EXCEPTION |  | [12] |
| 26 | WebSocket broadcast, 10,000 subscribers x 100 Hz | deliveries_per_s (↑) | 201,868 (168,948–204,151) | 229,232 (227,072–271,900) | uWebSockets.js | 0.881× | EXCEPTION | facil:errors, node:errors | [13] |
| 27 | Streamed gzip of 100 KB JSON | rps (↑) | 11,093 (11,052–11,108) | 6,932 (6,731–6,965) | node:http | 1.60× | PASS |  | [1] |
| 28a | Whole response 32 KB (gather-write) | rps (↑) | 150,656 (150,357–151,467) | 106,656 (106,357–106,656) | node:http | 1.41× | PASS | facil:client | [1] |
| 28b | Whole response 100 KB (gather-write) | rps (↑) | 87,904 (87,872–88,160) | 72,085 (71,904–72,768) | node:http | 1.22× | PASS | facil:client | [2] |
| 29 | Whole response 1 MB (gather-write) | rps (↑) | 6,476 (6,453–6,583) | 6,394 (6,380–6,436) | node:http | 1.01× | PASS | facil:client, node:client | [2] |
| 30a | Brotli level 4, 100 KB JSON, on the event loop | rps (↑) | 3,119 (3,114–3,239) | 3,047 (2,915–3,053) | node:http | 1.02× | PASS |  | [1] |
| 30b | zstd level 3, 100 KB JSON, on the event loop | rps (↑) | 9,183 (9,176–9,189) | 8,342 (8,325–8,347) | node:http | 1.10× | PASS |  | [2] |
| 31-p99 | Task handler at 10k req/s: p99 | p99_ms (↓) | 0.17 (0.17–0.172) | 0.142 (0.141–0.143) | node:http | 0.832× | EXCEPTION |  | [12] |
| 31-cpu | Task handler at 10k req/s: server cores used | server_cores (↓) | 0.18 (0.18–0.182) | 0.148 (0.147–0.151) | node:http | 0.819× | EXCEPTION |  | [12] |
| 32 | Longest single pause at 10k req/s, no garbage | max_ms (↓) | 5.36 (3.94–5.60) | 0.567 (0.538–0.7) | node:http | 0.106× | EXCEPTION |  | [2] |

### Failing rows

| Row | What | Ratio |
|---|---|---|
| 22 | p99.9 at a light 10k req/s | 0.80× |
| 21c | 10 KB garbage per request at 10k req/s: p99.9 | 0.55× |

Rows 7-c10, 7-c100 and 7-c1000 (WebSocket echo of 256 KB messages) were level
with uWebSockets.js until facil.io patch 29 (0.969× to 0.995×). Both servers
make one `read` and one `writev` per message and spend about 90% of the reactor
thread in them; the rest is unmasking. A client frame over 64 KiB has a 14-byte
head, so its payload was never 16-byte aligned and Facil's vector unmasking ran
on misaligned words (4.4 µs per 256 KiB instead of 3.3 µs). Patch 29 aligns it:
1.03×, 1.03× and 1.01× in [13], and +1% to +4.6% over the previous `main` in
interleaved runs.

Rows 23a and 23b (a new connection per request) were level with Node until
facil.io patch 30 (0.986× to 1.02× and 0.983× to 1.01× in five sessions). A
60-line C server reads the same as Node and Facil there, even one that never
sleeps, so the Node.js client and the loopback connection set-up are the
limit, not the server's work per request. What the server still decides is
how many segments the client has to take: patch 30 sends a closing reply and
its FIN in one, and Facil went from about 35,600 to 36,700 and 38,700 req/s
(1.04× and 1.08× in [11]; 1.04× and 1.06× in a second session).

Row A17 (10,000 keep-alive connections) passes in [7] (1.46×) but is unstable
on this machine: sessions gave 1.67×, 0.66×, 0.94× and 1.46×, and one Facil run
in [7] was under Node. Its errors are responses stalled for seconds, not
resets, and a 60-line C kqueue server shows the same stalls while Node, slower
per request than the loopback path, does not; see the notes below.

Rows 22 and 21c are latency tails, where Julia's GC pauses show. In row 21c
the server collects 375 times in 21 s, 0.19 ms each: about 50 µs waiting for
the thread that runs Julia's event loop to wake, and the rest marking, walking
the heap's pages and freeing the handler's 10 KB arrays, all while every thread
is stopped. Collecting less often makes each pause longer by the same work, so
no collector setting brings it level. Row 22 allocates 890 bytes per request
(490 inside Facil); its window catches one full collection and one large young
one left from start-up, and in a test without them it was still above Node.
Row 21b-p99 passed once the 100 KB rows ran with
`--heap-target-increment=64M`. The measurements are in
`bench/scoreboard/RESULTS.md` (GC tails, 30 November).

Four rows that pass are level with Node and measured under 1.0× in one run or
one session: A6 (0.976× in [1], 1.00× in [2]), 29 (0.951×, 1.01×), A7 (1.02×,
one run of three at 0.998×) and A15c (1.01×, two runs of three at 0.99×). Row
26, an approved exception, passed on the median of [2] (1.05×) but its runs
were 0.87×, 0.72× and 1.46×, 0.70× in [1] and 0.82× in [6].

### Approved exceptions

These rows are approved exceptions to the "at least 1.0× Node" target
(2026-11-25). `bench/scoreboard/rows.json` gives each an `exception` reason, and
the scoreboard reports them as EXCEPTION, not FAIL, when they are under target.

| Rows | What | Reason |
|---|---|---|
| 10, 10-sysimg, 11 | Memory, idle and with 10,000 connections | Julia runtime start-up and memory cost |
| 12, 12-sysimg, 12-json, 13, 13-sysimg, 13-json | Start-up to first response, first request | Julia runtime start-up and first-request (compilation) cost |
| 25 | 1 MB upload streamed through a task, per CPU-second | 0.98× since 30 November: each chunk is still handed from the reactor to a worker thread; `Stream(on_chunk)` beats Node |
| 31-p99, 31-cpu | Task handler at a light 10k req/s: p99, CPU | Two cross-thread hand-offs per request; `inline = true` beats Node |
| 7-c10 | WebSocket echo 256 KB, 10 connections | macOS kernel networking limit (bound by `writev`); recheck on Linux. Passes since 30 November (1.03×, facil.io patch 29) |
| 26 | WebSocket broadcast to 10,000 subscribers | macOS socket-memory exhaustion and retransmits; recheck on Linux |
| 21a-p99, 21a-p999, 32 | Tail latency and longest pause at 10k req/s | Julia GC pauses; still under target with `JULIA_NUM_GC_THREADS=4` |

The scoreboard starts every Facil server with `JULIA_NUM_GC_THREADS=4`
(`--facil-env KEY=VAL` overrides it); the table header records the value.

### Notes on some rows

- A28 (memory per idle WebSocket): 351 bytes against Node's 639 (1.82×) [5].
  It read 1,653 in [2] because the row divides the server's resident-memory
  growth over 10,000 connections by 10,000, and Facil's growth was mostly the
  garbage of the 10,000 upgrades (about 1.7 KB each), not yet collected.
  After a full collection each connection keeps about 380 bytes of C memory
  and 124 bytes of Julia objects. The driver now asks both servers for a full
  collection (`GET /collect`) before each sample; see `RESULTS.md`.
- A17 (10,000 keep-alive connections): unstable. Sessions on the same code
  gave 1.67×, 0.66×, 0.94× and 1.46×; Facil's runs ranged from 64,347 to
  348,700 req/s, Node's from 99,035 to 123,193. A run has 40 to 80 responses
  stalled for seconds (median latency 37 ms, p99 about 760 ms, longest up to
  10 s), and so does facil.io alone and a 60-line C kqueue server; a C server
  made slower than Node per response has none. It is a macOS loopback effect
  that a server faster than the kernel's path triggers; it needs a Linux run.
- A14 (WebSocket broadcast, 1,000 subscribers): Facil reached the 1,000,000
  deliveries/s the row offers; uWebSockets.js ranged from 257k to 656k, so the
  1.68× mostly reflects Node's variance.
- Rows 19 and 19a (build a JSON response per request) were 0.19× and 0.53×
  until 28 November, and approved exceptions. Then the Facil side built a
  `Dict{String,Any}` per record with `"user$i"` strings and serialised with
  JSON.jl; of the 377 µs per 50 KB response, 274 µs was building the
  dictionaries and 101 µs writing them. It now builds a named tuple per
  record, joins the strings as Node's source does (`"user" * string(i)` for
  `'user' + i`) and calls [`json_response`](@ref): 46 µs. Both sides still
  build every record and serialise it on every request, and the bodies parse
  to equal values (Facil's is 0.9% longer: it writes `3.0` where Node writes
  `3`). With the old strings (`"user$i"`) and `json_response` the rows are
  0.70× and 1.12×; with JSON.jl on the same named tuples 0.68× and 1.12×; with
  JSON3.jl on structs 0.77× and 1.11×. A1 and A2, rerun alongside as a check,
  were 1.44× and 1.51×.
- Row 25 (30 November: 0.98×, see above) fell from 0.74× to 0.21× between 25 and 29 November: at the same request rate
  the Facil server uses about 4.6 cores where it used 1.6. The 25 November
  number came from code that set Julia's idle-thread spin to zero for
  task-handler servers, removed before the first release commit. With Julia's
  default spin (100 µs) the worker threads spin between chunk hand-offs and
  rarely sleep. Starting Julia with `JULIA_THREAD_SLEEP_THRESHOLD=0` gives
  8,832 requests per CPU-second (0.71×; Facil side only, 27 November).
  Measured again on 29 November: 2,447 by default and 8,996 with the
  variable ([Performance tuning](@ref perf-sleep-threshold)).
- Row A19d (100 request headers) went from 0.98× to 2.14× on 29 November:
  each header was looked up in the request's header map before it was added,
  about 4,800 string comparisons for 98 custom names.
- Start-up (12, 12-sysimg, 12-json) was 15–26% slower on 26 November than on
  25 November: `serve!` compiled its keyword handling for each script's handler
  and keyword types at the first call (about 230 ms). It now passes the
  keywords to precompiled code: 705, 273 and 435 ms here. First request with
  the sysimage or the `/json`-only server (13-sysimg, 13-json) was 5.2 and
  5.1 ms on 26 November and is 6.5 and 6.2 ms here; that change was not traced
  to a commit.
- Row 20 runs a task-handler server on one Julia thread. With one thread Facil
  runs handlers inline, so this row measures inline handlers.

## HTTP/2

HTTP/2 is measured apart from the scoreboard, against Node's `http2` module,
with a load client built on nghttp2 (`bench/http2`: plain TCP, prior
knowledge, one thread per connection). Requests per second, median of 3 runs
(min–max), on the machine above with Julia 1.13.4, 5 December 2026. No run
had an error.

| Shape | Node `http2`, stream API | Node `http2`, compat API | Facil, inline | Facil, task handlers | Facil inline ÷ best Node | Facil tasks ÷ best Node |
|:--|--:|--:|--:|--:|--:|--:|
| Tiny reply, 100 connections × 1 stream | 119,422 (119,191–120,385) | 73,247 (73,162–73,679) | 215,469 (215,284–216,207) | 142,095 (141,887–142,938) | 1.80× | 1.19× |
| Tiny reply, 1 connection × 100 streams | 258,663 (256,777–259,482) | 166,979 (155,060–168,691) | 576,136 (574,036–580,145) | 526,649 (525,614–529,690) | 2.23× | 2.04× |
| Tiny reply, 8 connections × 100 streams | 252,112 (251,726–252,651) | 161,039 (151,077–162,302) | 744,790 (738,316–747,879) | 520,205 (514,745–526,063) | 2.95× | 2.06× |
| 100 KB reply, 100 connections × 1 stream | 64,488 (64,351–64,555) | 46,889 (45,919–46,945) | 83,375 (79,526–84,966) | 75,734 (74,403–77,989) | 1.29× | 1.17× |
| 100 KB reply, 1 connection × 100 streams | 96,798 (96,117–97,219) | 78,198 (77,646–79,543) | 136,055 (135,792–136,257) | 113,530 (113,255–113,626) | 1.41× | 1.17× |

- *Stream API* is `server.on('stream', ...)`, Node's fastest; *compat API* is
  the `(req, res)` handler that Express-style code uses. The ratios use the
  faster of the two for each shape.
- Node runs on one thread. Facil with inline handlers uses the reactor
  thread; with task handlers it uses four Julia threads beside it.
- With one connection the load client is a single thread and close to its
  limit, so the 100-stream numbers are lower bounds for every server.
- Plain TCP over loopback on macOS only; nothing here was measured over TLS
  or on Linux.

99th percentile latency (ms) and how to rerun it are in
[`bench/http2/README.md`](https://github.com/aryan-juliahub/Facil.jl/blob/main/bench/http2/README.md).

## [One GC thread on Apple silicon](@id bench-gc1)

Julia 1.12 and 1.13 can crash in GC marking on Apple silicon when the collector
has more than one thread (JuliaLang/julia#65301; very rare), so the
[deployment guide](../guide/deployment.md) recommends `JULIA_NUM_GC_THREADS=1`
there. The scoreboard keeps four. The GC-sensitive rows with one GC thread [4],
both sides, against the four-thread numbers in the scoreboard above:

| Row | What | Facil, 4 GC threads | Facil, 1 GC thread | Node | Ratio, 4 → 1 |
|---|---|---|---|---|---|
| 19 | Build a 50 KB JSON response (rps ↑) | 15,423 | 15,210 | 12,246 | 1.29× → 1.24× |
| 19a | Build a 1 KB JSON response (rps ↑) | 173,265 | 176,927 | 129,723 | 1.35× → 1.36× |
| 21a-p99 | 100 KB garbage per request at 10k req/s: p99 (ms ↓) | 0.223 | 3.15 | 0.143 | 0.64× → 0.045× |
| 21a-p999 | Same: p99.9 (ms ↓) | 3.33 | 7.56 | 0.158 | 0.050× → 0.021× |
| 21b | 100 KB garbage per request, max rate (rps ↑) | 196,665 | 180,158 | 138,191 | 1.42× → 1.30× |
| 21b-p99 | Same: p99 (ms ↓) | 1.14 | 1.89 | 0.913 | 0.80× → 0.48× |
| 21c | 10 KB garbage per request at 10k req/s: p99.9 (ms ↓) | 0.288 | 0.268 | 0.155 | 0.55× → 0.58× |
| 22 | p99.9 at a light 10k req/s (ms ↓) | 0.194 | 0.709 | 0.158 | 0.80× → 0.22× |
| 25 | 1 MB upload streamed through a task (requests per CPU-second ↑) | 2,540 | 2,531 | 12,398 | 0.21× → 0.20× |
| 32 | Longest single pause at 10k req/s (ms ↓) | 5.36 | 9.68 | 0.514 | 0.11× → 0.053× |

The four-thread column is from [1] and [2], before the 100 KB rows ran with
`--heap-target-increment=64M`. Throughput barely changes (21b −8%); tails under allocation grow, most on row
21a (p99 0.22 → 3.15 ms), row 22 (p99.9 0.19 → 0.71 ms) and the longest pause
(5.4 → 9.7 ms). No verdict changes. The ratios in the last column use the Node
numbers of each run; the Node column is from run [4].

## Against HTTP.jl

HTTP.jl is not part of the scoreboard. The only measurement against it is from
the validation run, before the package was built, with a prototype Facil server
(1 thread, eager request objects) and `autocannon -c 100 -w 4`. The large-body
row used a copy path that the package no longer uses; compare row A4 above.

| Endpoint | Facil prototype | Node | HTTP.jl 2.16 | Facil / HTTP.jl |
|---|---|---|---|---|
| Empty reply | 236,422 | 163,904 | 52,540 | 4.50× |
| 150-byte JSON | 230,452 | 145,638 | 51,619 | 4.46× |
| JSON, 12 request headers | 190,426 | 123,424 | 46,884 | 4.06× |
| 100 KB response | 51,370 | 83,447 | 38,381 | 1.34× |

Requests per second, median of 3 runs [10].

## Reproducing

The scoreboard lives in `bench/scoreboard`. It needs Node.js, a C compiler and
the Facil build. Run it alone on a quiet machine; one full run takes a long time.

```sh
bench/scoreboard/build.sh                               # clients, pinned Node packages, payloads, certificates
bench/scoreboard/run.sh --list                          # the rows
bench/scoreboard/run.sh                                 # every row, both sides, 3 runs per cell
bench/scoreboard/run.sh --rows A1,A4 --runs 3 --side both
```

Results go to `bench/scoreboard/results/<timestamp>/table.md`, with every run in
`raw.jsonl` and server output in `logs/`. The driver uses ports 3510 (Node) and
3520 (Facil).

## Sources

Result directories are not kept in the repository. `bench/scoreboard/chart_data.csv`
holds every number above (`python3 bench/scoreboard/chart.py data` rebuilds it from
the result directories below), and `bench/scoreboard/RESULTS.md` holds runs [1] to [9], [11] and [13]
as printed by the driver and what changed since 26 November.

1. `bench/scoreboard/results/20261129-033504/table.md`: full run, all rows, at `d685ea7` (runs per cell: 3; sides: both; machine: 15 cores; node v22.23.2; facil env: `JULIA_NUM_GC_THREADS=4`)
2. `bench/scoreboard/results/20261129-054437/table.md`: rerun of A6, A10, A14, A17, A22, A28, 7-c1000, 11, 13-sysimg, 13-json, 15, 17a, 19, 21a-p999, 21c, 22, 23a, 26, 28b, 29, 30b, 31-p99, 32 (same settings)
3. `bench/scoreboard/results/20261129-062234/table.md`: third run of A10, A17, 11, A22 (same settings)
4. `bench/scoreboard/results/20261129-062749/table.md`: rows 19, 19a, 21a–22, 25, 32 with `JULIA_NUM_GC_THREADS=1`
5. `bench/scoreboard/results/20261129-090223/table.md`: A14, A26, A27, A28, A29, A30 after the A28 measurement change, the `Extensions` change and patch 28 (same settings)
6. `bench/scoreboard/results/20261129-090910/table.md`: 7-c10, 7-c100, 7-c1000, 7b-64, 7b-1k, 7b-16k, 8, 26 (same tree and settings as [5])
7. `bench/scoreboard/results/20261129-092147/table.md`: A16, A17, A18 (and 23a, 23b, superseded by [8]) (same tree and settings as [5])
8. `bench/scoreboard/results/20261129-093543/table.md`: 23a, 23b (same tree and settings as [5]), superseded by [11]
9. `bench/scoreboard/results/20261130-120101/table.md`: 21a-p99, 21a-p999, 21b, 21b-p99 with `--heap-target-increment=64M` for the Facil server (Facil at `e667e0a`, otherwise the same settings)
10. Validation run, not in the repository: `v3_speed/results/table.txt` in the planning session's scratch directory (rows `tiny`, `json`, `json12h`, `large`, client `c100w4`; Facil column `facil-c`).
11. `bench/scoreboard/results/20261130-125127/table.md`: 23a, 23b (and A14, A16, A17, A18, 8 as a check, not used) after facil.io patch 30 (same settings)
12. `bench/scoreboard/results/20261130-142021/table.md`: 25, 31-p99, 31-cpu after streamed bodies moved to the worker pool and to reads into the chunks (facil.io patch 32), same settings
13. `bench/scoreboard/results/20261130-171520/table.md`: 7-c10, 7-c100, 7-c1000, 7b-64, 7b-1k, 7b-16k, A26, A27, 26 with facil.io patch 29 (`55ccc5f` plus the patch), same settings

