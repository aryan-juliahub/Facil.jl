# Facil side of the rows with `procs`: N worker processes of server.jl on one port.
#   julia --project=bench/scoreboard/facil cluster.jl <port> <procs> <threads> [julia flag | key=value ...]
using Facil

const FLAGS = filter(startswith("-"), ARGS[4:end])
const KEYS = filter(!startswith("-"), ARGS[4:end])
cluster = Facil.cluster!(joinpath(@__DIR__, "server.jl"), "127.0.0.1", parse(Int, ARGS[1]);
    workers = parse(Int, ARGS[2]), threads = ARGS[3], julia_args = Cmd(FLAGS), args = Cmd([ARGS[1]; KEYS]))
println("READY pid=$(getpid()) workers=$(ARGS[2])")
flush(stdout)
wait(cluster)
