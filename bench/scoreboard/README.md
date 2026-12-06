# Node.js scoreboard (release gate, milestone M10)

Runs every row of the plan's "faster than Node.js" section against the fastest Node option for
that job and prints facil/Node ratios. The package is not released while a row is under its
target without an approved exception.

```
bench/scoreboard/build.sh                          # clients, pinned Node packages, payloads, certs
bench/scoreboard/run.sh --list                     # the rows
bench/scoreboard/run.sh                            # everything, both sides, 3 runs per cell
bench/scoreboard/run.sh --rows A1,A4 --runs 3 --side both
bench/scoreboard/run.sh --rows A1 --runs 1 --side node --quick   # smoke check only
bench/scoreboard/run.sh --resume results/<timestamp>          # continue a stopped run: keeps its good runs, appends the rest
bench/scoreboard/facil/sysimage/build.sh           # sysimage for the *-sysimg rows (about 1 minute)
```

Output: `results/<timestamp>/table.md` (row | facil | node | ratio | target | verdict …),
`raw.jsonl` (one line per run, every measured field), `logs/` (server output). `results/` is not
committed; `RESULTS.md` keeps the latest full run.

- `rows.json` — one entry per row: plan id (`A*` = "Already ahead" table, numbers = work lists),
  client and parameters, Node opponent (`node:http`, `cluster W=N`, `uWebSockets.js`, `ws`,
  `node:https`), Facil server keys, metric, higher/lower is better, target, `exception` (the one-line reason for an
  approved exception: the row reads EXCEPTION instead of FAIL when under target), and the clean
  validation numbers it should reproduce.
  Rows with identical measurements (e.g. A10, A17 and 11 at 10,000 connections) share runs.
- `cluster_rows.json` — rows outside the release gate, for the "Several processes on one port" guide:
  `Facil.cluster` with N single-threaded workers (`procs` in the row's `facil` entry, started through
  `facil/cluster.jl`) and one Facil process with N reactor threads, each against Node `cluster` with N
  workers. The `tls-*` rows do the same for HTTPS: N reactor threads against `node:https` in a
  cluster of N (`WORKERS=N` in `node/https_server.js`). Run with
  `run.sh --rows-file bench/scoreboard/cluster_rows.json`; `--ports NODE,FACIL` moves the servers
  off 3510 and 3520.
- `node/` — Node servers; `package.json` + lockfile pin autocannon, uWebSockets.js, ws.
- `clients/` — `lat.c` (kqueue HTTP client: ramped connects, start barrier, open/closed loop,
  any response size), `wsbench.c`, `tlsload.c`, `conn_client.js` (connection-per-request,
  churn, slowloris, slow readers).
  On Linux the C clients build against `kq_compat.h`, the kqueue subset they use mapped onto epoll.
- `facil/server.jl` — the Facil side; `facil/README.md` lists what each row needs from it.

On Linux, the `Scoreboard (Linux)` GitHub Actions workflow (`.github/workflows/Scoreboard.yml`, run by
hand) runs the rows it is given on `ubuntu-latest` and uploads `results/` as an artifact. A shared runner
is noisy and has 4 cores, so read its ratios as indications, not as the scoreboard.

Rules the driver enforces: servers it starts get their own process group and are the only
processes it kills; a run is refused unless the port's listener is that server (or its cluster
workers); every cell is probed for the right status and body first; idle CPU is checked before
each run (`--idle-min`, default 90%) and a run below it marks the row NOISY instead of PASS;
client CPU is recorded and a client at 90% of its cores is flagged. Every Facil server starts with
`JULIA_NUM_GC_THREADS=4` (override with `--facil-env KEY=VAL`); the table header records the Facil env. Ports 3510 (Node) and
3520 (Facil). Run it alone on a quiet machine.

A row's `facil` entry can carry `julia_args`, Julia command-line flags for that row's server. The four
rows with 100 KB of garbage per request (`21a-p99`, `21a-p999`, `21b`, `21b-p99`) run with
`--heap-target-increment=64M` (Julia 1.13), the setting the [performance guide](../../docs/src/guide/performance.md)
gives for handlers that allocate large buffers; it makes the 10 KB row (`21c`) and row `32` worse, so
the other rows keep Julia's default. `--facil-julia-arg FLAG` adds a flag to every Facil server; the
table header records it.

Start-up rows come in three forms: `10`/`12`/`13` run the full `facil/server.jl` with plain `julia`, so the
first request compiles the handler for every endpoint; `12-json`/`13-json` serve only `/json`
(`routes=json`); `*-sysimg` also load Facil from the PackageCompiler sysimage. Row 26 (`wsbcast`) splits
its 10,000 subscribers over `procs` wsbench processes so the client never caps the number.

