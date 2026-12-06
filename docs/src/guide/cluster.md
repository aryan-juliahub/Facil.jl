# [Several processes on one port](@id cluster-guide)

This page shows how to run several Julia processes that serve one port
together, the counterpart of Node's `cluster` module: the worker program, the
launcher, what the launcher does when a worker dies or the service is
stopped, how to replace the workers without refusing a connection, and what
the workers do not share.

## When to use it

One Facil process already uses several cores: Julia threads run the handlers
and `reactors = N` adds event-loop threads
([Handlers and concurrency](handlers.md)). Start there. Several processes
are for what threads cannot give:

| Reason | What several processes change |
|---|---|
| Garbage collection | Each process has its own heap. A collection pauses one worker, not the whole service. |
| A crash, or a handler that never returns | It takes one worker with it. The launcher starts another and the rest keep serving. |
| New code or configuration | The workers are replaced one at a time while the port stays open. |

The price: every worker is a complete Julia process, with its own memory
(about 380 MB resident each in the [measurements](@ref cluster-measurements) below) and its own compilation, and the workers share no state
([What the workers do not share](@ref cluster-not-shared)).

Facil never forks a Julia process. The launcher opens the listening socket
and starts each worker as a fresh `julia` process that adopts it.

## The worker program

A worker is an ordinary server program with one more keyword:

```@eval
Main.example("cluster_app.jl")
```

[`Facil.inherited_listener`](@ref)`()` is the launcher's listening socket.
When the program is started by hand it returns `nothing`, and `serve` binds
the address written in the call, so the same file runs both ways. Under the
launcher the address in the call is ignored: the launcher decides it.

[`Facil.worker_id`](@ref)`()` is the worker's number, `1` to `workers`
(`0` outside a launcher); a replacement takes over the number of the worker
it replaces.

## The launcher

```@eval
Main.example("manual/cluster_launcher.jl")
```

```sh
$ julia --project=. launcher.jl
Facil: cluster :8080: 4 workers serving on 0.0.0.0:8080 (listener :inherit, pids 4121, 4122, 4123, 4124)
$ curl http://127.0.0.1:8080/
worker 3, pid 4123, up for 12 s
```

For a quick start the launcher fits on a command line:

```sh
julia --project=. -e 'using Facil; Facil.cluster("cluster_app.jl", "0.0.0.0", 8080; workers = 4)'
```

[`Facil.cluster`](@ref) binds the address, starts the workers with
`julia --startup-file=no --project=<the launcher's project> --threads=2 cluster_app.jl`,
returns from start-up once every worker serves, and then blocks. The launcher
handles no request itself. Its keywords:

| Keyword | Default | |
|---|---|---|
| `workers` | half the CPU threads | worker processes |
| `threads` | `2` | Julia threads per worker; with `1` every handler runs inline |
| `julia_args`, `args` | none | more arguments for `julia`, and for the program (`ARGS`) |
| `project` | the launcher's | the workers' project |
| `listener` | `:inherit` | how the port is shared; see [How the port is shared](@ref cluster-sharing) |
| `restart` | `true` | replace a worker that ends |
| `stop_timeout` | `15` | seconds a worker gets to exit after SIGTERM; keep it above the workers' `shutdown_grace` |
| `ready_timeout` | `120` | seconds a worker gets to start serving |
| `verbose` | `false` | log workers starting, ending and being replaced |

A first argument that is a `Cmd` is the whole worker command, for another
`julia` binary, a system image, or extra environment:

```julia
Facil.cluster(addenv(`julia -t 4 app.jl`, "MODE" => "prod"), "0.0.0.0", 8080; workers = 4)
```

Give the workers few threads. `workers × threads`, plus one reactor thread
per worker, is what competes for the cores.

## What the launcher does

| Event | What happens |
|---|---|
| A worker ends (crash, `exit`, killed) | The launcher starts a replacement with the same worker number. Connections that worker had open are lost; connections waiting to be accepted are not, the other workers take them. A worker that keeps ending within 5 seconds of its start is restarted after a pause that doubles up to 5 seconds. |
| SIGTERM to the launcher (`kill`, `systemctl stop`), Ctrl-C | The launcher closes its copy of the listening socket and sends every worker SIGTERM. Each worker drains as [`serve`](@ref) does: it stops accepting, lets requests in progress finish for up to its `shutdown_grace`, and exits. The launcher waits for them, kills what is left after `stop_timeout`, and exits with status 143. |
| SIGHUP to the launcher | The workers are replaced one at a time: [Replacing the workers](@ref cluster-rolling). The launcher keeps running, also when the signal comes from a terminal that was closed. |
| The launcher is killed (SIGKILL, out of memory) | It can stop nothing. Each worker checks once a second that its launcher is still there; when it is not, the worker drains and exits, so no worker is left behind holding the port. Start the launcher again. |

Stop the service by signalling the launcher, not the workers: a worker that
gets SIGTERM by itself drains and exits, and the launcher replaces it.

The workers' own shutdown is the one [Shutdown and signals](shutdown.md)
describes, with the same difference between Julia versions: on Julia 1.10 and
1.11 a handler waiting on I/O when SIGTERM arrives does not finish.

## [Replacing the workers](@id cluster-rolling)

`kill -HUP <launcher pid>` (or [`Facil.restart!`](@ref) on a
[`Facil.Cluster`](@ref)) replaces every worker with a fresh process, one
worker number at a time:

1. Start the new worker and wait until it serves.
2. Send the old worker SIGTERM. It stops accepting, answers the requests it
   has, closes its keep-alive connections as they go idle, and exits.
3. Go on to the next worker.

The port never closes and at least `workers` processes serve throughout.
The new workers run the program as it is on disk now, so this is how to
deploy new code. A new worker that does not serve within `ready_timeout`
stops the restart: it is stopped, and the old workers that were not yet
replaced keep serving.

Measured on macOS with Julia 1.13: four workers replaced while 32 keep-alive
connections sent requests as fast as they could for 12 seconds. 1,628,391
requests were answered and none failed; the restart took about 4.5 seconds,
a little over one worker start-up per worker.

On Julia 1.10 an old worker can drop the request it is answering when it is
told to stop, and on 1.10 and 1.11 one whose handler is waiting on I/O does,
as [Shutdown and signals](shutdown.md) explains for any server on those
versions. A Linux CI run on Julia 1.10 lost one request
of 589,597 this way during a rolling restart; the runs on Julia 1.13 lost
none.

The launcher itself is not replaced. Restart the launcher to change the
address, the number of workers, or Facil itself.

## [How the port is shared](@id cluster-sharing)

| | `listener = :inherit` (default) | `listener = :reuse_port` |
|---|---|---|
| Who binds the port | the launcher, once; every worker adopts that socket | every worker, each with its own socket and `SO_REUSEPORT` |
| Queue of connections not yet accepted | one, held by the launcher for as long as it lives | one per worker |
| A worker ends | nothing waiting is lost: the other workers accept it | connections waiting in that worker's queue are reset |
| Rolling restart | no connection lost | connections waiting in an old worker's queue when it closes are reset |
| Which worker gets a new connection | whichever worker's event loop takes it first; uneven, and a busy worker takes fewer | Linux: the kernel picks by a hash of the client's address and port, evenly. macOS: one worker gets everything |

Measured on macOS with four workers and 16 clients that open a new
connection for every request, for 3 seconds:

| | Requests answered by each worker |
|---|---|
| `:inherit` | 544, 1,249, 3,358 and 9,557 |
| `:reuse_port` | 14,842 by one worker, none by the other three |

And with one of four workers killed (`kill -9`) while 32 keep-alive
connections were sending requests, on the shared socket: 876,909 requests
answered, 4 failed, all 4 on connections the killed worker held.

On Linux the same test ran in CI (GitHub's x86-64 runner, 4 cores, 32
clients): the shared socket gave the four workers 14,307, 3,202, 986 and 942
requests, and `:reuse_port` 3,281, 3,181, 3,176 and 3,152. That is the only
Linux evidence; no throughput was measured there.

Use the default unless you have measured `:reuse_port` to be faster for
your load on Linux and can accept resets during restarts.

With the shared socket nothing spreads the connections: the kernel wakes
every worker for a new connection and the first to call `accept` gets it. Under load that favours workers that are waiting for work
over workers that are busy, which is the direction you want, but an idle
service may see one worker answer most requests. Long-lived connections
(WebSockets, event streams, keep-alive clients) stay on the worker that
accepted them.

## [What the workers do not share](@id cluster-not-shared)

Workers are separate processes. Everything a program keeps in memory exists
once per worker, and a client's next connection may reach another worker.

| Feature | Across workers |
|---|---|
| [`publish`](@ref) / [`subscribe`](@ref) | **Not shared.** A message reaches the subscribers of the worker that published it, and nobody else. |
| WebSocket broadcast (`subscribe(ws, channel)` then `publish`) | **Not shared.** A chat room built this way has one room per worker: clients on different workers do not see each other's messages. |
| Sessions in a [`MemoryStore`](@ref) | **Not shared.** A session created by one worker is unknown to the others, so a login appears to come and go. Cookie sessions (the default of [`sessions`](@ref)) work, with the same `secret` in every worker; so does a [`SessionStore`](@ref) of your own on a database. |
| Globals, caches, counters, rate limits kept in memory | One copy per worker. A limit of 100 requests a minute becomes up to `workers × 100`. |
| [`every`](@ref) and other timers | Run in every worker: a job scheduled this way runs `workers` times. Run it in one worker (`Facil.worker_id() == 1`) or outside the cluster. |
| [`reload!`](@ref) of a TLS certificate | Affects the worker that calls it. Replace the workers instead (SIGHUP), so each reads the new files. |
| [`Facil.connections`](@ref), [`Facil.http2_stats`](@ref) and the other counters | Count one worker. |
| Files, databases, anything outside the process | Shared as between any two programs; coordinate through them. |

Nothing in Facil carries messages between workers. To broadcast across
workers, connect each worker to a broker of your own (Redis, PostgreSQL
`LISTEN`/`NOTIFY`, NATS) and call `publish` in every worker from the broker's
subscription. facil.io's Redis engine is not wrapped. If your service is
mostly WebSocket fan-out or in-memory state, one process with more threads
is the simpler design.

## HTTPS and HTTP/2

A worker passes `tls = TLSConfig(...)` as any server does; the listening
socket carries no protocol. HTTPS, HTTP/2 by ALPN, and HTTP/2 over plain
connections work under the launcher exactly as in one process, and each
worker does its own TLS handshakes. Every worker reads the certificate files
itself, so they must be readable by the workers' user.

## Under a process manager

Run the launcher as the service. For systemd, the unit in
[Deployment](@ref deployment-guide) works with the launcher as `ExecStart`,
plus:

```ini
ExecReload=/bin/kill -HUP $MAINPID
KillMode=mixed
TimeoutStopSec=30
SuccessExitStatus=143
```

`KillMode=mixed` sends SIGTERM to the launcher only, which forwards it, and
SIGKILL to whatever is left after `TimeoutStopSec`. `systemctl reload` then
replaces the workers. In a container, make the launcher the entry point
(exec form), so that it is PID 1 and receives the stop signal.

## Without the launcher

The pieces are public, for a launcher of your own or for socket activation:

| | |
|---|---|
| [`Facil.open_listener`](@ref)`(host, port)` | bind and listen without serving |
| [`Facil.Listener`](@ref)`(fd)` | a listening socket this process was given, by descriptor number |
| `serve(app; listener = l)`, `serve!(app, l)` | serve on it |
| [`Facil.cluster!`](@ref) | the launcher as an object: `restart!`, `worker_pids`, `close`, `wait` |

With systemd socket activation (`ListenStream=8080` in a `.socket` unit)
systemd holds the listening socket and passes it as descriptor 3:

```julia
serve(app; listener = Facil.Listener(3))
```

Several such services on one socket (`Accept=no`, templated instances) share
the port the same way the launcher's workers do. This path was not run under
systemd; `Facil.Listener` on a descriptor is covered by the test suite.

Do not hand a worker the socket as its standard input. Julia changes the
blocking mode of its standard streams, and that mode belongs to the socket,
not to the descriptor: every process serving the socket would then block in
`accept`. `Facil.Listener(0)` is refused for that reason.

## [Measurements](@id cluster-measurements)

Measured with the scoreboard harness (`bench/scoreboard`, rows in
`cluster_rows.json`), three runs per cell, on one machine: macOS arm64, 15
cores, Julia 1.13.0, Node v22.23.2. The load generator runs on the same
machine: 400 keep-alive connections from 4 client processes, 10 seconds.
Each cell is the median requests per second, with the lowest and highest
run, and the peak resident memory of the whole server (for Facil's
processes that includes the launcher).

- **N Facil processes**: `Facil.cluster` with N workers, each `julia -t 1`
  with an inline handler.
- **One Facil process**: `julia -t N`, `reactors = N`, inline handler.
- **Node**: `node:cluster` with N workers.

A handler that computes (FNV-1a over 48 KB per request):

| N | N Facil processes | One Facil process, N reactor threads | Node `cluster`, N workers |
|---|---|---|---|
| 2 | 36,681 (36,361–37,557), 1,074 MB | 36,837 (36,813–36,862), 381 MB | 35,889 (35,660–35,942), 196 MB |
| 4 | 67,645 (67,589–67,769), 1,854 MB | 67,967 (67,949–67,990), 383 MB | 62,836 (62,723–62,887), 339 MB |
| 8 | 135,266 (135,154–135,358), 3,431 MB | 125,111 (124,809–125,344), 387 MB | 119,277 (117,968–121,796), 562 MB |

A tiny reply (150 bytes of JSON):

| N | N Facil processes | One Facil process, N reactor threads | Node `cluster`, N workers |
|---|---|---|---|
| 2 | 241,163 (240,672–241,399), 1,076 MB | 255,030 (254,060–256,738), 382 MB | 237,663 (231,724–244,042), 226 MB |
| 4 | 190,854 (188,436–191,390), 1,854 MB | 185,678 (185,049–185,680), 384 MB | 177,717 (177,093–177,725), 382 MB |
| 8 | 179,416 (179,361–182,201), 3,429 MB | 169,407 (169,351–169,961), 387 MB | 167,377 (167,166–167,407), 606 MB |

What the numbers say:

- **Processes and threads scale alike for CPU work.** At 2 and 4 the two
  Facil columns are within 1 %; at 8 the processes are 8 % ahead of the
  threads. Both stay ahead of Node's cluster (1.02× to 1.13×).
- **Processes cost memory.** About 380 MB per Julia process, against the
  same 380 MB for one process whatever its thread count: 3.4 GB for eight
  workers. A Node worker is about 70 MB.
- **The tiny reply does not scale on this machine**, for any of the three:
  the load generator and the kernel's loopback are the limit, and more
  server processes take cores from the client. Read those rows as "no
  server is the bottleneck", not as a scaling curve.
- No run had a failed request.

So processes are not a faster way to use the cores than threads; they are a
way to get separate heaps, isolation and rolling restarts, at about 380 MB a
worker. These are numbers from one macOS machine. Linux was not measured.

## Limits

- **Memory and start-up.** Every worker loads Julia, Facil and your code and
  compiles what it runs. A rolling restart takes about one worker start-up
  per worker. [Deployment](@ref deployment-startup) shows how to cut the
  start-up time; the same system image serves every worker
  (pass `--sysimage=app.so` in `julia_args`).
- **No sticky sessions.** Nothing routes a client to the worker it used
  before.
- **No state is shared**, as listed above.
- **Linux and macOS.** Measured and tested on macOS; on Linux the test suite
  runs in CI, and the numbers on this page were not measured there.
- **Port `0`** works with the shared socket (`port(cluster)` tells which
  port was picked) and not with `listener = :reuse_port`.
