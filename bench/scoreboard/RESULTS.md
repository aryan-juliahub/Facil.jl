# Scoreboard results

Result directories (`results/<timestamp>/`) are not kept in the repository. This file keeps the numbers the README
and the docs quote, the full run they come from, the reruns that checked them, and the one-GC-thread variant.
Verdicts are read against the approved exceptions in `rows.json` (EXCEPTION = under target on a row with an
approved exception).

**82 PASS, 2 FAIL, 16 EXCEPTION** (30 November 2026). Rows 7-c10, 7-c100, 7-c1000, 7b-64, 7b-1k, 7b-16k,
A26, A27 and 26 come from [13]: the three 256 KB echo rows pass (1.03×, 1.03×, 1.01×) since facil.io patch 29
unmasks on aligned addresses, see [Rows 7-c* and patch 29](#rows-7-c-and-patch-29-30-november). Rows 23a and 23b come from [10]: they pass (1.04× and
1.08×) since facil.io patch 30 sends a closing reply and its FIN in one segment, see
[Rows 23a and 23b and patch 30](#rows-23a-and-23b-and-patch-30-30-november). Rows 21a-p99, 21a-p999, 21b and 21b-p99 (100 KB of garbage
per request) come from [9], run with `--heap-target-increment=64M`; 21b-p99 passes (2.00×, and 1.47× against the
29 November Node number), see [GC tails, 30 November](#gc-tails-30-november). Rows 25, 31-p99 and 31-cpu come from [12]: row 25 is
0.98× (0.21× before), see [Rows 25 and 31, 30 November](#rows-25-and-31-30-november). Otherwise every row comes from the full run at `d685ea7` and its
reruns, except 19 rows rerun later the same day after the A28 measurement change and facil.io patch 28 ([5] to
[8], see [A28, A17 and patch 28](#a28-a17-and-patch-28-29-november)). A28 passes again (1.82×): its 1,653
bytes was uncollected garbage, not memory per connection. A17 passes (1.46×) but is still unstable: its Facil
runs ranged from 75,274 to 292,069 req/s, from macOS loopback stalls that a minimal C server shows too.
Row 26 is under Node again on its median (0.88×, EXCEPTION). The previous published numbers (26 November full run at `59c06d9`,
with rows remeasured piecemeal on later trees up to 29 November) were 79 PASS, 4 FAIL, 17 EXCEPTION. See
[What changed since 26 November](#what-changed-since-26-november).
On a Linux GitHub runner (indicative, [Linux (GitHub Actions)](#linux-github-actions-30-november)) A17,
23a and 23b pass clearly, 7-c* stay level (0.98× to 1.06×), and row 26 ties because both servers deliver
the whole offered load; at 200 Hz Facil delivers 1.48× uWebSockets.js.

Sources:

1. `20261129-033504`: full run, all rows, both sides, 3 runs per cell, `JULIA_NUM_GC_THREADS=4` (the default).
2. `20261129-054437`: rerun, both sides, 3 runs, of every row whose verdict in [1] differed from the published
   numbers (A6, A28, 7-c1000, 23a, 29) plus every row with a spread (max − min over the median) above 5% on
   either side (A10, A14, A17, A22, 11, 13-sysimg, 13-json, 15, 17a, 19, 21a-p999, 21c, 22, 26, 28b, 30b,
   31-p99, 32). Where a row is in both, [2] is used.
3. `20261129-062234`: A10, A17, 11 and A22, both sides, 3 runs, because [1] and [2] disagreed on them (A17 1.67×
   then 0.66×; A22 1.60× then 0.59×, after one Node run of 3.7 s and one Facil run of 28.5 ms in [2]). Where a
   row is in [3], [3] is used.
4. `20261129-062749`: the GC-sensitive rows with `JULIA_NUM_GC_THREADS=1`, both sides, 3 runs (not used in the
   totals).
5. `20261129-090223`: A14, A26, A27, A28, A29, A30, both sides, 3 runs, after the changes in
   [A28, A17 and patch 28](#a28-a17-and-patch-28-29-november).
6. `20261129-090910`: 7-c10, 7-c100, 7-c1000, 7b-64, 7b-1k, 7b-16k, 8, 26, same tree and settings.
7. `20261129-092147`: A16, A17, A18, 23a, 23b, same tree and settings.
8. `20261129-093543`: 23a and 23b again, because [7] had 23b level to 2 req/s (1.00× FAIL) and 23a at 1.02×.
   Where a row is in [7] and [8], [8] is used.
9. `20261130-120101`: 21a-p99, 21a-p999, 21b and 21b-p99, both sides, 3 runs, with the Facil server started with
   `--heap-target-increment=64M` (the rows' `julia_args` in `rows.json`); Facil at `e667e0a` (no Facil code
   changed since). A first run the same day (`20261130-115243`) gave 0.194 / 0.684 / 205,060 / 0.698 for
   Facil and 0.146 / 0.237 / 124,441 / 1.49 for Node. Node was noisier in both than on 29 November.
10. `20261130-125127`: 23a and 23b after facil.io patch 30 (`7c2ca27` plus the patch), with A14, A16, A17, A18
    and 8 as a check, same settings. Only 23a and 23b are taken from it.
11. `20261130-130215`: the same rows again, same tree and settings (a second session; not used in the totals).
12. `20261130-142021`: 25, 31-p99 and 31-cpu, both sides, 3 runs, after the streamed-body changes in
   [Rows 25 and 31, 30 November](#rows-25-and-31-30-november); `main` at `d7dd1ae` in the same session, Facil
   side: 2,246 / 0.202 ms / 0.181 cores (`20261130-142320`).
13. `20261130-171520`: 7-c10, 7-c100, 7-c1000, 7b-64, 7b-1k, 7b-16k, A26, A27 and 26, both sides, 3 runs, on
   `55ccc5f` plus facil.io patch 29, same settings. An earlier run of the same rows on `e667e0a` plus the patch
   (`20261130-162336`) gave 1.04×, 1.04×, 1.01×, 1.11×, 1.07×, 1.06×, 1.14×, 1.14× and 1.13×.

Machine: Apple M5 Pro, 15 cores, macOS, on AC power, nothing else heavy running (machine lock held for all four
runs, idle checked before each run). Julia 1.13.0, Node v22.23.2. The Facil sysimage for the `*-sysimg` rows was
rebuilt on this tree. No Facil server crashed in any run (no signal 11), no run returned an error, and the
driver's per-row watchdog never fired.

## Published numbers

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
| 23a | New connection per request, 100 clients | rps (↑) | 36,743 (36,205–37,542) | 35,425 (33,907–38,129) | node:http | 1.04× | PASS | facil:errors | [10] |
| 23b | New connection per request, 10 clients | rps (↑) | 38,697 (37,981–39,089) | 35,884 (35,489–36,814) | node:http | 1.08× | PASS |  | [10] |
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

## Linux (GitHub Actions), 30 November

The `Scoreboard (Linux)` workflow ran the rows suspected of being macOS kernel artefacts, and three baseline
rows, on `ubuntu-latest` (4 vCPU x86_64, kernel 7.0 azure, Node v22.23.5, Julia 1.13), 3 runs per cell, at
`7a78fd4` and `7c2ca27` (Facil code identical to the macOS numbers above). Two runs landed on different runner hardware, so
compare ratios, not rates. A shared runner is noisy and has 4 cores: rows 1 (8 workers) and 23a/23b (client at
90-99% of its cores) are oversubscribed there. Indicative only; the verdicts above stay the macOS ones.

| Row | macOS ratio (above) | Linux run 1 (46399272299) | Linux run 2 (46413422317) |
|---|---|---|---|
| A17 Keep-alive, 10,000 connections | 1.46× (Facil runs 75k–292k) | 1.79× (59,094 / 33,028; spreads under 2%) | 1.51× (65,038 / 42,980) |
| 1 CPU-bound handler, 8 cores | 1.03× | 1.41× | 1.24× |
| 2 Tiny reply (JSON), 4 cores | 1.04× | 1.60× | 1.27× |
| 7-c10 WebSocket echo 256 KB, 10 conns | 1.03× (0.984× before patch 29) | 1.06× | 0.988× |
| 7-c100, 100 conns | 1.03× (0.978× before patch 29) | 1.03× | 1.02× |
| 7-c1000, 1000 conns | 1.01× (0.969× before patch 29) | 1.00× | 0.984× |
| 23a New connection per request, 100 clients | 1.04× (0.996× before patch 30) | 1.32× (client-bound) | 1.14× (client-bound) |
| 23b, 10 clients | 1.08× (0.983× before patch 30) | 1.26× (client-bound) | 1.09× (client-bound) |
| 26 WebSocket broadcast, 10,000 x 100 Hz | 0.881× (runs 0.70×–1.46× across runs) | 0.999× | 0.998× |

- **A17** is stable on Linux (Facil spread under 2% in both runs); its macOS swings are the loopback stalls.
- **7-c\*** stay level with uWebSockets.js on Linux too (0.98× to 1.06×): these rows are not only a macOS effect.
- **26** on Linux: both servers deliver the whole offered load (1,000,000 deliveries/s) in about 10.15 s with no
  errors, so deliveries/s ties by construction and the ratio is decided by the last delivery's lag (0.2%).
  Latency favours Facil in run 2 (p50 104 ms vs 135 ms). Raising the rate finds each server's ceiling:
  at 200 Hz (run 46401646431, a slower runner) Facil delivered 1,934,577/s in 10.3 s (p50 250 ms) and
  uWebSockets.js 1,307,501/s in 15.3 s (p50 3 s), **1.48×**; at 300 Hz (46401641044, a faster runner) both
  kept up (2,967,880 vs 2,968,199/s, 1.00×).

### Row 26 on macOS: what limits it

Neither the client nor either server is CPU-bound on macOS. Over the 40-55 s a run takes instead of 10 s, each
`wsbench` process uses about 1 CPU-second (1-2% of its threads) and each server 6-7.5 CPU-seconds. Sampled
every 2 s, `netstat -m` shows the kernel's 2 KB mbuf clusters reaching their cap (about 172,000 of 172,032)
within 6 s of the broadcast starting, on both sides, and "requests for memory denied" rising by 1 to 10 million
per run. The machine then sits idle while TCP retransmits drain it, which is where the 10 s becomes 50 s and
the ratio swings between runs (macOS, 3 runs each side on this tree: Facil 209,951, uWebSockets.js 192,284,
1.09×, per-run 0.94× to 1.09×). A `sample` of both servers puts almost all reactor time in the send
syscall (Facil `writev`, uWebSockets.js `sendto`); Facil's own fan-out (gathering frames, the publish task,
allocation) is under 15% of the reactor thread, and nothing on the Julia side shows. A per-subscriber
`SO_SNDBUF` of 16 KiB cut the denials from 2.3 million to 70,000 and the server-side closes to none, with a
median of 248,785 deliveries/s over 3 runs (218,034 to 339,179), but the clusters still reached the cap, so
it is not carried: the gain is within this row's run-to-run spread and a small send buffer would likely cost the
large-message rows. The `exception` field is unchanged.

## What changed since 26 November

Every row whose verdict changed or whose ratio moved more than 5%, previously published numbers (from the
26 November full run or the piecemeal reruns of 27 to 29 November) against the new ones (Facil / Node = ratio).

| Row | Published | 29 Nov | What moved | Commit | Read |
|---|---|---|---|---|---|
| A28 | 303 / 634 = 2.09× PASS | 351 / 639 = 1.82× PASS [5] (1,653 / 634 = 0.38× FAIL in [2]) | Measurement | `02f0366` (garbage per upgrade), then the row's method | Not memory per connection. The row divides resident-memory growth over 10,000 connections by 10,000; Facil's growth was mostly the garbage of the 10,000 upgrades (about 1.7 KB each, never collected in the window), landing in fresh pages or in freed ones depending on the heap's state at the baseline. Retained per connection: about 380 B of C memory and 124 B of Julia objects. Both servers now run a full collection before each sample ([A28, A17 and patch 28](#a28-a17-and-patch-28-29-november)) |
| A17 | 170,352 / 115,816 = 1.47× PASS | 173,886 / 118,918 = 1.46× PASS [7] | none | none | Unstable, outside Facil: 1.67× [1], 0.66× [2], 0.94× [3], 1.46× [7] (Facil 75,274–292,069 in [7]). The errors are responses stuck for seconds, not resets; a 60-line C kqueue server shows the same stalls on this machine and Node does not, because it is slower than the loopback path ([A28, A17 and patch 28](#a28-a17-and-patch-28-29-november)). A10 and 11 share its runs in [1] to [3] |
| 7-c1000 | 19,222 / 19,161 = 1.00× PASS | 20,263 / 20,033 = 1.01× PASS [13] | Facil +5% | facil.io patch 29 | Before the patch level with Node and flipping on noise: 0.983× [1], 0.995× [2], 0.969× [6]. 7-c10 (0.984× EXCEPTION [6]) and 7-c100 (0.978× FAIL [6]) now pass at 1.03× [13]; see [Rows 7-c* and patch 29](#rows-7-c-and-patch-29-30-november) |
| 23a | 35,717 / 35,309 = 1.01× PASS | 36,743 / 35,425 = 1.04× PASS [10] | Facil +3% | facil.io patch 30 | Level with Node before patch 30: 0.986× [1], 0.94× [2], 1.02× [7], 0.996× [8]; 1.01× and 0.97× before. 1.04× in [10] and [11]. The Node.js client is the limit; errors on both sides |
| 26 | 192,679 / 228,400 = 0.84× EXCEPTION | 201,868 / 229,232 = 0.88× EXCEPTION [13] | none | none | Noise. Passed on the median of [2] only (1.05×: per-run 0.87×, 0.72×, 1.46×), 0.70× in [1], 0.82× in [6], 1.13× in `20261130-162336`, 0.88× in [13]. The exception stays |
| 23b | 35,629 / 35,403 = 1.01× PASS [1] | 38,697 / 35,884 = 1.08× PASS [10] | Facil +9% | facil.io patch 30 | 1.08× in [10], 1.06× in [11]. Before patch 30, level with Node: 1.00× (2 req/s apart) in [7], 0.983× in [8]. Facil read 35,629 [1], 35,572 [7] and 35,639 [8]; an interleaved run against `05ace0c` is in [A28, A17 and patch 28](#a28-a17-and-patch-28-29-november) |
| A14 | 1.30× | 1.68× | Node −23% | none | Facil at the 1M deliveries/s ceiling; uWebSockets.js ranged 257k–656k |
| A10 | 1.61× | 1.45× | Facil +11% CPU per request | not known | Same runs as A17 |
| A12b | 1.45× | 1.54× | Facil +11% | not known | Better |
| 4 | 1.42× | 1.34× | Facil −4% | not known | Still well ahead |
| 17b | 1.32× | 1.21× | Node +7% | none | |
| 27 | 1.77× | 1.60× | Node +9% | none | |
| 22 | 0.93× FAIL | 0.80× FAIL | Facil +11% | not known | 0.954× in [1], 0.80× in [2]; Node's p99.9 moved 0.151–0.183 ms |
| 21b-p99 | 0.85× FAIL | 0.80× FAIL | Node −8% | none | |
| 32 | 2.61 / 0.419 = 0.16× | 5.36 / 0.567 = 0.11× | Facil +105% | not known | Longest GC pause; 3.62 ms on the 26 November full run, so between 2.6 and 5.6 ms from run to run |
| 21a-p999 | 0.055× | 0.050× | Facil +13% | not known | |
| 12, 12-json | 701, 427 ms | 705, 435 ms | Node +8% | none | Facil unchanged; Node 26.9 → 29.1 ms |
| 13 | 310 ms | 274 ms | Facil −12% | not known | First request on the full server faster |
| 13-sysimg, 13-json | 5.20, 5.11 ms | 6.49, 6.18 ms | Facil +21–25% | not known | First request with the sysimage or the `/json`-only server slower; not bisected |
| 15 | 4.16× | 4.81× | Facil −16% RSS growth | none | |

Rows that are level with Node and passed in the published table and here, but flipped in one of the two runs:
A6 (0.976× [1], 1.00× [2]), 29 (0.951× [1], 1.01× [2]), A7 (1.02×; per-run 0.998×, 1.02×, 1.03×) and A15c
(1.01×; per-run 0.994×, 1.01×, 0.993×). Their verdicts are noise around 1.0, not a measured gap.

Throughput on the simplest rows was about 8% lower on both sides than on 26 November (A1: Facil 227,856 against
248,626, Node 164,839 against 179,610); the ratios are unchanged.

Before patch 29 no exception row passed in all 3 of its runs; 7-c10 now passes in all 3 of [13] (its `exception`
field is unchanged), and row 26 is the only other one whose median passed once.

## Rows 7-c* and patch 29, 30 November

Rows 7-c10, 7-c100 and 7-c1000 echo 256 KB binary messages over 10, 100 and 1,000 WebSockets against
uWebSockets.js. Both servers keep one core busy (process CPU time equals wall time during a run), so the row
measures the cost of one echo on the reactor thread.

What one echo costs, measured with counters in facil.io's read and write paths (one run each, 1 to 4 s):

| Connections | Reads per message | `writev` per message | Partial or refused writes | Bytes copied into the queue |
|---|---|---|---|---|
| 10 | 1.00 | 1.00 | 0 | 0 |
| 100 | 1.00 | 1.00 | 0 | 0 |
| 1,000 | 1.13 (frames split across reads) | 1.00 | 1.7% of writes | 397 MB of 30.7 GB |

That is one `read` and one two-part `writev` per message, the same as uWebSockets.js (one `recv`, one write of
head and payload). A `sample` of the reactor at 100 connections: Facil 89% in `read` and `writev`, 10% in
`websocket_consume` (unmasking), under 1% in Julia; uWebSockets.js 90% in `recvfrom` and `writev`, 6.6% in its
message handler (unmasking). The difference was the unmasking. A client frame over 64 KiB has a 14-byte head,
so its payload starts 14 bytes into the read buffer and the 16-byte vector loop in `websocket_xmask` ran on
misaligned loads and stores. On this machine, 256 KiB in cache: 4.4 to 6.2 µs at offset 14 against 3.4 µs
aligned (`memcpy` does not care: 2.8 µs either way).

facil.io patch 29 unmasks the bytes before the first 16-byte boundary one at a time, rotates the mask, and
runs the vector loop aligned: 3.3 µs at any offset. Interleaved, outside the scoreboard (same client, 3 rounds,
`main` at `55ccc5f` against `main` plus the patch against uWebSockets.js, msgs/s):

| Connections | `main` | `main` + patch 29 | uWebSockets.js |
|---|---|---|---|
| 10 | 36,573 / 36,672 / 36,740 | 38,098 / 38,305 / 38,423 | 37,468 / 37,588 / 37,691 |
| 100 | 31,332 / 31,421 / 31,320 | 32,461 / 32,280 / 32,168 | 31,911 / 31,734 / 31,710 |
| 1,000 | 20,224 / 19,895 / 19,796 | 20,785 / 20,084 / 20,119 | 20,099 / 20,152 / 20,051 |

The patch is ahead of `main` in all nine pairs (+4.2% to +4.6%, +2.7% to +3.6%, +1.0% to +2.8%). In the
scoreboard [13]: 1.03×, 1.03× and 1.01× (7-c1000: Facil ahead in 2 of 3 runs, one Facil run at 17,701). The
gain shrinks with connections because at 1,000 the server also reads split frames and queues 1.7% of its
writes behind full sockets, which both servers pay. Tried and not kept: no `SO_SNDBUF`/`SO_RCVBUF` at accept
(kernel autotuning; no gain), a `USER_INTERACTIVE` or `USER_INITIATED` QoS class for the reactor thread (about
1%, within the order effect of the runs).

## Rows 23a and 23b and patch 30, 30 November

23a and 23b open a new connection for every request (`Connection: close`, the Node.js `conn_client` with two
worker threads, 100 and 10 connections in flight). Both servers were level there for five sessions, and the
row flipped on noise. The question was whether Facil's accept, attach, close or per-connection work cost
anything. Measured on this machine, with the same client, outside the scoreboard (3 to 5 rounds, interleaved,
idle at 97–98%; medians for 10 / 100 connections):

| Server | c10 | c100 |
|---|---|---|
| node:http | 34,896 | 35,540 |
| Facil, `7a78fd4` | 35,504 | 34,603 |
| 60-line C kqueue server: accept, read, write the same reply, close | 35,265 | 34,963 |
| The same C server, polling without ever sleeping | 36,271 | 33,434 |

A server that does nothing but accept, read, write and close, and never sleeps, reads the same as Node and
Facil. The server's work per connection is not what limits these rows; the client's work per connection and
the loopback connection set-up are. The client workers are about 65% busy and wait for the rest. Patches 25 and
28 do not show either: patch 28 acts only on a failed write, patch 25 on a peer's end of stream, and in these
rows the server closes first.

What the server does decide is how many segments the client has to take in. Facil wrote the reply, then
closed, so the reply and the FIN left as two segments. Facil.io patch 30 corks the socket (`TCP_NOPUSH`,
`TCP_CORK` on Linux) before a reply that ends the connection, so the close sends the reply and the FIN together.
Interleaved Facil-only rounds, `7a78fd4` against the patch, 5 rounds: c10 35,240 (35,037–36,811) against
37,649 (36,949–38,151), c100 34,957 (34,425–35,834) against 37,532 (35,644–38,864); p50 0.25 to 0.23 ms. A
corked connection that still has unread input when it closes (a request answered before its body arrived)
is shut down for writing first, since closing it may reset the connection and drop the held-back reply.

| Row | Facil | Node | Ratio | Verdict | Run |
|---|---|---|---|---|---|
| 23a New connection per request, 100 clients | 36,743 (36,205–37,542) | 35,425 (33,907–38,129) | 1.04× | PASS | [10] |
| 23b New connection per request, 10 clients | 38,697 (37,981–39,089) | 35,884 (35,489–36,814) | 1.08× | PASS | [10] |
| 23a | 38,107 (34,834–39,750) | 36,514 (35,381–38,150) | 1.04× | PASS | [11] |
| 23b | 38,640 (38,490–39,183) | 36,298 (36,079–36,634) | 1.06× | PASS | [11] |

The neighbouring rows, checked in the same runs (not used in the totals): A14 1.91× and 1.83×, A16 1.62× and
1.55×, A18 2.15× and 2.12×, 8 1.08× twice. A17 read 1.77× in [10] and 0.79× in [11] (Facil 95,682,
95,530–115,476): the instability described under [A17](#a17-stalls-on-macos-loopback). Keep-alive replies are
never corked, so patch 30 is not on A17's path.

## A28, A17 and patch 28, 29 November

### A28: what the 1,653 bytes was

The row opens 10,000 idle WebSockets and divides the server's resident-memory growth by 10,000. On `05ace0c`
with the old method it read 1,255 (1,212–1,270) against Node's 631 (629–632), 0.50×, 3 runs a side. Measured
inside the Facil server at 10,000 connections:

| Part | Bytes per connection | Kind |
|---|---|---|
| Julia allocations during the upgrades | 1,668 | garbage: no collection ran in the window |
| Julia objects still live after a full collection | 124 | the `WebSocket` and its `LIVE_WS` entry |
| C heap (`malloc`) still in use after a full collection | 380 | facil.io's WebSocket and connection state |

The garbage is collected at the next GC and does not grow with the number of connections once one runs, so it
is not memory per connection. Whether it shows in resident memory depends on the heap at the baseline: with
freed pages to reuse the row read 303, without them up to about 1,700. `JULIA_NUM_GC_THREADS=4` (the
scoreboard default) leaves fewer freed pages resident, which is why the row read 1,200–1,700 under the driver
and 680–720 started by hand. The steps in the bisect (`02f0366`, `efce23c`) were more garbage per upgrade and a
different heap at start, not more memory per connection.

Changes:

- Method (both sides): the Facil server and `uws_server.js` answer `GET /collect` with a full collection
  (`GC.gc(true)`; V8's `gc()`), and the driver calls it before the baseline and before the final sample. Same
  method on both sides; a collection after the connections does not lower either side's resident memory, so
  the second call changes nothing measurable. A warm-up of 10,000 connections before the baseline was tried and
  rejected: in a trial it made Node read 0 (its allocator reuses the freed connections), which measures nothing.
- Facil: HttpTypes `Extensions` keeps its values in one small vector instead of an `IdDict`, whose 32-slot
  table was 300 bytes of every request that stores its connection (every task-handler request and every
  upgrade). Profiled garbage per upgrade: 1,948 to 1,708 bytes. It does not change A28 (garbage is no longer
  counted), only what each such request allocates.

Facil side, 3 runs: new method on the old library 323 (305–329); new method with the `Extensions` change 328
(298–352) in the same session, 351 (310–360) in [5]. Node 636–639.

### A17: stalls on macOS loopback

Facil's errors on A17 are responses still in flight after 2 s at the end of a run (40–80 a run), not resets or
refused connections. Latency is split: median 37 ms, p99 about 760 ms, longest 4–10 s, while Node's p99 is
123 ms and its longest 127 ms. Throughput then depends on how many connections are stalled, which is why
Facil's runs range from 64k to 349k. Measured with the row's client (4 × 2,500 connections, 10 s):

| Server | req/s | Stuck | p99 | Longest |
|---|---|---|---|---|
| Facil (scoreboard server) | 96,062–105,009 | 41–78 | 719–796 ms | 3.4–9.8 s |
| facil.io alone (the `write` suite's server, no Facil.jl) | 96,432 | 41 | 743–768 ms | 4.7–6.7 s |
| 60-line C kqueue server, level-triggered, 64 events per wait | 102,143–112,284 | 23–32 | 672–739 ms | 3.5–7.5 s |
| same, `EV_CLEAR \| EV_DISPATCH` like facil.io, 64 or 1,024 events | 86,653–87,926 | 27–129 | 802–852 ms | 4.6–5.8 s |
| same C server spinning 3 µs per response | 145,826 | 0 | 223–232 ms | 1.5–2.2 s |
| same C server spinning 6 µs per response | 108,908 | 0 | 131–132 ms | 137 ms |
| Node `http_server.js` | 117,145–124,958 | 0 | 92–142 ms | 96–152 ms |

The GC is not involved (82 collections in a run, 44 ms in total, longest pause 3.4 ms), the client's shape is
not (1 × 10,000 and 8 × 1,250 connections behave the same), and neither is facil.io: a minimal C server has
the same stalls, and making it slower per response removes them. A server faster than the kernel's loopback
path gets connections stalled for seconds, in steps that look like retransmission backoff; a server slower
than it (Node, or the C server at 6 µs) never does. TCP retransmit and drop counters cannot be read without
root on this machine (`netstat -s -p tcp` shows zeros), so the drops are inferred, not counted. No client
setting was found that avoids the stalls on both sides without changing what the row measures, so the row is
unchanged; it needs a Linux run. In [7] it passed on its median (173,886 vs 118,918, 1.46×), but one of the
three Facil runs was 75,274 req/s, under Node, and every Facil run had stuck responses.

### Patch 28: a client that closes during a held-back stream

The `write` patch suite failed 4 of 71 checks on `05ace0c` ("buffer table empty after disconnects", streams
written from a task, at 1 and 4 reactor threads): after 1,000 clients dropped a stream mid-way, about 25 stayed
open, with their queued buffers, until the 40 s idle timeout. It is a real hold, bounded by `timeout`. A trace
of the stuck connections showed the cause: a write to the socket failed with `ECONNRESET`, and `fio_flush`
treated that error as "try later" (it closed only on `EPIPE`, `EIO`, `EINVAL` and `EBADF`), leaving the
reset to the read side; HTTP/1.1 does not read while a response is running, so nothing closed the connection
and the producer stayed blocked on back-pressure. It shows since patch 25 (`f6bb2bf`; the commits before it
pass), which sends a clean end of stream to the protocol instead of closing in the poll loop. Patch 28 closes
the connection on `ECONNRESET`, `ECONNABORTED` and `ETIMEDOUT` too. In Facil, 20 clients each closing a
stream held back by `high_water`: the producers saw the close after 41.6 s before and 0.07 s after;
`test/streaming.jl` now checks it. The `write` suite passes and now runs in CI.

### The reruns

Rows rerun on the tree with these changes, both sides, 3 runs; [5] to [8] above. A first set of reruns made
with an earlier version of patch 28 was discarded. Interleaved Facil-only runs against `05ace0c` (the tree
before these changes), 3 runs each, two rounds: A26 200,206 and 200,854 (`05ace0c`) against 201,222 and
202,737; A27 154,536 and 155,209 against 154,369 and 155,539. The lower Facil numbers of A26 and A27 in [5]
are the session, not the change (Node was lower there too). The same for 23a and 23b: 23a 35,579 and 34,808 (`05ace0c`)
against 36,799 and 37,011; 23b 36,691 and 36,534 against 36,126 and 37,111. Patch 28 does not slow the
close path; the two 23 rows are level with Node and move with it.

| Row | Facil | Node | Ratio | Verdict | Run |
|---|---|---|---|---|---|
| A14 WebSocket broadcast, 1,000 subscribers x 1,000 Hz | 999,948 (839,124–999,951) | 654,232 (451,196–879,396) | 1.53× | PASS | [5] |
| A26 Task-based tiny handler, 4 Julia threads | 191,106 (191,076–193,309) | 167,171 (165,264–167,175) | 1.14× | PASS | [5] |
| A27 HTTPS JSON, keep-alive | 139,099 (138,507–139,552) | 123,682 (123,087–124,291) | 1.12× | PASS | [5] |
| A28 Memory per idle WebSocket (10,000 open) | 351 (310–360) | 639 (632–644) | 1.82× | PASS | [5] |
| A29 WebSocket echo 64 B, 100 connections | 270,300 (268,102–275,038) | 264,963 (261,535–270,780) | 1.02× | PASS | [5] |
| A30 WebSocket echo 64 B, 100 connections, vs ws | 270,300 (268,102–275,038) | 210,840 (209,472–212,777) | 1.28× | PASS | [5] |
| 7-c10 WebSocket echo 256 KB, 10 connections | 36,143 (35,671–36,280) | 36,719 (36,515–36,937) | 0.984× | EXCEPTION | [6] |
| 7-c100 WebSocket echo 256 KB, 100 connections | 28,656 (28,650–28,775) | 29,296 (29,270–29,337) | 0.978× | FAIL | [6] |
| 7-c1000 WebSocket echo 256 KB, 1000 connections | 19,282 (19,246–19,352) | 19,909 (19,324–19,941) | 0.969× | FAIL | [6] |
| 7b-64 WebSocket echo 64 B, 10 connections | 247,750 (247,548–248,151) | 242,809 (241,761–242,986) | 1.02× | PASS | [6] |
| 7b-1k WebSocket echo 1 KB, 10 connections | 245,573 (244,844–246,872) | 239,543 (239,041–240,043) | 1.03× | PASS | [6] |
| 7b-16k WebSocket echo 16 KB, 10 connections | 188,226 (187,751–189,565) | 184,649 (183,657–185,185) | 1.02× | PASS | [6] |
| 8 WebSocket permessage-deflate, 4 KB JSON echo, 100 connections | 58,944 (58,770–59,292) | 54,721 (54,619–54,814) | 1.08× | PASS | [6] |
| 26 WebSocket broadcast, 10,000 subscribers x 100 Hz | 207,619 (117,388–210,447) | 254,589 (155,343–269,491) | 0.816× | EXCEPTION | [6] |
| A16 Keep-alive, 1,000 connections | 209,003 (206,619–210,393) | 132,794 (122,326–135,431) | 1.57× | PASS | [7] |
| A17 Keep-alive, 10,000 connections | 173,886 (75,274–292,069) | 118,918 (116,922–122,429) | 1.46× | PASS | [7] |
| A18 Keep-alive, 5,000 connections: p99 | 28.4 (28.3–28.8) | 61.3 (60.0–61.8) | 2.16× | PASS | [7] |
| 23a New connection per request, 100 clients | 35,747 (34,682–36,684) | 35,216 (34,567–37,301) | 1.02× | PASS | [7] |
| 23b New connection per request, 10 clients | 35,572 (35,238–36,270) | 35,574 (35,130–36,367) | 1× | FAIL | [7] |
| 23a New connection per request, 100 clients | 35,971 (35,317–36,443) | 36,109 (33,807–37,675) | 0.996× | FAIL | [8] |
| 23b New connection per request, 10 clients | 35,639 (35,389–35,825) | 36,257 (35,260–36,660) | 0.983× | FAIL | [8] |

## Rows 25 and 31, 30 November

**Row 25 (1 MB upload streamed through a task): 0.21× to 0.98×.** Both sides in one session
(`20261130-142021`): Facil 10,345 (10,258–10,695) requests per CPU-second, Node 10,570 (9,945–10,646). The
previous `main` (`d7dd1ae`) in the same session, Facil side: 2,246 (2,181–2,250). Three changes:

- The handler task of a streamed body, and its reader each time a chunk arrives, are jobs for Facil's worker
  pool: one waiting worker is woken in C and runs the task on its thread. Before, each chunk woke the reader
  through Julia's scheduler, which woke idle Julia threads that then spun for 100 µs.
- facil.io patch 32: a body with a `content-length` is read straight into a pooled block Julia lends for each
  read, which becomes the chunk; no copy out of a read buffer, and no 256 KiB read buffer per body. Reads ask
  for up to 512 KiB. In one session (Facil side, 2 runs each) 256 KiB reads gave 8,817 and 9,633, 512 KiB
  9,943 and 10,246, 1 MiB 9,549 and 9,801 (the 64 MiB pool holds only 64 blocks of 1 MiB, so it ran dry and the
  collector ran four times as long). 64 KiB reads with the copy: 4,770.
- While more than three quarters of the chunk pool is out, it asks for a young collection after every 8 MiB
  handed out (below).

The published cells are from that session. The landed code differs only in when the chunk pool asks for a
collection (below); rerun with it (`20261130-153201`, both sides, 3 runs, a noisier session with 92–96%
idle before runs): Facil 9,965 (8,945–10,774), Node 9,043 (8,894–9,233), 1.10×; 31-p99 0.177 against
0.226 (Node 0.144–0.254) and 31-cpu 0.192 against 0.164. Not used for the verdicts.

Other task-handler and upload rows, both sides, 3 runs, on the same code (`20261130-150534`,
`20261130-151449`): A26 1.13×, 4 1.38×, 6a 1.93×, 17a 1.41×, 18a 1.28×, 20 1.39×, A11 1.58×, A12c 1.53×,
24a 1.45×, 27 1.67×, all PASS with the Facil side at its published level; 32 0.79× and 21a-p99 0.57× (the
latter without `--heap-target-increment`; both inline rows that these changes do not touch).

What is left: per-thread CPU (`ps -M`) of the Facil server under the row's load is two thirds the reactor
thread, almost all of it kernel time in `read` and `kevent`, and the rest the four Julia threads (each chunk
is still one wake-up of a worker) and the three GC threads. The reactor alone uses about as much CPU per
request as the whole Node process; in a profile of Node under the same load `read` is about 31 µs per
request and Facil's about 37 µs.

Tried and not kept (Facil side, A/B in one session, within the noise or worse): resuming a finished request
on the worker's thread instead of the reactor (only 14 of 2,000 requests at 1,000 req/s went through the
resume queue at all: the handler finishes before the reactor's pause task, which then answers on the
reactor); waking the reactor through a kqueue `EVFILT_USER` event instead of the pipe; `__ulock` instead of a
condition variable for idle workers; the `USER_INTERACTIVE` QoS class for the reactor and the workers (row 31
p99 up to 0.264 ms).

**Rows 31-p99 and 31-cpu (task handler at 10,000 req/s): unchanged**, 0.17 ms and 0.18 cores against Node's
0.142 ms and 0.148 (0.83×, 0.82×); the previous `main` in the same session 0.202 ms and 0.181 cores. Per-thread
CPU: the reactor uses 14.5 µs per request with task handlers and 8.4 µs inline, the extra mostly kernel time
of handing the request to a sleeping worker (a condition-variable signal) and of the pause and resume tasks;
the workers add about 3 µs. At 10,000 req/s the workers sleep between requests, so every request pays a
wake-up; workers that spin instead would cost more CPU than the wake-up.

**Julia 1.10 memory (`test/body.jl`, a 200 MB upload read slowly, resident growth must stay under 150 MB).**
Pooled chunk blocks are `malloc`ed and invisible to the collector. During the upload only one collection ran:
the 64 MiB pool was out within the first quarter and the rest of the chunks were plain 256 KiB arrays, all
garbage, until 1.10's collection interval came: 129 to 141 MB of growth on `main` (6 runs of a diagnostic
copy of the test), and with the pool hand-off alone 136 to 158 MB (PF1), over the limit in 3 of 8 runs. The
pool now asks for a young collection before it runs dry (see above): 118, 118, 119, 120, 122, 123, 128 and
135 MB in 8 runs of `test/body.jl` on Julia 1.10, with all of its tests passing.

## GC tails, 30 November

Rows 21b-p99, 21c and 22 were measured with Julia's collector counters (`Base.gc_num()` before and after the
measured window, same server, endpoints and client settings, 1 Julia thread, `JULIA_NUM_GC_THREADS=4`). Per row:

| Row | Collections in the window | Mean pause | Where a pause goes | Fixable in Facil? |
|---|---|---|---|---|
| 21b (`/gc`, max rate) | 12,800 in 11 s (1,150 a second) | 0.11 ms | Julia's heap target stays small for 100 KB arrays, so it collects every 19 MB | yes: `--heap-target-increment=64M` |
| 21c (`/gc10`, 10k req/s) | 375 in 21 s | 0.19 ms | waiting for the event-loop thread 51 µs, marking 38 µs, walking pool pages 85 µs, freeing the 10 KB arrays 42 µs | no |
| 22 (`/json`, 10k req/s) | 9: 7 young of 0.3–0.6 ms, 1 young of 5 ms, 1 full of 3.7 ms | 1.2 ms | the full one and the 5 ms one collect start-up garbage; the rest sweep 14.7 MB each | no |

**21b and 21a.** With `--heap-target-increment=64M` (Julia 1.13) the server collects every 64 MB instead:
about 360 collections a second at 0.15 ms. In [9] 21b-p99 goes from 1.14 ms to 0.622 ms (Node 1.24 in the
same run, 0.913 on 29 November), 21b from 196,665 to 203,408 req/s, 21a-p99 from 0.223 to 0.157 ms (Node
0.154) and 21a-p999 from 3.33 to 0.561 ms. 128M gave the same 21b-p99 (0.61–0.68 ms) and a worse 21a; 256M
and 512M were worse on both. Measured with the setting on every row (Facil side, 3 runs): 21c 0.314 → 0.631 ms,
32 4.18 → 5.91 ms, 22 unchanged (0.225 → 0.231), so only the four 100 KB rows use it.

**21c** cannot reach Node by tuning the collector. At 10,000 req/s every collection delays at least the
request it interrupts and the ones that arrive during it, so 375 pauses of 0.19 ms put more than the 210
requests of the p99.9 behind Node's 0.16 ms. Fewer, larger collections do the same freeing and page walking
in longer pauses: increments of 32M, 128M and 512M gave p99.9 of 3.4, 1.8 and 11 ms; 100 MB of
`gc_headroom` 0.89 ms (257 collections). Both remaining costs are inside Julia's stop-the-world sweep: it
frees each 10 KB array with `free` (65–130 ns each) and visits every pool page of the 45 MB heap. The 51 µs
per collection is the wait for thread 1, which sleeps in libuv's `kevent` without being GC-safe and must be
woken (`jl_wake_libuv`); a collection started on thread 1 itself waits 2–4 µs. A concurrent sweep thread
(`JULIA_NUM_GC_THREADS=4,1`) did not help (0.368 ms).

**22.** Facil allocates 490 bytes in 9 objects per inline request (the `Request`, its header map with two
vectors, the path and one string per header value) and the handler's `Response` another 400 bytes in 9;
that is 185 MB in the 21 s window and 7 young collections of 0.3 to 0.6 ms, too few to set the p99.9 by
themselves. The window also catches start-up garbage: one full collection (3.7 ms) and one young one of
5 ms. A full collection just before the window (a test, not a setting) took the pause total from 11 to 4–6 ms
and the p99.9 from 0.262 to 0.202 ms in one run, still over Node's 0.155–0.165 ms; what makes up the rest of
the gap was not found. `--heap-target-increment` (32M to 512M) did not help: with 512M there was no collection
in the window and the p99.9 was 0.498 ms.

## Apple silicon: one GC thread

Julia 1.12 and 1.13 can crash in GC marking on Apple silicon with more than one GC thread
(JuliaLang/julia#65301), so the deployment guide recommends `JULIA_NUM_GC_THREADS=1` there. The scoreboard keeps
4 as its default. The GC-sensitive rows with one GC thread [4], against the published numbers with four:

| Row | Name | Metric | Facil, 4 GC threads | Ratio, 4 | Facil, 1 GC thread | Ratio, 1 | Node [4] |
|---|---|---|---|---|---|---|---|
| 19 | Build a 50 KB JSON response | rps (↑) | 15,423 | 1.29× PASS | 15,210 (15,094–15,294) | 1.24× PASS | 12,246 |
| 19a | Build a 1 KB JSON response | rps (↑) | 173,265 | 1.35× PASS | 176,927 (176,723–178,111) | 1.36× PASS | 129,723 |
| 21a-p99 | 100 KB garbage per request at 10k req/s: p99 | p99_ms (↓) | 0.223 | 0.64× EXCEPTION | 3.15 (3.13–3.47) | 0.045× EXCEPTION | 0.143 |
| 21a-p999 | 100 KB garbage per request at 10k req/s: p99.9 | p999_ms (↓) | 3.33 | 0.050× EXCEPTION | 7.56 (7.50–8.17) | 0.021× EXCEPTION | 0.158 |
| 21b | 100 KB garbage per request, max rate | rps (↑) | 196,665 | 1.42× PASS | 180,158 (179,647–183,437) | 1.30× PASS | 138,191 |
| 21b-p99 | 100 KB garbage per request, max rate: p99 | p99_ms (↓) | 1.14 | 0.80× FAIL | 1.89 (1.88–2.02) | 0.48× FAIL | 0.913 |
| 21c | 10 KB garbage per request at 10k req/s: p99.9 | p999_ms (↓) | 0.288 | 0.55× FAIL | 0.268 (0.267–0.272) | 0.58× FAIL | 0.155 |
| 22 | p99.9 at a light 10k req/s | p999_ms (↓) | 0.194 | 0.80× FAIL | 0.709 (0.482–0.873) | 0.22× FAIL | 0.158 |
| 25 | Upload 1 MB streamed through a task: requests per server CPU-second | req_per_cpu_s (↑) | 2,540 | 0.21× EXCEPTION | 2,531 (2,507–2,535) | 0.20× EXCEPTION | 12,398 |
| 32 | Longest single pause at 10k req/s, no garbage | max_ms (↓) | 5.36 | 0.11× EXCEPTION | 9.68 (9.32–10.6) | 0.053× EXCEPTION | 0.514 |

Throughput barely moves (21b −8%). Tails under allocation are longer with one GC thread: 21a p99 0.22 → 3.15 ms
and p99.9 3.3 → 7.6 ms, 21b p99 1.1 → 1.9 ms, 22 0.19 → 0.71 ms, 32 5.4 → 9.7 ms; 21c is unchanged. No verdict
changes.

The two sections below explain earlier changes (rows 19 and 19a, the request-header rows and the remaining
failing rows) and still hold; their numbers are from the trees of 28 and 29 November.

## Rows 19 and 19a, 28 November

Until 28 November both rows were approved exceptions (0.19× and 0.53×). The Facil handler built a
`Dict{String,Any}` per record, with `"user$i"` strings, and serialised with JSON.jl. Timed alone (one thread,
BenchmarkTools, median), a 50 KB response took 377 µs: 274 µs building the dictionaries (66 µs of it the 880
interpolated strings, about 75 ns and five allocations each) and 101 µs in `JSON.json`.

The handler now builds a named tuple per record, joins the strings with `"user" * string(i)` (Node's source is
`'user' + i`) and calls `json_response`, which writes into the byte vector that is sent: 46 µs. Both sides still
build all the records and serialise them on every request; nothing is cached or precomputed. The Node side is
unchanged. The bodies parse to equal values with the keys in the same order; Facil's is longer (50,007 against
49,567 bytes, 983 against 975) because it writes `3.0` where `JSON.stringify` writes `3`.

Facil side of the two rows with other choices, 3 runs each, medians (min–max), same session; ratios against Node
in `20261128-210027`:

| Data built per request | Strings | Serialiser | 19: 50 KB | Ratio | 19a: 1 KB | Ratio |
|---|---|---|---|---|---|---|
| `Dict{String,Any}` per record (before) | `"user$i"` | JSON.jl 1.13.4 | 2,319 (2,314–2,363) | 0.19× | 69,424 (69,178–71,309) | 0.53× |
| `Dict{String,Any}` per record | `"user" * string(i)` | `json_response` | 3,357 (3,351–3,369) | 0.27× | 90,554 (89,275–90,663) | 0.70× |
| named tuple per record | `"user" * string(i)` | JSON.jl 1.13.4 | 8,367 (8,343–8,399) | 0.68× | 145,676 (144,726–146,522) | 1.12× |
| struct per record | `"user" * string(i)` | JSON3.jl | 9,484 (9,406–9,499) | 0.77× | 144,953 (144,362–145,869) | 1.11× |
| named tuple per record | `"user$i"` | `json_response` | 8,578 (8,533–8,649) | 0.70× | 145,924 (144,693–149,957) | 1.12× |
| named tuple per record (published) | `"user" * string(i)` | `json_response` | 15,702 (15,265–15,705) | 1.27× | 173,920 (172,708–175,685) | 1.34× |

Row 19 needs all three changes to pass: typed records, the built-in writer, and strings joined rather than
interpolated. Row 19a passes with typed records alone.

Run `20261128-210027` as printed by the driver:

| row | name | metric | facil | node | ratio | target | verdict | opponent | node (validation) | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| A1 | Tiny reply, 1 core | rps (↑) | 244,892 (243,007–248,077) | 170,401 (165,956–172,801) | 1.44× | ≥1.0 | PASS | node:http | 164,000 |  |
| A2 | 150-byte JSON, 1 core | rps (↑) | 235,635 (234,735–235,651) | 155,766 (155,053–156,871) | 1.51× | ≥1.0 | PASS | node:http | 146,000 |  |
| 19 | Build a 50 KB JSON response | rps (↑) | 15,702 (15,265–15,705) | 12,329 (12,246–12,337) | 1.27× | ≥1.0 | PASS | node:http | 12,266 |  |
| 19a | Build a 1 KB JSON response | rps (↑) | 173,920 (172,708–175,685) | 130,092 (129,431–130,428) | 1.34× | ≥1.0 | PASS | node:http | 96,768 |  |

## Reruns of 29 November

One change, measured with both sides and 3 runs per cell; the remaining failing rows profiled (macOS `sample`,
4 s under the row's load) and remeasured without a change; and row 25 investigated.

**Request headers (A19d: 0.98× to 2.14×).** A request's headers were appended to its `HeaderMap` one at a
time, and each append first searched the map for the name: for 98 custom names that is about 4,800 string
comparisons per request, over half of the reactor's CPU in the profile (`jl_egal`, `memcmp`). facil.io already
keeps one entry per name, so the copy now appends without the search. Before, on the same day and machine
(`efce23c`): 34,173 (32,952–34,291) against Node's 33,809. Run `20261129-004618`:

| row | name | metric | facil | node | ratio | target | verdict | opponent | node (validation) | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| A19a | 2 request headers | rps (↑) | 222,572 (216,559–223,334) | 156,219 (155,877–157,093) | 1.42× | ≥1.0 | PASS | node:http | 150,515 |  |
| A19b | 12 request headers | rps (↑) | 184,036 (183,235–184,079) | 123,475 (122,658–124,259) | 1.49× | ≥1.0 | PASS | node:http | 119,632 |  |
| A19c | 40 request headers | rps (↑) | 125,471 (125,249–125,576) | 65,617 (64,960–65,845) | 1.91× | ≥1.0 | PASS | node:http | 66,326 |  |
| A19d | 100 request headers | rps (↑) | 69,445 (68,697–71,081) | 32,442 (32,225–32,685) | 2.14× | ≥1.0 | PASS | node:http | 33,126 |  |
| A19e | 4 KB cookie | rps (↑) | 196,033 (194,863–197,158) | 145,437 (144,789–146,288) | 1.35× | ≥1.0 | PASS | node:http | 144,787 |  |
| A19f | 2 KB query string, parsed | rps (↑) | 40,075 (39,749–40,225) | 37,809 (37,479–38,035) | 1.06× | ≥1.0 | PASS | node:http | 35,348 |  |

**Rows remeasured without a change.** Run `20261129-011948`:

| row | name | metric | facil | node | ratio | target | verdict | opponent | node (validation) | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| A7 | CPU-bound handler, 2 cores | rps (↑) | 37,678 (37,673–37,745) | 36,032 (36,012–36,061) | 1.05× | ≥1.0 | PASS | cluster W=2 | 36,619 |  |
| A15c | Streaming 10 x 1 MB chunks, no delay | rps (↑) | 1,556 (1,539–1,571) | 1,485 (1,448–1,548) | 1.05× | ≥1.0 | PASS | node:http | 575 |  |
| 7-c10 | WebSocket echo 256 KB, 10 connections | msgs_per_s (↑) | 36,492 (36,412–36,535) | 37,100 (37,083–37,254) | 0.984× | ≥1.0 | EXCEPTION | uWebSockets.js | 36,177 |  |
| 7-c100 | WebSocket echo 256 KB, 100 connections | msgs_per_s (↑) | 29,251 (29,245–29,305) | 29,933 (29,863–30,009) | 0.977× | ≥1.0 | FAIL | uWebSockets.js | 29,448 |  |
| 7-c1000 | WebSocket echo 256 KB, 1000 connections | msgs_per_s (↑) | 19,222 (18,572–19,238) | 19,161 (18,977–19,685) | 1.00× | ≥1.0 | PASS | uWebSockets.js | 20,230 |  |
| 21b | 100 KB garbage per request, max rate | rps (↑) | 187,040 (186,004–188,540) | 131,220 (130,389–133,113) | 1.43× | ≥1.0 | PASS | node:http | 138,000 |  |
| 21b-p99 | 100 KB garbage per request, max rate: p99 | p99_ms (↓) | 1.17 (1.15–1.17) | 0.996 (0.969–1.00) | 0.852× | ≥1.0 | FAIL | node:http | 0.839 |  |
| 21c | 10 KB garbage per request at 10k req/s: p99.9 | p999_ms (↓) | 0.301 (0.3–0.302) | 0.162 (0.158–0.164) | 0.536× | ≥1.0 | FAIL | node:http | 0.164 |  |
| 22 | p99.9 at a light 10k req/s | p999_ms (↓) | 0.174 (0.173–0.178) | 0.161 (0.16–0.166) | 0.925× | ≥1.0 | FAIL | node:http | 0.262 |  |
| 23a | New connection per request, 100 clients | rps (↑) | 35,717 (34,125–36,893) | 35,309 (34,261–37,880) | 1.01× | ≥1.0 | PASS | node:http | 36,742 | facil:errors, node:errors |

- **7-c10, 7-c100, 7-c1000** (256 KB WebSocket echo against uWebSockets.js). The reactor thread spends 45% of
  its time in `read`, 42% in `writev` and 10% unmasking; everything else, the Julia callback included, is under
  3%. There is no copy in user space on either path, and an echo loop written in plain C on a loopback socket
  costs the same 40 µs of kernel time per message whether its buffer is aligned or not. Both servers are bound
  by the kernel's socket copies; 7-c1000 passed on the median and in 1 of 3 runs.
- **A15c** (10 × 1 MB streamed response): the reactor is in `writev` for every sample. Passed in each of the
  3 runs; the server code is the same as when it measured 0.98×.
- **A7** (CPU-bound handler on 2 cores): the handler's FNV loop is the row. Passed in all 3 runs here.
- **23a** (a connection per request): the server is idle for 61% of the run (`kevent`), Node's for about 40%:
  the Node.js client is the limit, so the ratio is 1.0 within the spread. The errors on both sides are
  `ECONNRESET` seen by the client (5 for Facil and 27 for Node in 250,000 connections).
- **22, 21c, 21b-p99** (tail latency under allocation). An inline request costs 490 bytes in 9 allocations
  inside Facil (the `Request`, its URI and header map, one string per header value) and the row's handler
  another 400 in 9; a task handler adds 560 bytes in 8. With the collector switched off altogether the p99.9
  of row 22 is 0.169 to 0.171 ms and of row 21c 0.171 to 0.180 ms, against Node's 0.161 and 0.162: without a
  single collection these rows reach Node's level, not past it. Rows 21c and 21b-p99 are set by the handler's
  own 10 KB and 100 KB of garbage per request.

**Row 25 and row 31 (not changed in the repository).** Facil side, 3 runs, `efce23c` plus the header change:
row 25 gives 2,447 (2,394–2,469) requests per CPU-second, and 8,996 (8,957–9,010) with
`JULIA_THREAD_SLEEP_THRESHOLD=0`; row 31 gives 0.169 ms and 0.173 cores, and 0.170 ms and 0.172 cores with the
variable. In the profile of row 25 all four Julia threads are near 90% CPU in `jl_task_get_next`: each chunk
wakes the reading task through Julia's scheduler, which wakes every idle thread, and each spins for 100 µs.
A 1 MB upload arrives in about eight chunks. With the variable set the reactor is the busy thread: 57% of its
time in `read` and 12% copying each chunk out of the read buffer.

An experiment that is not in the repository started the handler of a streamed body, and resumed its reader,
as a job for a pool worker that waits in C (one targeted wake-up, no other thread woken), falling back to
Julia's scheduler when no worker is free. Both sides, 3 runs (`20261129-013339`): row 25 at 7,674
(7,658–7,723) against Node's 12,090, 0.63×, and 10,095 with the variable (0.83×); rows 31, A26, 4, A11 and 27
unchanged. Leaving a wake-up queued for the next free worker instead of falling back measured 9,164 without
the variable. It was not landed: on Julia 1.10 the streamed-upload memory test (200 MB upload, resident memory
must grow by less than 150 MB) measured 136 to 158 MB in 8 runs, over the limit in 3, against 131 to 144 MB
without the change, and the cause was not found.


## Full run, 20261129-033504

runs per cell: 3; sides: both; machine: 15 cores; node v22.23.2; facil env: JULIA_NUM_GC_THREADS=4

Cells: median (min–max). ratio = facil/node for higher-is-better metrics, node/facil for lower-is-better, so >1 favours facil.
Flags: client = load client reached 90% of its cores (number is a lower bound); busy = machine under the idle bar before a run (verdict NOISY); errors = non-2xx/reset/stuck responses seen.

| row | name | metric | facil | node | ratio | target | verdict | opponent | node (validation) | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| A1 | Tiny reply, 1 core | rps (↑) | 227,856 (227,272–227,961) | 164,839 (163,880–166,251) | 1.38× | ≥1.0 | PASS | node:http | 164,000 |  |
| A2 | 150-byte JSON, 1 core | rps (↑) | 220,812 (220,523–221,490) | 149,007 (148,739–150,252) | 1.48× | ≥1.0 | PASS | node:http | 146,000 |  |
| A3 | POST echo | rps (↑) | 200,890 (194,730–201,251) | 129,989 (129,154–130,828) | 1.55× | ≥1.0 | PASS | node:http | 133,000 |  |
| A4 | 100 KB response | rps (↑) | 102,752 (100,609–103,123) | 79,854 (79,852–81,465) | 1.29× | ≥1.0 | PASS | node:http | 78,182 |  |
| A5 | 1 MB response | rps (↑) | 16,161 (16,132–16,265) | 15,483 (15,458–15,490) | 1.04× | ≥1.0 | PASS | node:http | 9,100 |  |
| A6 | CPU-bound handler (FNV 3x16 KB), 1 core | rps (↑) | 17,068 (17,063–17,115) | 17,490 (17,200–17,779) | 0.976× | ≥1.0 | FAIL | node:http | 15,900 |  |
| A7 | CPU-bound handler, 2 cores | rps (↑) | 36,618 (35,985–36,923) | 36,027 (35,973–36,067) | 1.02× | ≥1.0 | PASS | cluster W=2 | 36,619 |  |
| A8 | CPU-bound handler, 4 cores | rps (↑) | 68,732 (68,436–68,919) | 63,564 (63,464–63,590) | 1.08× | ≥1.0 | PASS | cluster W=4 | 65,899 |  |
| A9 | 1M requests, 10 per connection (client resets) | rps (↑) | 186,987 (186,951–187,343) | 146,959 (146,910–147,869) | 1.27× | ≥1.0 | PASS | node:http | 150,966 |  |
| A9-p99 | 1M requests, 10 per connection: p99 | p99_ms (↓) | 1.21 (1.19–1.23) | 6.26 (6.23–6.48) | 5.17× | ≥1.0 | PASS | node:http | 5.95 |  |
| A10 | 10,000 keep-alive connections: server CPU per request | cpu_us_per_req (↓) | 5.14 (5.10–6.50) | 8.39 (8.24–8.42) | 1.63× | ≥1.0 | PASS | node:http | 9.92 | facil:errors |
| A11 | gzip responses (100 KB JSON, level 6, off the event loop) | rps (↑) | 12,044 (11,880–12,277) | 7,663 (7,530–7,688) | 1.57× | ≥1.0 | PASS | node:http | 7,614 |  |
| A12a | Upload 1 KB, in memory | rps (↑) | 203,473 (203,080–205,679) | 138,202 (136,355–138,544) | 1.47× | ≥1.0 | PASS | node:http | 143,185 |  |
| A12b | Upload 64 KB, in memory | rps (↑) | 108,692 (107,741–109,265) | 70,389 (70,326–70,431) | 1.54× | ≥1.0 | PASS | node:http | 72,813 |  |
| A12c | Upload 1 MB, in memory | rps (↑) | 12,669 (12,655–12,695) | 9,174 (9,158–9,186) | 1.38× | ≥1.0 | PASS | node:http | 9,797 |  |
| A13a | TLS handshakes, ECDSA full, 10 clients | rps (↑) | 7,199 (7,057–7,223) | 6,702 (6,695–6,725) | 1.07× | ≥1.0 | PASS | node:https | 6,267 |  |
| A13b | TLS handshakes, RSA full, 10 clients | rps (↑) | 2,252 (2,248–2,269) | 2,205 (2,201–2,207) | 1.02× | ≥1.0 | PASS | node:https | 2,270 |  |
| A13c | TLS handshakes, RSA resumed, 10 clients | rps (↑) | 8,200 (8,094–8,204) | 7,957 (7,853–8,002) | 1.03× | ≥1.0 | PASS | node:https | 7,552 |  |
| A14 | WebSocket broadcast, 1,000 subscribers x 1,000 Hz | deliveries_per_s (↑) | 999,964 (997,848–999,973) | 850,640 (607,930–999,842) | 1.18× | ≥1.0 | PASS | uWebSockets.js | 674,104 |  |
| A15a | Streaming 10 x 1 KB chunks, no delay, 50 conns | rps (↑) | 163,157 (161,515–163,264) | 92,032 (90,635–92,117) | 1.77× | ≥1.0 | PASS | node:http | 73,323 | facil:client |
| A15b | Streaming 100 x 16 KB chunks, no delay | rps (↑) | 3,835 (3,712–3,859) | 3,825 (3,787–3,838) | 1.00× | ≥1.0 | PASS | node:http | 3,947 | facil:client, node:client |
| A15c | Streaming 10 x 1 MB chunks, no delay | rps (↑) | 1,348 (1,324–1,348) | 1,334 (1,332–1,357) | 1.01× | ≥1.0 | PASS | node:http | 575 |  |
| A16 | Keep-alive, 1,000 connections | rps (↑) | 219,290 (213,327–219,319) | 136,522 (136,014–138,047) | 1.61× | ≥1.0 | PASS | node:http | 139,607 |  |
| A17 | Keep-alive, 10,000 connections | rps (↑) | 205,360 (96,162–348,700) | 123,026 (120,326–123,193) | 1.67× | ≥1.0 | PASS | node:http | 86,667 | facil:errors |
| A18 | Keep-alive, 5,000 connections: p99 | p99_ms (↓) | 27.5 (27.1–27.7) | 59.4 (58.9–59.6) | 2.16× | ≥1.0 | PASS | node:http | 1,657 |  |
| A19a | 2 request headers | rps (↑) | 213,825 (213,734–217,712) | 150,087 (149,639–150,912) | 1.42× | ≥1.0 | PASS | node:http | 150,515 |  |
| A19b | 12 request headers | rps (↑) | 184,516 (183,977–184,601) | 119,901 (119,241–121,155) | 1.54× | ≥1.0 | PASS | node:http | 119,632 |  |
| A19c | 40 request headers | rps (↑) | 125,385 (124,354–125,946) | 65,050 (64,852–65,247) | 1.93× | ≥1.0 | PASS | node:http | 66,326 |  |
| A19d | 100 request headers | rps (↑) | 72,052 (70,444–72,236) | 32,665 (32,590–32,722) | 2.21× | ≥1.0 | PASS | node:http | 33,126 |  |
| A19e | 4 KB cookie | rps (↑) | 198,990 (197,888–199,400) | 144,304 (144,160–145,115) | 1.38× | ≥1.0 | PASS | node:http | 144,787 |  |
| A19f | 2 KB query string, parsed | rps (↑) | 40,038 (39,274–40,137) | 38,036 (37,719–38,094) | 1.05× | ≥1.0 | PASS | node:http | 35,348 |  |
| A20a | Pipelining depth 1 | rps (↑) | 230,405 (229,307–232,349) | 160,232 (157,953–160,313) | 1.44× | ≥1.0 | PASS | node:http | 125,946 | facil:client |
| A20b | Pipelining depth 4 | rps (↑) | 346,357 (345,418–348,243) | 224,526 (223,253–225,211) | 1.54× | ≥1.0 | PASS | node:http | 157,706 |  |
| A20c | Pipelining depth 16 | rps (↑) | 373,910 (370,701–378,774) | 242,160 (239,408–242,480) | 1.54× | ≥1.0 | PASS | node:http | 171,229 |  |
| A21 | Fixed 50k req/s: p99 | p99_ms (↓) | 0.0561 (0.0558–0.0569) | 0.0626 (0.0623–0.0632) | 1.12× | ≥1.0 | PASS | node:http | 0.082 |  |
| A22 | Fixed 100k req/s: p99 | p99_ms (↓) | 0.0558 (0.0537–0.0606) | 0.0895 (0.0891–0.0952) | 1.60× | ≥1.0 | PASS | node:http | 2.37 |  |
| A24 | JSON parse 1 KB POST | rps (↑) | 135,959 (135,638–136,514) | 110,912 (110,362–111,367) | 1.23× | ≥1.0 | PASS | node:http | 94,806 |  |
| A25a | Float sum handler (1e5 floats) | rps (↑) | 87,466 (87,457–87,628) | 15,479 (15,386–15,566) | 5.65× | ≥1.0 | PASS | node:http | 13,623 |  |
| A25b | FNV-1a over 4 KB handler | rps (↑) | 128,470 (128,045–128,544) | 102,126 (101,322–102,214) | 1.26× | ≥1.0 | PASS | node:http | 80,922 |  |
| A26 | Task-based tiny handler, 4 Julia threads | rps (↑) | 202,005 (199,118–203,230) | 180,170 (179,699–181,436) | 1.12× | ≥1.0 | PASS | node:http | 127,616 |  |
| A27 | HTTPS JSON, keep-alive | rps (↑) | 156,292 (155,782–156,539) | 129,089 (129,049–129,311) | 1.21× | ≥1.0 | PASS | node:https | 130,803 |  |
| A28 | Memory per idle WebSocket (10,000 open) | bytes_per_conn (↓) | 1,683 (1,658–1,715) | 632 (631–641) | 0.376× | ≥1.0 | FAIL | uWebSockets.js | 629 |  |
| A29 | WebSocket echo 64 B, 100 connections | msgs_per_s (↑) | 280,885 (280,755–281,446) | 277,198 (275,887–277,790) | 1.01× | ≥1.0 | PASS | uWebSockets.js | 266,428 |  |
| A30 | WebSocket echo 64 B, 100 connections, vs ws | msgs_per_s (↑) | 280,885 (280,755–281,446) | 218,335 (217,570–220,269) | 1.29× | ≥1.0 | PASS | ws | 208,438 |  |
| 1 | CPU-bound handler, 8 cores | rps (↑) | 125,531 (125,389–125,863) | 122,345 (120,926–123,354) | 1.03× | ≥1.0 | PASS | cluster W=8 | 126,001 |  |
| 2 | Tiny reply (JSON), 4 cores | rps (↑) | 185,503 (185,364–186,503) | 179,116 (178,977–179,502) | 1.04× | ≥1.0 | PASS | cluster W=4 | 178,490 |  |
| 3 | Tiny reply (JSON), 8 cores | rps (↑) | 170,659 (169,829–170,769) | 168,489 (168,355–169,130) | 1.01× | ≥1.0 | PASS | cluster W=8 | 169,429 |  |
| 4 | Async (task) handler, tiny reply, 1 reactor + 2 Julia threads | rps (↑) | 208,510 (206,502–209,001) | 155,141 (153,256–155,406) | 1.34× | ≥1.0 | PASS | node:http | 158,795 |  |
| 5a | HTTPS 100 KB, no-copy body | rps (↑) | 37,265 (37,217–37,339) | 30,048 (30,013–30,074) | 1.24× | ≥1.0 | PASS | node:https | 30,176 |  |
| 5b | HTTPS 1 MB, no-copy body | rps (↑) | 4,670 (4,648–4,683) | 4,058 (4,037–4,069) | 1.15× | ≥1.0 | PASS | node:https | 4,066 |  |
| 6a | Paced streaming from a Julia task, 10 x 1 KB, 1 ms apart | rps (↑) | 19,141 (19,088–19,144) | 8,230 (8,134–8,356) | 2.33× | ≥1.0 | PASS | node:http | 7,231 | facil:client |
| 6b | Paced streaming from a Julia task, 100 x 16 KB, 1 ms apart | rps (↑) | 1,878 (1,871–1,885) | 833 (825–833) | 2.25× | ≥1.0 | PASS | node:http | 700 | facil:client |
| 6c | Paced streaming from a Julia task, 1000 x 1 KB, 1 ms apart | rps (↑) | 183 (183–183) | 66.7 (66.7–66.7) | 2.75× | ≥1.0 | PASS | node:http | 66.7 |  |
| 7-c10 | WebSocket echo 256 KB, 10 connections | msgs_per_s (↑) | 36,354 (36,170–36,832) | 37,261 (37,246–37,415) | 0.976× | ≥1.0 | EXCEPTION | uWebSockets.js | 36,177 |  |
| 7-c100 | WebSocket echo 256 KB, 100 connections | msgs_per_s (↑) | 29,480 (29,380–29,485) | 30,174 (30,121–30,220) | 0.977× | ≥1.0 | FAIL | uWebSockets.js | 29,448 |  |
| 7-c1000 | WebSocket echo 256 KB, 1000 connections | msgs_per_s (↑) | 19,160 (19,104–19,553) | 19,497 (19,228–20,198) | 0.983× | ≥1.0 | FAIL | uWebSockets.js | 20,230 |  |
| 7b-64 | WebSocket echo 64 B, 10 connections | msgs_per_s (↑) | 248,042 (247,663–248,401) | 243,158 (243,010–243,213) | 1.02× | ≥1.0 | PASS | uWebSockets.js | 248,612 |  |
| 7b-1k | WebSocket echo 1 KB, 10 connections | msgs_per_s (↑) | 245,896 (245,577–246,302) | 239,105 (238,707–239,550) | 1.03× | ≥1.0 | PASS | uWebSockets.js | 246,611 |  |
| 7b-16k | WebSocket echo 16 KB, 10 connections | msgs_per_s (↑) | 187,850 (187,128–188,775) | 184,295 (183,890–184,427) | 1.02× | ≥1.0 | PASS | uWebSockets.js | 188,787 |  |
| 8 | WebSocket permessage-deflate, 4 KB JSON echo, 100 connections | msgs_per_s (↑) | 59,181 (59,027–59,307) | 54,963 (54,846–55,013) | 1.08× | ≥1.0 | PASS | uWebSockets.js | 56,286 |  |
| 9 | 10 MB chunked upload, buffered | rps (↑) | 718 (713–734) | 490 (489–495) | 1.47× | ≥1.0 | PASS | node:http | 495 |  |
| 10 | Memory, idle | rss_mb (↓) | 373 (373–374) | 50.8 (50.7–51.0) | 0.136× | ≥1.0 | EXCEPTION | node:http | 44.7 |  |
| 10-sysimg | Memory, idle (Facil: PackageCompiler sysimage, /json-only server) | rss_mb (↓) | 326 (326–326) | 50.8 (50.7–51.0) | 0.156× | ≥1.0 | EXCEPTION | node:http | 44.7 |  |
| 11 | Memory, 10,000 keep-alive connections under load | rss_max_mb (↓) | 429 (413–431) | 248 (190–248) | 0.577× | ≥1.0 | EXCEPTION | node:http | 223 | facil:errors |
| 12 | Start-up to first response | startup_ms (↓) | 705 (703–711) | 29.1 (28.7–29.1) | 0.0413× | ≥1.0 | EXCEPTION | node:http | 31.3 |  |
| 12-sysimg | Start-up to first response (Facil: PackageCompiler sysimage, /json-only server) | startup_ms (↓) | 273 (273–275) | 29.1 (28.7–29.1) | 0.106× | ≥1.0 | EXCEPTION | node:http | 31.3 |  |
| 12-json | Start-up to first response (Facil: plain julia, /json-only server) | startup_ms (↓) | 435 (432–437) | 29.1 (28.7–29.1) | 0.0669× | ≥1.0 | EXCEPTION | node:http | 31.3 |  |
| 13 | First request | first_req_ms (↓) | 274 (273–274) | 2.00 (1.99–2.01) | 0.00733× | ≥1.0 | EXCEPTION | node:http | 2.42 |  |
| 13-sysimg | First request (Facil: PackageCompiler sysimage, /json-only server) | first_req_ms (↓) | 6.81 (5.57–7.07) | 2.00 (1.99–2.01) | 0.294× | ≥1.0 | EXCEPTION | node:http | 2.42 |  |
| 13-json | First request (Facil: plain julia, /json-only server) | first_req_ms (↓) | 6.05 (4.80–6.21) | 2.00 (1.99–2.01) | 0.332× | ≥1.0 | EXCEPTION | node:http | 2.42 |  |
| 14 | 200 slow-header connections (slowloris), held after 150 s | held (↓) | 0 (0–0) | 0 (0–0) | 1.00× | ≥1.0 | PASS | node:http | 0 |  |
| 15 | 200 slow readers of 8 x 1 MB: RSS growth | rss_growth_mb (↓) | 2.10 (1.90–2.20) | 9.80 (9.20–10.5) | 4.67× | ≥1.0 | PASS | node:http | 6.20 |  |
| 17a | Handler waits 1 ms (Facil.sleep), 100 connections | rps (↑) | 85,602 (85,458–85,678) | 52,041 (51,288–54,999) | 1.64× | ≥1.0 | PASS | node:http | 48,600 |  |
| 17b | Handler waits 1 ms (Facil.sleep), 1000 connections | rps (↑) | 160,048 (158,352–162,003) | 132,388 (130,144–133,137) | 1.21× | ≥1.0 | PASS | node:http | 145,680 |  |
| 18a | Handler waits 10 ms (Facil.sleep), 100 connections | rps (↑) | 9,833 (9,827–9,844) | 7,621 (7,608–7,628) | 1.29× | ≥1.0 | PASS | node:http | 7,545 |  |
| 18b | Handler waits 10 ms (Facil.sleep), 1000 connections | rps (↑) | 95,453 (94,828–95,612) | 80,120 (79,842–80,761) | 1.19× | ≥1.0 | PASS | node:http | 81,000 |  |
| 19 | Build a 50 KB JSON response | rps (↑) | 15,657 (13,452–15,816) | 12,118 (12,023–12,219) | 1.29× | ≥1.0 | PASS | node:http | 12,266 |  |
| 19a | Build a 1 KB JSON response | rps (↑) | 173,265 (172,723–174,586) | 128,711 (128,633–129,832) | 1.35× | ≥1.0 | PASS | node:http | 96,768 |  |
| 20 | Task-based handler on 1 Julia thread | rps (↑) | 244,732 (244,596–246,066) | 180,170 (179,699–181,436) | 1.36× | ≥1.0 | PASS | node:http | 127,616 | facil:client |
| 21a-p99 | 100 KB garbage per request at 10k req/s: p99 | p99_ms (↓) | 0.223 (0.217–0.226) | 0.142 (0.142–0.142) | 0.636× | ≥1.0 | EXCEPTION | node:http | 0.145 |  |
| 21a-p999 | 100 KB garbage per request at 10k req/s: p99.9 | p999_ms (↓) | 3.30 (3.19–3.39) | 0.155 (0.155–0.158) | 0.047× | ≥1.0 | EXCEPTION | node:http | 0.24 |  |
| 21b | 100 KB garbage per request, max rate | rps (↑) | 196,665 (196,062–198,749) | 138,639 (138,607–139,460) | 1.42× | ≥1.0 | PASS | node:http | 138,000 |  |
| 21b-p99 | 100 KB garbage per request, max rate: p99 | p99_ms (↓) | 1.14 (1.11–1.15) | 0.913 (0.91–0.915) | 0.802× | ≥1.0 | FAIL | node:http | 0.839 |  |
| 21c | 10 KB garbage per request at 10k req/s: p99.9 | p999_ms (↓) | 0.286 (0.285–0.286) | 0.159 (0.153–0.162) | 0.556× | ≥1.0 | FAIL | node:http | 0.164 |  |
| 22 | p99.9 at a light 10k req/s | p999_ms (↓) | 0.173 (0.171–0.175) | 0.166 (0.151–0.183) | 0.954× | ≥1.0 | FAIL | node:http | 0.262 |  |
| 23a | New connection per request, 100 clients | rps (↑) | 35,108 (34,920–35,826) | 35,596 (35,515–36,520) | 0.986× | ≥1.0 | FAIL | node:http | 36,742 | facil:errors, node:errors |
| 23b | New connection per request, 10 clients | rps (↑) | 35,629 (35,588–36,115) | 35,403 (34,492–36,185) | 1.01× | ≥1.0 | PASS | node:http | 36,032 |  |
| 24a | Upload 10 MB, default body handling (no spooling) | rps (↑) | 1,004 (1,000–1,007) | 702 (696–707) | 1.43× | ≥1.0 | PASS | node:http | 720 |  |
| 24b | Upload 100 MB, default body handling (no spooling) | rps (↑) | 121 (121–122) | 74.8 (74.7–75.1) | 1.62× | ≥1.0 | PASS | node:http | 75.2 |  |
| 25 | Upload 1 MB streamed through a task: requests per server CPU-second | req_per_cpu_s (↑) | 2,540 (2,540–2,546) | 12,209 (12,184–12,250) | 0.208× | ≥1.0 | EXCEPTION | node:http | 12,853 |  |
| 26 | WebSocket broadcast, 10,000 subscribers x 100 Hz | deliveries_per_s (↑) | 173,636 (155,794–211,849) | 249,376 (204,166–273,001) | 0.696× | ≥1.0 | EXCEPTION | uWebSockets.js | 206,142 | facil:errors, node:errors |
| 27 | Streamed gzip of 100 KB JSON | rps (↑) | 11,093 (11,052–11,108) | 6,932 (6,731–6,965) | 1.60× | ≥1.0 | PASS | node:http | 6,583 |  |
| 28a | Whole response 32 KB (gather-write) | rps (↑) | 150,656 (150,357–151,467) | 106,656 (106,357–106,656) | 1.41× | ≥1.0 | PASS | node:http | 81,760 | facil:client |
| 28b | Whole response 100 KB (gather-write) | rps (↑) | 87,691 (87,115–88,715) | 72,128 (67,691–72,501) | 1.22× | ≥1.0 | PASS | node:http | 60,560 | facil:client |
| 29 | Whole response 1 MB (gather-write) | rps (↑) | 5,617 (5,577–6,095) | 5,907 (5,660–6,065) | 0.951× | ≥1.0 | FAIL | node:http | 6,575 | facil:client, node:client |
| 30a | Brotli level 4, 100 KB JSON, on the event loop | rps (↑) | 3,119 (3,114–3,239) | 3,047 (2,915–3,053) | 1.02× | ≥1.0 | PASS | node:http | 3,169 |  |
| 30b | zstd level 3, 100 KB JSON, on the event loop | rps (↑) | 9,017 (7,680–9,191) | 7,963 (7,004–8,243) | 1.13× | ≥1.0 | PASS | node:http | 8,197 |  |
| 31-p99 | Task handler at 10k req/s: p99 | p99_ms (↓) | 0.196 (0.171–0.2) | 0.147 (0.144–0.16) | 0.749× | ≥1.0 | EXCEPTION | node:http | 0.145 |  |
| 31-cpu | Task handler at 10k req/s: server cores used | server_cores (↓) | 0.182 (0.179–0.185) | 0.15 (0.148–0.152) | 0.821× | ≥1.0 | EXCEPTION | node:http | 0.15 |  |
| 32 | Longest single pause at 10k req/s, no garbage | max_ms (↓) | 4.08 (3.87–4.83) | 0.46 (0.434–0.688) | 0.113× | ≥1.0 | EXCEPTION | node:http | 1.60 |  |

EXCEPTION = under target on a row with an approved exception:

- 7-c10: macOS kernel networking limits (writev-bound, socket-memory exhaustion and retransmits); recheck on Linux
- 10: Julia runtime start-up, memory and first-request cost
- 10-sysimg: Julia runtime start-up, memory and first-request cost
- 11: Julia runtime start-up, memory and first-request cost
- 12: Julia runtime start-up, memory and first-request cost
- 12-sysimg: Julia runtime start-up, memory and first-request cost
- 12-json: Julia runtime start-up, memory and first-request cost
- 13: Julia runtime start-up, memory and first-request cost
- 13-sysimg: Julia runtime start-up, memory and first-request cost
- 13-json: Julia runtime start-up, memory and first-request cost
- 21a-p99: Julia GC pauses; still under target with JULIA_NUM_GC_THREADS=4
- 21a-p999: Julia GC pauses; still under target with JULIA_NUM_GC_THREADS=4
- 25: Task handlers pay two cross-thread hand-offs per request or chunk; use inline=true or on_chunk, which beat Node
- 26: macOS kernel networking limits (writev-bound, socket-memory exhaustion and retransmits); recheck on Linux
- 31-p99: Task handlers pay two cross-thread hand-offs per request or chunk; use inline=true or on_chunk, which beat Node
- 31-cpu: Task handlers pay two cross-thread hand-offs per request or chunk; use inline=true or on_chunk, which beat Node
- 32: Julia GC pauses; still under target with JULIA_NUM_GC_THREADS=4

## Rerun of changed and noisy rows, 20261129-054437

runs per cell: 3; sides: both; machine: 15 cores; node v22.23.2; facil env: JULIA_NUM_GC_THREADS=4

Cells: median (min–max). ratio = facil/node for higher-is-better metrics, node/facil for lower-is-better, so >1 favours facil.
Flags: client = load client reached 90% of its cores (number is a lower bound); busy = machine under the idle bar before a run (verdict NOISY); errors = non-2xx/reset/stuck responses seen.

| row | name | metric | facil | node | ratio | target | verdict | opponent | node (validation) | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| A6 | CPU-bound handler (FNV 3x16 KB), 1 core | rps (↑) | 16,990 (15,155–17,029) | 16,917 (16,425–17,015) | 1.00× | ≥1.0 | PASS | node:http | 15,900 |  |
| A10 | 10,000 keep-alive connections: server CPU per request | cpu_us_per_req (↓) | 6.90 (6.44–7.34) | 8.98 (8.90–9.70) | 1.30× | ≥1.0 | PASS | node:http | 9.92 | facil:errors |
| A14 | WebSocket broadcast, 1,000 subscribers x 1,000 Hz | deliveries_per_s (↑) | 999,924 (985,563–999,936) | 594,529 (257,220–655,705) | 1.68× | ≥1.0 | PASS | uWebSockets.js | 674,104 |  |
| A17 | Keep-alive, 10,000 connections | rps (↑) | 74,959 (64,347–90,173) | 113,145 (99,035–114,136) | 0.663× | ≥1.0 | FAIL | node:http | 86,667 | facil:errors |
| A22 | Fixed 100k req/s: p99 | p99_ms (↓) | 0.33 (0.05–28.5) | 0.196 (0.0938–3,666) | 0.593× | ≥1.0 | FAIL | node:http | 2.37 | node:errors |
| A28 | Memory per idle WebSocket (10,000 open) | bytes_per_conn (↓) | 1,653 (1,643–1,679) | 634 (628–642) | 0.384× | ≥1.0 | FAIL | uWebSockets.js | 629 |  |
| 7-c1000 | WebSocket echo 256 KB, 1000 connections | msgs_per_s (↑) | 19,150 (18,784–19,172) | 19,243 (18,940–19,710) | 0.995× | ≥1.0 | FAIL | uWebSockets.js | 20,230 |  |
| 11 | Memory, 10,000 keep-alive connections under load | rss_max_mb (↓) | 422 (422–423) | 248 (237–265) | 0.586× | ≥1.0 | EXCEPTION | node:http | 223 | facil:errors |
| 13-sysimg | First request (Facil: PackageCompiler sysimage, /json-only server) | first_req_ms (↓) | 6.49 (6.28–6.74) | 2.08 (2.03–2.11) | 0.32× | ≥1.0 | EXCEPTION | node:http | 2.42 |  |
| 13-json | First request (Facil: plain julia, /json-only server) | first_req_ms (↓) | 6.18 (5.88–6.39) | 2.08 (2.03–2.11) | 0.336× | ≥1.0 | EXCEPTION | node:http | 2.42 |  |
| 15 | 200 slow readers of 8 x 1 MB: RSS growth | rss_growth_mb (↓) | 2.10 (1.90–2.20) | 10.1 (9.10–10.2) | 4.81× | ≥1.0 | PASS | node:http | 6.20 |  |
| 17a | Handler waits 1 ms (Facil.sleep), 100 connections | rps (↑) | 85,011 (84,337–85,912) | 56,266 (55,217–59,768) | 1.51× | ≥1.0 | PASS | node:http | 48,600 |  |
| 19 | Build a 50 KB JSON response | rps (↑) | 15,423 (14,897–15,530) | 11,961 (11,810–12,089) | 1.29× | ≥1.0 | PASS | node:http | 12,266 |  |
| 21a-p999 | 100 KB garbage per request at 10k req/s: p99.9 | p999_ms (↓) | 3.33 (3.25–3.44) | 0.167 (0.163–0.187) | 0.0502× | ≥1.0 | EXCEPTION | node:http | 0.24 |  |
| 21c | 10 KB garbage per request at 10k req/s: p99.9 | p999_ms (↓) | 0.288 (0.288–0.292) | 0.157 (0.156–0.159) | 0.545× | ≥1.0 | FAIL | node:http | 0.164 |  |
| 22 | p99.9 at a light 10k req/s | p999_ms (↓) | 0.194 (0.181–0.204) | 0.155 (0.152–0.157) | 0.798× | ≥1.0 | FAIL | node:http | 0.262 |  |
| 23a | New connection per request, 100 clients | rps (↑) | 33,454 (33,368–36,173) | 35,616 (34,318–36,985) | 0.939× | ≥1.0 | FAIL | node:http | 36,742 | facil:errors, node:errors |
| 26 | WebSocket broadcast, 10,000 subscribers x 100 Hz | deliveries_per_s (↑) | 202,204 (137,450–231,478) | 191,677 (158,583–232,311) | 1.05× | ≥1.0 | PASS | uWebSockets.js | 206,142 | facil:errors, node:errors |
| 28b | Whole response 100 KB (gather-write) | rps (↑) | 87,904 (87,872–88,160) | 72,085 (71,904–72,768) | 1.22× | ≥1.0 | PASS | node:http | 60,560 | facil:client |
| 29 | Whole response 1 MB (gather-write) | rps (↑) | 6,476 (6,453–6,583) | 6,394 (6,380–6,436) | 1.01× | ≥1.0 | PASS | node:http | 6,575 | facil:client, node:client |
| 30b | zstd level 3, 100 KB JSON, on the event loop | rps (↑) | 9,183 (9,176–9,189) | 8,342 (8,325–8,347) | 1.10× | ≥1.0 | PASS | node:http | 8,197 |  |
| 31-p99 | Task handler at 10k req/s: p99 | p99_ms (↓) | 0.169 (0.168–0.17) | 0.141 (0.141–0.141) | 0.832× | ≥1.0 | EXCEPTION | node:http | 0.145 |  |
| 32 | Longest single pause at 10k req/s, no garbage | max_ms (↓) | 5.36 (3.94–5.60) | 0.567 (0.538–0.7) | 0.106× | ≥1.0 | EXCEPTION | node:http | 1.60 |  |

EXCEPTION = under target on a row with an approved exception:

- 11: Julia runtime start-up, memory and first-request cost
- 13-sysimg: Julia runtime start-up, memory and first-request cost
- 13-json: Julia runtime start-up, memory and first-request cost
- 21a-p999: Julia GC pauses; still under target with JULIA_NUM_GC_THREADS=4
- 26: macOS kernel networking limits (writev-bound, socket-memory exhaustion and retransmits); recheck on Linux
- 31-p99: Task handlers pay two cross-thread hand-offs per request or chunk; use inline=true or on_chunk, which beat Node
- 32: Julia GC pauses; still under target with JULIA_NUM_GC_THREADS=4

## Third run of A10, A17, 11 and A22, 20261129-062234

runs per cell: 3; sides: both; machine: 15 cores; node v22.23.2; facil env: JULIA_NUM_GC_THREADS=4

Cells: median (min–max). ratio = facil/node for higher-is-better metrics, node/facil for lower-is-better, so >1 favours facil.
Flags: client = load client reached 90% of its cores (number is a lower bound); busy = machine under the idle bar before a run (verdict NOISY); errors = non-2xx/reset/stuck responses seen.

| row | name | metric | facil | node | ratio | target | verdict | opponent | node (validation) | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| A10 | 10,000 keep-alive connections: server CPU per request | cpu_us_per_req (↓) | 5.91 (5.25–6.54) | 8.56 (8.56–8.85) | 1.45× | ≥1.0 | PASS | node:http | 9.92 | facil:errors |
| A17 | Keep-alive, 10,000 connections | rps (↑) | 112,442 (94,548–308,649) | 119,991 (116,760–120,596) | 0.937× | ≥1.0 | FAIL | node:http | 86,667 | facil:errors |
| A22 | Fixed 100k req/s: p99 | p99_ms (↓) | 0.0588 (0.0555–0.0602) | 0.091 (0.0903–0.0911) | 1.55× | ≥1.0 | PASS | node:http | 2.37 |  |
| 11 | Memory, 10,000 keep-alive connections under load | rss_max_mb (↓) | 423 (417–439) | 237 (197–242) | 0.562× | ≥1.0 | EXCEPTION | node:http | 223 | facil:errors |

EXCEPTION = under target on a row with an approved exception:

- 11: Julia runtime start-up, memory and first-request cost

## One GC thread, 20261129-062749

runs per cell: 3; sides: both; machine: 15 cores; node v22.23.2; facil env: JULIA_NUM_GC_THREADS=1

Cells: median (min–max). ratio = facil/node for higher-is-better metrics, node/facil for lower-is-better, so >1 favours facil.
Flags: client = load client reached 90% of its cores (number is a lower bound); busy = machine under the idle bar before a run (verdict NOISY); errors = non-2xx/reset/stuck responses seen.

| row | name | metric | facil | node | ratio | target | verdict | opponent | node (validation) | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| 19 | Build a 50 KB JSON response | rps (↑) | 15,210 (15,094–15,294) | 12,246 (12,242–12,255) | 1.24× | ≥1.0 | PASS | node:http | 12,266 |  |
| 19a | Build a 1 KB JSON response | rps (↑) | 176,927 (176,723–178,111) | 129,723 (129,330–129,831) | 1.36× | ≥1.0 | PASS | node:http | 96,768 |  |
| 21a-p99 | 100 KB garbage per request at 10k req/s: p99 | p99_ms (↓) | 3.15 (3.13–3.47) | 0.143 (0.142–0.144) | 0.0452× | ≥1.0 | EXCEPTION | node:http | 0.145 |  |
| 21a-p999 | 100 KB garbage per request at 10k req/s: p99.9 | p999_ms (↓) | 7.56 (7.50–8.17) | 0.158 (0.156–0.169) | 0.0209× | ≥1.0 | EXCEPTION | node:http | 0.24 |  |
| 21b | 100 KB garbage per request, max rate | rps (↑) | 180,158 (179,647–183,437) | 138,191 (137,571–139,444) | 1.30× | ≥1.0 | PASS | node:http | 138,000 |  |
| 21b-p99 | 100 KB garbage per request, max rate: p99 | p99_ms (↓) | 1.89 (1.88–2.02) | 0.913 (0.901–0.921) | 0.484× | ≥1.0 | FAIL | node:http | 0.839 |  |
| 21c | 10 KB garbage per request at 10k req/s: p99.9 | p999_ms (↓) | 0.268 (0.267–0.272) | 0.155 (0.152–0.155) | 0.578× | ≥1.0 | FAIL | node:http | 0.164 |  |
| 22 | p99.9 at a light 10k req/s | p999_ms (↓) | 0.709 (0.482–0.873) | 0.158 (0.155–0.158) | 0.222× | ≥1.0 | FAIL | node:http | 0.262 |  |
| 25 | Upload 1 MB streamed through a task: requests per server CPU-second | req_per_cpu_s (↑) | 2,531 (2,507–2,535) | 12,398 (12,210–12,483) | 0.204× | ≥1.0 | EXCEPTION | node:http | 12,853 |  |
| 32 | Longest single pause at 10k req/s, no garbage | max_ms (↓) | 9.68 (9.32–10.6) | 0.514 (0.495–0.698) | 0.0532× | ≥1.0 | EXCEPTION | node:http | 1.60 |  |

EXCEPTION = under target on a row with an approved exception:

- 21a-p99: Julia GC pauses; still under target with JULIA_NUM_GC_THREADS=4
- 21a-p999: Julia GC pauses; still under target with JULIA_NUM_GC_THREADS=4
- 25: Task handlers pay two cross-thread hand-offs per request or chunk; use inline=true or on_chunk, which beat Node
- 32: Julia GC pauses; still under target with JULIA_NUM_GC_THREADS=4

## 100 KB garbage rows with `--heap-target-increment=64M`, 20261130-120101

The four rows' `julia_args` in `rows.json` add the flag to the Facil server; the driver's header line does not
record per-row flags.

runs per cell: 3; sides: both; machine: 15 cores; node v22.23.2; facil env: JULIA_NUM_GC_THREADS=4

Cells: median (min–max). ratio = facil/node for higher-is-better metrics, node/facil for lower-is-better, so >1 favours facil.
Flags: client = load client reached 90% of its cores (number is a lower bound); busy = machine under the idle bar before a run (verdict NOISY); errors = non-2xx/reset/stuck responses seen.

| row | name | metric | facil | node | ratio | target | verdict | opponent | node (validation) | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| 21a-p99 | 100 KB garbage per request at 10k req/s: p99 | p99_ms (↓) | 0.157 (0.139–0.157) | 0.154 (0.143–0.448) | 0.984× | ≥1.0 | EXCEPTION | node:http | 0.145 |  |
| 21a-p999 | 100 KB garbage per request at 10k req/s: p99.9 | p999_ms (↓) | 0.561 (0.385–0.606) | 0.307 (0.205–6.60) | 0.547× | ≥1.0 | EXCEPTION | node:http | 0.24 |  |
| 21b | 100 KB garbage per request, max rate | rps (↑) | 203,408 (196,714–209,006) | 127,534 (125,687–132,102) | 1.59× | ≥1.0 | PASS | node:http | 138,000 |  |
| 21b-p99 | 100 KB garbage per request, max rate: p99 | p99_ms (↓) | 0.622 (0.611–1.19) | 1.24 (0.922–1.51) | 2.00× | ≥1.0 | PASS | node:http | 0.839 |  |

EXCEPTION = under target on a row with an approved exception:

- 21a-p99: Julia GC pauses; still under target with JULIA_NUM_GC_THREADS=4
- 21a-p999: Julia GC pauses; still under target with JULIA_NUM_GC_THREADS=4

## Echo, broadcast and neighbour rows with patch 29, 20261130-171520

runs per cell: 3; sides: both; machine: 15 cores; node v22.23.2; facil env: JULIA_NUM_GC_THREADS=4

Cells: median (min–max). ratio = facil/node for higher-is-better metrics, node/facil for lower-is-better, so >1 favours facil.
Flags: client = load client reached 90% of its cores (number is a lower bound); busy = machine under the idle bar before a run (verdict NOISY); errors = non-2xx/reset/stuck responses seen.

| row | name | metric | facil | node | ratio | target | verdict | opponent | node (validation) | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| A26 | Task-based tiny handler, 4 Julia threads | rps (↑) | 195,346 (194,416–196,060) | 169,071 (168,223–169,189) | 1.16× | ≥1.0 | PASS | node:http | 127,616 |  |
| A27 | HTTPS JSON, keep-alive | rps (↑) | 143,687 (142,277–145,387) | 125,001 (124,751–125,034) | 1.15× | ≥1.0 | PASS | node:https | 130,803 |  |
| 7-c10 | WebSocket echo 256 KB, 10 connections | msgs_per_s (↑) | 36,844 (36,793–37,015) | 35,683 (35,451–36,114) | 1.03× | ≥1.0 | PASS | uWebSockets.js | 36,177 |  |
| 7-c100 | WebSocket echo 256 KB, 100 connections | msgs_per_s (↑) | 30,404 (30,399–30,452) | 29,625 (29,573–29,894) | 1.03× | ≥1.0 | PASS | uWebSockets.js | 29,448 |  |
| 7-c1000 | WebSocket echo 256 KB, 1000 connections | msgs_per_s (↑) | 20,263 (17,701–20,293) | 20,033 (19,889–20,439) | 1.01× | ≥1.0 | PASS | uWebSockets.js | 20,230 |  |
| 7b-64 | WebSocket echo 64 B, 10 connections | msgs_per_s (↑) | 250,765 (250,345–251,205) | 244,935 (244,017–245,350) | 1.02× | ≥1.0 | PASS | uWebSockets.js | 248,612 |  |
| 7b-1k | WebSocket echo 1 KB, 10 connections | msgs_per_s (↑) | 249,650 (248,070–251,584) | 242,462 (241,330–242,764) | 1.03× | ≥1.0 | PASS | uWebSockets.js | 246,611 |  |
| 7b-16k | WebSocket echo 16 KB, 10 connections | msgs_per_s (↑) | 192,527 (192,165–193,756) | 186,524 (185,895–187,132) | 1.03× | ≥1.0 | PASS | uWebSockets.js | 188,787 |  |
| 26 | WebSocket broadcast, 10,000 subscribers x 100 Hz | deliveries_per_s (↑) | 201,868 (168,948–204,151) | 229,232 (227,072–271,900) | 0.881× | ≥1.0 | EXCEPTION | uWebSockets.js | 206,142 | facil:errors, node:errors |

EXCEPTION = under target on a row with an approved exception:

- 7-c10: macOS kernel networking limits (writev-bound, socket-memory exhaustion and retransmits); recheck on Linux
- 26: macOS kernel networking limits (writev-bound, socket-memory exhaustion and retransmits); recheck on Linux
