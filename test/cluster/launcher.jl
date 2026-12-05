# The blocking launcher, as a program. usage: launcher.jl <port> <workers>
using Facil

Facil.cluster(joinpath(@__DIR__, "app.jl"), "127.0.0.1", parse(Int, ARGS[1]);
              workers = parse(Int, ARGS[2]), args = `$(ARGS[1])`, verbose = true)
