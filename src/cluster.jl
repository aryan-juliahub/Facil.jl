# Several Julia processes on one port: the launcher (`cluster`) and what a
# worker reads from it (`inherited_listener`).

import Sockets

const ENV_SOCKET = "FACIL_CLUSTER_SOCKET"
const ENV_MODE = "FACIL_CLUSTER_LISTENER"
const ENV_HOST = "FACIL_CLUSTER_HOST"
const ENV_PORT = "FACIL_CLUSTER_PORT"
const ENV_WORKER = "FACIL_CLUSTER_WORKER"
const SIGHUP, SIGKILL, SIGTERM = 1, 9, 15

# ---- in a worker

const INHERITED = Ref{Union{Nothing,Listener}}(nothing)
const INHERITED_LOCK = ReentrantLock()
const PARENT_WATCH = Ref{Any}(nothing)

"""
    Facil.worker_id() -> Int

The number of this process among the workers of a [`Facil.cluster`](@ref)
launcher, from `1` to `workers`, or `0` in a process no launcher started. A
worker that replaces one that died takes over its number.
"""
worker_id() = something(tryparse(Int, get(ENV, ENV_WORKER, "0")), 0)

"""
    Facil.inherited_listener() -> Union{Facil.Listener,Nothing}

The listening socket the [`Facil.cluster`](@ref) launcher holds for this
process, or `nothing` in a process no launcher started.

Pass it to [`serve`](@ref) or [`serve!`](@ref) as `listener`, so that one
program runs both ways:

```julia
serve(app, "127.0.0.1", 8080; listener = Facil.inherited_listener())
```

Under the launcher the server shares the launcher's port with the other
workers, and `host` and `port` are ignored. Started by hand, `listener` is
`nothing` and the server binds `host` and `port`.

Every call in one process returns the same [`Facil.Listener`](@ref), which
serves one server. The first call also starts a watch on the launcher: when
the launcher is gone without having stopped this worker (it was killed), the
worker closes its servers, giving requests in progress `shutdown_grace`, and
exits, so no worker is left behind holding the port.

# Throws
- `SystemError`: the launcher did not hand the socket over within 10 seconds.
"""
function inherited_listener()
    path = get(ENV, ENV_SOCKET, "")
    isempty(path) && return nothing
    lock(INHERITED_LOCK) do
        INHERITED[] === nothing || return INHERITED[]
        l = if get(ENV, ENV_MODE, "inherit") == "reuse_port"
            open_listener(get(ENV, ENV_HOST, "127.0.0.1"), parse(Int, get(ENV, ENV_PORT, "8080")); reuse_port = true, ready = path)
        else
            fd = @ccall LIBFJL.fjl_fd_request(path::Cstring, "listener $(getpid())\n"::Cstring, 1::Cint, 10_000::Cint)::Cint
            fd >= 0 || throw(SystemError("Facil: asking the cluster launcher for its listener", -fd))
            Listener(fd; ready = path)
        end
        watch_parent(ccall(:getppid, Cint, ()))
        INHERITED[] = l
    end
end

function watch_parent(parent::Integer)
    PARENT_WATCH[] = Base.Timer(1.0; interval = 1.0) do t
        ccall(:getppid, Cint, ()) == parent && return nothing
        close(t)
        log_line("worker $(worker_id()) (pid $(getpid())): the cluster launcher is gone; closing")
        servers = locked(() -> Server[s for s in values(LIVE) if isopen(s)], LIVE_LOCK)
        foreach(s -> close(s; grace = s.options.shutdown_grace), servers)
        foreach(wait, servers)
        exit(0)
    end
    nothing
end

# ---- the launcher

mutable struct ClusterWorker
    const id::Int
    const proc::Base.Process
    const pid::Int
    const started::Float64
    @atomic ready::Bool
end

"""
    Facil.Cluster

A running set of worker processes on one port, returned by
[`Facil.cluster!`](@ref).

| Call | Result |
|:--|:--|
| `port(cluster)` | the port the workers serve |
| [`Facil.worker_pids(cluster)`](@ref) | process ids of the current workers |
| [`Facil.restart!(cluster)`](@ref) | replace every worker, one at a time, without refusing a connection |
| `close(cluster)` | SIGTERM to every worker, wait for them to drain and exit |
| `wait(cluster)` | block until it is closed |
| `isopen(cluster)` | `true` until `close` is called |
"""
mutable struct Cluster
    const cmd::Cmd
    const host::String
    const port::Int
    const mode::Symbol
    const listener::Union{Nothing,Listener}
    const dir::String
    const socket::String
    const control::Sockets.PipeServer
    const workers::Vector{ClusterWorker}
    const all::Set{ClusterWorker}
    const failures::Vector{Int}
    const lock::ReentrantLock
    const restart_lock::ReentrantLock
    const restart::Bool
    const stop_timeout::Float64
    const ready_timeout::Float64
    const verbose::Bool
    const closed::Base.Event
    @atomic state::Int
    @atomic replaced::Int
end

HTTPTypes.port(c::Cluster) = c.port
Base.isopen(c::Cluster) = (@atomic c.state) == OPEN
Base.wait(c::Cluster) = wait(c.closed)
Base.show(io::IO, c::Cluster) =
    print(io, "Facil.Cluster(\"", c.host, "\", ", c.port, ", ", length(c.workers), " workers, ",
          ("open", "closing", "closed")[(@atomic c.state)+1], ")")

"""
    Facil.worker_pids(cluster::Facil.Cluster) -> Vector{Int}

The process ids of the current workers, by worker number.
"""
worker_pids(c::Cluster) = lock(() -> Int[w.pid for w in c.workers], c.lock)

const CLUSTERS = Set{Cluster}()
const CLUSTERS_LOCK = ReentrantLock()
const CLUSTER_HOOK = Threads.Atomic{Bool}(false)

cluster_note(c::Cluster, msg) = c.verbose && log_line(string("cluster :", c.port, ": ", msg))

function spawn_worker(c::Cluster, id::Int)
    cmd = addenv(c.cmd, ENV_SOCKET => c.socket, ENV_MODE => string(c.mode), ENV_HOST => c.host,
                 ENV_PORT => string(c.port), ENV_WORKER => string(id))
    proc = run(pipeline(cmd; stdin = devnull, stdout = stdout, stderr = stderr); wait = false)
    w = ClusterWorker(id, proc, getpid(proc), time(), false)
    push!(c.all, w)
    errormonitor(@async monitor_worker($c, $w))
    w
end

function monitor_worker(c::Cluster, w::ClusterWorker)
    wait(w.proc)
    delay = lock(c.lock) do
        delete!(c.all, w)
        (c.workers[w.id] === w && isopen(c)) || return -1.0
        cluster_note(c, "worker $(w.id) (pid $(w.pid)) ended with $(exit_text(w.proc))")
        c.restart || return -1.0
        c.failures[w.id] = time() - w.started < 5 ? c.failures[w.id] + 1 : 0
        c.failures[w.id] == 0 ? 0.0 : min(0.25 * 2.0^(c.failures[w.id] - 1), 5.0)
    end
    if delay < 0
        !c.restart && isopen(c) && isempty(lock(() -> copy(c.all), c.lock)) && close(c)
        return nothing
    end
    delay > 0 && Base.sleep(delay)
    lock(c.lock) do
        (c.workers[w.id] === w && isopen(c)) || return nothing
        n = c.workers[w.id] = spawn_worker(c, w.id)
        @atomic c.replaced += 1
        cluster_note(c, "worker $(w.id) replaced by pid $(n.pid)")
    end
    nothing
end

exit_text(p::Base.Process) = p.termsignal != 0 ? "signal $(p.termsignal)" : "exit code $(p.exitcode)"

function control_loop(c::Cluster)
    while true
        conn = try
            Sockets.accept(c.control)
        catch
            return nothing
        end
        @async try
            answer_worker($c, $conn)
        catch e
            callback_error("answering a cluster worker", e, catch_backtrace())
        finally
            close($conn)
        end
    end
end

function answer_worker(c::Cluster, conn)
    words = split(readline(conn))
    length(words) == 2 || return nothing
    pid = tryparse(Int, words[2])
    if words[1] == "listener" && c.listener !== nothing
        r = @ccall LIBFJL.fjl_fd_send(Base._fd(conn)::RawFD, c.listener.fd::Cint)::Cint
        r == 0 || log_line("cluster :$(c.port): handing the listener to pid $(words[2]) failed ($(Libc.strerror(-r)))")
    elseif words[1] == "ready"
        lock(c.lock) do
            for w in c.all
                w.pid == pid && @atomic w.ready = true
            end
        end
    end
    nothing
end

function wait_ready(c::Cluster, w::ClusterWorker)
    timedwait(() -> (@atomic w.ready) || process_exited(w.proc), c.ready_timeout; pollint = 0.02)
    @atomic w.ready
end

function stop_worker(c::Cluster, w::ClusterWorker)
    process_running(w.proc) && kill(w.proc, SIGTERM)
    timedwait(() -> process_exited(w.proc), c.stop_timeout; pollint = 0.02)
    process_running(w.proc) && kill(w.proc, SIGKILL)
    wait(w.proc)
    nothing
end

function control_socket()
    dir = mktempdir(; prefix = "facil-cluster-", cleanup = false)
    if sizeof(dir) > 80
        rm(dir; force = true, recursive = true)
        dir = mktempdir("/tmp"; prefix = "facil-cluster-", cleanup = false)
    end
    dir, joinpath(dir, "control")
end

"""
    Facil.cluster!(script, host = "127.0.0.1", port = 8080; kw...) -> Facil.Cluster
    Facil.cluster!(cmd::Cmd, host = "127.0.0.1", port = 8080; kw...) -> Facil.Cluster

Start worker processes that serve one port together, and return once every
worker serves. This is [`Facil.cluster`](@ref) without the blocking: for
tests, and for a launcher that does more than wait.

Takes the arguments and keywords of [`Facil.cluster`](@ref). The caller
closes the [`Facil.Cluster`](@ref); workers still running when the launcher
process exits are stopped then, the way `close` stops them.

# Throws
- `ArgumentError`: a keyword out of range.
- `SystemError`: the address could not be bound.
- `ErrorException`: a worker ended, or `ready_timeout` passed, before every
  worker served. The workers already started are stopped first.
"""
function cluster!(script::AbstractString, host::AbstractString = "127.0.0.1", port::Integer = 8080;
                  threads::Union{Integer,AbstractString} = 2, julia_args = ``, args = ``,
                  project::Union{Nothing,AbstractString} = Base.active_project(), kw...)
    isfile(script) || throw(ArgumentError("no such file: $script"))
    proj = project === nothing ? `` : `--project=$(isfile(project) ? dirname(project) : project)`
    cluster!(`$(Base.julia_cmd()) --startup-file=no $proj --threads=$threads $julia_args $script $args`, host, port; kw...)
end

function cluster!(cmd::Cmd, host::AbstractString = "127.0.0.1", port::Integer = 8080;
                  workers::Integer = max(1, Sys.CPU_THREADS ÷ 2), listener::Symbol = :inherit,
                  restart::Bool = true, stop_timeout::Real = 15, ready_timeout::Real = 120,
                  backlog::Integer = 0, verbose::Bool = false)
    workers >= 1 || throw(ArgumentError("workers must be at least 1"))
    listener in (:inherit, :reuse_port) || throw(ArgumentError("listener must be :inherit or :reuse_port, got :$listener"))
    stop_timeout >= 0 || throw(ArgumentError("stop_timeout must not be negative"))
    ready_timeout > 0 || throw(ArgumentError("ready_timeout must be above 0"))
    0 <= port <= 65535 || throw(ArgumentError("port must be in 0:65535"))
    (listener === :reuse_port && port == 0) && throw(ArgumentError("listener = :reuse_port needs a port; 0 would give every worker its own"))
    shared = listener === :inherit ? open_listener(host, port; backlog) : nothing
    dir, path = control_socket()
    c = try
        Cluster(cmd, String(host), shared === nothing ? Int(port) : shared.port, listener, shared, dir, path,
                Sockets.listen(path), Vector{ClusterWorker}(undef, workers), Set{ClusterWorker}(), zeros(Int, workers),
                ReentrantLock(), ReentrantLock(), restart, Float64(stop_timeout), Float64(ready_timeout), verbose,
                Base.Event(), OPEN, 0)
    catch
        shared === nothing || close(shared)
        rm(dir; force = true, recursive = true)
        rethrow()
    end
    lock(() -> push!(CLUSTERS, c), CLUSTERS_LOCK)
    Threads.atomic_xchg!(CLUSTER_HOOK, true) || atexit(stop_clusters_at_exit)
    errormonitor(@async control_loop($c))
    first = lock(c.lock) do
        ClusterWorker[c.workers[id] = spawn_worker(c, id) for id in 1:workers]
    end
    for w in first
        wait_ready(c, w) && continue
        why = process_exited(w.proc) ? "ended with $(exit_text(w.proc))" : "did not serve within $(ready_timeout) s"
        close(c)
        error("Facil.cluster: worker $(w.id) $why before it served. A worker must pass `listener = Facil.inherited_listener()` to serve or serve!.")
    end
    cluster_note(c, "$(workers) workers serving on $(c.host):$(c.port) (listener $(repr(listener)), pids $(join(worker_pids(c), ", ")))")
    c
end

"""
    Facil.restart!(cluster::Facil.Cluster) -> cluster

Replace every worker with a fresh process, one at a time: start the new
worker, wait until it serves, then send the old one SIGTERM so that it drains
(see [`serve`](@ref)) and exits. Use it to load new code or a new
configuration without refusing a connection. With the shared listener
(`listener = :inherit`) no connection is lost at all; see the
[several processes guide](@ref cluster-guide) for `:reuse_port`.

Blocks until the last old worker has exited. Sending SIGHUP to a
[`Facil.cluster`](@ref) launcher does the same.

# Throws
- `ErrorException`: a new worker did not serve within `ready_timeout`
  seconds. It is stopped, and the workers not yet replaced keep serving.
"""
function restart!(c::Cluster)
    lock(c.restart_lock) do
        for id in eachindex(c.workers)
            isopen(c) || break
            new = lock(() -> spawn_worker(c, id), c.lock)
            if !wait_ready(c, new)
                stop_worker(c, new)
                error("Facil.restart!: the new worker $id did not serve within $(c.ready_timeout) s; the old one keeps serving")
            end
            old = lock(c.lock) do
                o = c.workers[id]
                c.workers[id] = process_running(new.proc) ? new : spawn_worker(c, id)
                o
            end
            cluster_note(c, "worker $id: pid $(new.pid) serves, stopping pid $(old.pid)")
            stop_worker(c, old)
        end
    end
    c
end

"""
    close(cluster::Facil.Cluster)

Stop the workers and the launcher's listener: every worker gets SIGTERM,
which makes [`serve`](@ref) drain, and one still running after `stop_timeout`
seconds is killed. Returns once every worker process has exited.
"""
function Base.close(c::Cluster)
    _, ok = @atomicreplace c.state OPEN => CLOSING
    if ok
        ws = lock(() -> collect(c.all), c.lock)
        c.listener === nothing || close(c.listener)
        foreach(w -> process_running(w.proc) && kill(w.proc, SIGTERM), ws)
        timedwait(() -> all(w -> process_exited(w.proc), ws), c.stop_timeout; pollint = 0.02)
        foreach(w -> process_running(w.proc) && kill(w.proc, SIGKILL), ws)
        foreach(w -> wait(w.proc), ws)
        close(c.control)
        rm(c.dir; force = true, recursive = true)
        lock(() -> delete!(CLUSTERS, c), CLUSTERS_LOCK)
        @atomic c.state = CLOSED
        notify(c.closed)
    end
    wait(c.closed)
    nothing
end

# Runs when the launcher exits, also on the thread a signal interrupted: it
# must not yield, so it signals and reaps the workers with system calls.
function stop_clusters_at_exit()
    try
        clusters = trylock(CLUSTERS_LOCK) ? collect(CLUSTERS) : Cluster[]
        pids = Cint[]
        for c in clusters
            (@atomic c.state) == CLOSED && continue
            @atomic c.state = CLOSING
            c.listener === nothing || close(c.listener)
            for w in (trylock(c.lock) ? collect(c.all) : c.workers)
                process_running(w.proc) && push!(pids, w.pid)
            end
        end
        foreach(pid -> ccall(:kill, Cint, (Cint, Cint), pid, SIGTERM), pids)
        deadline = time() + maximum(c -> c.stop_timeout, clusters; init = 0.0)
        gone(pid) = ccall(:waitpid, Cint, (Cint, Ptr{Cint}, Cint), pid, C_NULL, 1) != 0
        while !isempty(pids) && time() < deadline
            filter!(!gone, pids)
            isempty(pids) || sleep_gcsafe(20)
        end
        for pid in pids
            ccall(:kill, Cint, (Cint, Cint), pid, SIGKILL)
            ccall(:waitpid, Cint, (Cint, Ptr{Cint}, Cint), pid, C_NULL, 0)
        end
        foreach(c -> rm(c.dir; force = true, recursive = true), clusters)
    catch e
        callback_error("stopping cluster workers at exit", e, catch_backtrace())
    end
    nothing
end

"""
    Facil.cluster(script, host = "127.0.0.1", port = 8080; kw...)
    Facil.cluster(cmd::Cmd, host = "127.0.0.1", port = 8080; kw...)

Run `workers` Julia processes that serve one port together, and block until
the launcher is stopped. The counterpart of Node's `cluster` module.

The launcher binds `host:port` and starts each worker as a fresh `julia`
process running `script` (nothing is forked). A worker serves the launcher's
socket by passing `listener = `[`Facil.inherited_listener()`](@ref
Facil.inherited_listener) to [`serve`](@ref):

```julia
# app.jl
using Facil
serve("127.0.0.1", 8080; listener = Facil.inherited_listener()) do req
    Response(StatusCodes.OK, "hello from worker \$(Facil.worker_id())")
end
```

```sh
julia -e 'using Facil; Facil.cluster("app.jl", "0.0.0.0", 8080; workers = 4)'
```

The launcher serves nothing itself. It
- starts a replacement when a worker ends, after a pause that grows to 5
  seconds for a worker that keeps ending within 5 seconds of its start;
- on SIGTERM (and Ctrl-C) sends every worker SIGTERM, so each drains as
  [`serve`](@ref) describes, waits for them and exits;
- on SIGHUP replaces the workers one at a time ([`Facil.restart!`](@ref)).
  SIGHUP therefore does not end the launcher, also when it comes from a
  terminal that was closed.

# Arguments
- `script`: path of the program each worker runs, as
  `julia --startup-file=no --project=<project> --threads=<threads> script`.
- `cmd`: the complete worker command instead, for another executable or
  environment (`addenv`). The keywords `threads`, `julia_args`, `args` and
  `project` do not apply.
- `host`, `port`: the address the launcher binds, as for [`serve!`](@ref).

# Keywords
- `workers::Integer = max(1, Sys.CPU_THREADS ÷ 2)`: worker processes.
- `threads = 2`: Julia threads of each worker (`--threads`). A worker with
  one thread runs every handler inline.
- `julia_args`: more arguments for `julia`, as a `Cmd` (one holding
  `--heap-size-hint=1G`, for example). None by default.
- `args`: arguments for `script` (its `ARGS`), as a `Cmd`. None by default.
- `project = Base.active_project()`: the workers' project; `nothing` passes none.
- `listener::Symbol = :inherit`: `:inherit` gives every worker the
  launcher's one listening socket. `:reuse_port` lets every worker bind the
  address itself with `SO_REUSEPORT` (Linux only in practice: macOS gives
  every connection to one worker). See the
  [several processes guide](@ref cluster-guide) for the difference.
- `restart::Bool = true`: replace a worker that ends. With `false` the
  launcher stops once every worker has ended.
- `stop_timeout::Real = 15`: seconds a worker gets to exit after SIGTERM
  before it is killed. Keep it above the workers' `shutdown_grace`.
- `ready_timeout::Real = 120`: seconds a worker gets to start serving, which
  includes loading and compiling its code.
- `backlog::Integer = 0`: queue length of the shared listening socket; `0`
  takes the system maximum.
- `verbose::Bool = false`: one line to stderr when the workers serve, when
  one ends and when it is replaced.

# Throws
What [`Facil.cluster!`](@ref) throws.

See the [several processes guide](@ref cluster-guide) for what the workers do
not share (sessions in memory, pub/sub, WebSocket broadcasts).
"""
function cluster(args...; kw...)
    c = cluster!(args...; kw...)
    @ccall LIBFJL.fjl_signal_count(SIGHUP::Cint)::Cint
    try
        while isopen(c)
            Base.sleep(0.2)
            (@ccall LIBFJL.fjl_signal_take()::Cint) > 0 || continue
            cluster_note(c, "SIGHUP: replacing the workers one at a time")
            try
                restart!(c)
            catch e
                log_line("cluster :$(c.port): rolling restart stopped: $(sprint(showerror, e))")
            end
        end
    catch e
        e isa InterruptException || rethrow()
    finally
        close(c)
    end
    nothing
end
