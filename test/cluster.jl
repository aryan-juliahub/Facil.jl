# Several worker processes on one port: adopted listeners, the launcher, a
# killed worker, SIGTERM, SIGHUP and a killed launcher. Ports 3840-3859.

module ClusterTests

using Test, Facil

const PORTS = 3840:3859
const DIR = joinpath(@__DIR__, "cluster")
const APP = joinpath(DIR, "app.jl")
const CERT = joinpath(@__DIR__, "certs", "ec_cert.pem")

listening(p) = !isempty(readchomp(ignorestatus(`lsof -nP -t -iTCP:$p -sTCP:LISTEN`)))
function free_port()
    i = findfirst(!listening, PORTS)
    i === nothing ? error("no free port in $PORTS") : PORTS[i]
end
alive(pid) = ccall(:kill, Cint, (Cint, Cint), pid, 0) == 0
all_gone(pids; within = 15) = timedwait(() -> !any(alive, pids), within; pollint = 0.05) === :ok
curl(args...) = readchomp(`curl -s --max-time 10 $(collect(args))`)

struct Report
    ok::Dict{Int,Int}
    failed::Vector{Tuple{Int,String}}
end
answered(r::Report) = sum(values(r.ok); init = 0)

function Report(text::AbstractString)
    r = Report(Dict{Int,Int}(), Tuple{Int,String}[])
    for line in eachline(IOBuffer(text))
        kind, pid, rest = split(line, ' '; limit = 3)
        kind == "ok" ? (r.ok[parse(Int, pid)] = parse(Int, rest)) : push!(r.failed, (something(tryparse(Int, pid), 0), rest))
    end
    r
end

# Starts the load, runs `during()` while it is under way, returns the client's report.
function load(during::Function, port, conns, secs, mode = "keep", path = "/")
    out = Pipe()
    proc = run(pipeline(`node $(joinpath(DIR, "client.mjs")) $port $conns $secs $mode $path`; stdout = out, stderr = devnull); wait = false)
    close(out.in)
    reader = @async read(out, String)
    during()
    wait(proc)
    Report(fetch(reader))
end
load(port::Integer, conns, secs, mode = "keep", path = "/") = load(() -> nothing, port, conns, secs, mode, path)

# The blocking launcher in its own process; `lines` collects its stderr.
function start_launcher(port, workers)
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) $(joinpath(DIR, "launcher.jl")) $port $workers`
    err = Pipe()
    proc = run(pipeline(ignorestatus(cmd); stdin = devnull, stdout = devnull, stderr = err); wait = false)
    close(err.in)
    lines = String[]
    @async for l in eachline(err)
        push!(lines, l)
    end
    up = timedwait(() -> any(l -> occursin("workers serving", l), lines) || process_exited(proc), 180.0; pollint = 0.05)
    (up === :ok && process_running(proc)) || error("launcher did not start:\n" * join(lines, "\n"))
    proc, lines
end
children(proc) = parse.(Int, split(readchomp(ignorestatus(`pgrep -P $(getpid(proc))`))))

@testset "cluster" begin
    @testset "a server adopts a listener" begin
        l = Facil.open_listener("127.0.0.1", 0)
        @test isopen(l) && 1024 <= port(l) <= 65535
        @test sprint(show, l) == "Facil.Listener(\"127.0.0.1\", $(port(l)), fd $(l.fd))"
        @test run(ignorestatus(`curl -s --max-time 0.3 -o /dev/null http://127.0.0.1:$(port(l))/`)).exitcode == 28
        server = serve!(req -> "adopted", "127.0.0.1", 1; listener = l)
        @test port(server) == port(l) && !isopen(l)
        @test curl("http://127.0.0.1:$(port(l))/") == "adopted"
        @test curl("--http2-prior-knowledge", "http://127.0.0.1:$(port(l))/", "-w", " %{http_version}") == "adopted 2"
        @test_throws ArgumentError serve!(req -> "again", l)
        close(server); wait(server)
        @test !listening(port(l))

        byfd = Facil.Listener(Facil.open_listener("127.0.0.1", 0).fd)
        server = serve!(req -> "by descriptor", byfd)
        @test curl("http://127.0.0.1:$(port(byfd))/") == "by descriptor"
        close(server); wait(server)

        unused = Facil.open_listener("127.0.0.1", 0)
        close(unused)
        @test !isopen(unused) && !listening(port(unused))
        @test_throws ArgumentError serve!(req -> "closed", unused)

        @test_throws ArgumentError Facil.Listener(0)
        @test_throws ArgumentError Facil.Listener(1)
        @test_throws ArgumentError Facil.Listener(9999)
        @test_throws ArgumentError serve!(req -> "x"; listener = 3)
        @test_throws ArgumentError Facil.open_listener("127.0.0.1", 70000)
        taken = Facil.open_listener("127.0.0.1", 0)
        @test_throws SystemError Facil.open_listener("127.0.0.1", port(taken))
        close(taken)
        @test Facil.inherited_listener() === nothing
        @test Facil.worker_id() == 0
    end

    @testset "launcher arguments" begin
        @test_throws ArgumentError Facil.cluster!(APP, "127.0.0.1", 3840; workers = 0)
        @test_throws ArgumentError Facil.cluster!(APP, "127.0.0.1", 3840; listener = :fork)
        @test_throws ArgumentError Facil.cluster!(APP, "127.0.0.1", 0; listener = :reuse_port)
        @test_throws ArgumentError Facil.cluster!(joinpath(DIR, "missing.jl"), "127.0.0.1", 3840)
        p = free_port()
        @test_throws ErrorException Facil.cluster!(`$(Base.julia_cmd()) --startup-file=no -e "exit(3)"`, "127.0.0.1", p; workers = 2)
        @test !listening(p)
    end

    @testset "four workers, one killed under load" begin
        p = free_port()
        c = Facil.cluster!(APP, "127.0.0.1", p; workers = 4, args = `$p`)
        pids = Facil.worker_pids(c)
        try
            @test port(c) == p && isopen(c) && length(unique(pids)) == 4 && all(alive, pids)
            @test sprint(show, c) == "Facil.Cluster(\"127.0.0.1\", $p, 4 workers, open)"
            fresh = load(p, 32, 3, "fresh")
            @info "cluster: fresh connections per worker" fresh.ok
            @test isempty(fresh.failed)
            @test answered(fresh) > 500
            @test Set(keys(fresh.ok)) == Set(pids)

            victim = pids[2]
            report = load(p, 32, 6) do
                sleep(2)
                run(`kill -9 $victim`)
            end
            others = filter(f -> f[1] != victim, report.failed)
            @info "cluster: one worker killed under load" answered = answered(report) lost_with_the_victim = length(report.failed) - length(others) others
            @test isempty(others)
            @test answered(report) > 1000
            @test timedwait(() -> Facil.worker_pids(c)[2] != victim, 30.0) === :ok
            now = Facil.worker_pids(c)
            @test now[[1, 3, 4]] == pids[[1, 3, 4]] && !alive(victim)
            @test timedwait(() -> haskey(load(p, 16, 1, "fresh").ok, now[2]), 60.0; pollint = 0.01) === :ok

            before = Facil.worker_pids(c)
            rolling = load(p, 32, 12) do
                sleep(1)
                Facil.restart!(c)
            end
            after = Facil.worker_pids(c)
            @info "cluster: rolling restart under load" answered = answered(rolling) failed = rolling.failed
            # On Julia 1.10 a worker told to stop does not always finish the request it has.
            @test VERSION >= v"1.11" ? isempty(rolling.failed) : (length(rolling.failed) <= 32 && all(f -> f[1] in before, rolling.failed))
            @test isempty(intersect(before, after)) && all(alive, after) && all_gone(before)
            pids = vcat(pids, now, after)
        finally
            close(c)
        end
        @test !isopen(c) && all_gone(pids; within = 1) && !listening(p)
    end

    @testset "HTTPS and HTTP/2 workers" begin
        p = free_port()
        c = Facil.cluster!(APP, "127.0.0.1", p; workers = 2, args = `$p tls`)
        pids = Facil.worker_pids(c)
        try
            seen = Set{Int}()
            for version in ("--http1.1", "--http2"), _ in 1:40
                id, pid, v = split(curl(version, "--cacert", CERT, "https://127.0.0.1:$p/", "-w", ":%{http_version}"), ':')
                @test v == (version == "--http2" ? "2" : "1.1")
                push!(seen, parse(Int, pid))
            end
            @test issubset(seen, Set(pids)) && !isempty(seen)
        finally
            close(c)
        end
        @test all_gone(pids; within = 1) && !listening(p)
    end

    @testset "reuse_port workers" begin
        p = free_port()
        c = Facil.cluster!(APP, "127.0.0.1", p; workers = 4, args = `$p`, listener = :reuse_port)
        pids = Facil.worker_pids(c)
        try
            report = load(p, 16, 3, "fresh")
            @info "cluster: fresh connections per worker with SO_REUSEPORT" report.ok
            @test isempty(report.failed) && answered(report) > 500
            @test issubset(Set(keys(report.ok)), Set(pids))
            Sys.islinux() && @test length(report.ok) == 4
        finally
            close(c)
        end
        @test all_gone(pids; within = 1) && !listening(p)
    end

    @testset "SIGTERM drains every worker" begin
        p = free_port()
        launcher, lines = start_launcher(p, 4)
        pids = children(launcher)
        @test length(pids) == 4
        slow = load(p, 16, 1, "fresh", "/slow") do
            sleep(0.5)
            kill(launcher, Base.SIGTERM)
        end
        @test timedwait(() -> process_exited(launcher), 30.0) === :ok
        @test launcher.termsignal == Base.SIGTERM || launcher.exitcode == 143
        # On Julia 1.10 the exit-time drain does not always let a request finish.
        VERSION >= v"1.11" && @test answered(slow) == 16 && isempty(slow.failed)
        @test all_gone(pids; within = 1) && !listening(p)
    end

    @testset "SIGHUP replaces the workers" begin
        p = free_port()
        launcher, lines = start_launcher(p, 2)
        before = children(launcher)
        report = load(p, 16, 8) do
            sleep(1)
            run(`kill -HUP $(getpid(launcher))`)
        end
        @test VERSION >= v"1.11" ? isempty(report.failed) : (length(report.failed) <= 16 && all(f -> f[1] in before, report.failed))
        @test timedwait(() -> length(children(launcher)) == 2 && isempty(intersect(children(launcher), before)), 60.0) === :ok
        after = children(launcher)
        @test all_gone(before)
        @test issubset(Set(keys(load(p, 8, 1, "fresh").ok)), Set(after))

        # A killed launcher cannot stop its workers; they notice and leave.
        kill(launcher, Base.SIGKILL)
        wait(launcher)
        @test all_gone(after; within = 30)
        @test timedwait(() -> !listening(p), 10.0) === :ok
    end
end

end
