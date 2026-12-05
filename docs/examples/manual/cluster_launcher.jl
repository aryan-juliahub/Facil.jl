using Facil

# Four worker processes of cluster_app.jl on port 8080, each with two Julia
# threads. Blocks until the launcher gets SIGTERM; SIGHUP replaces the workers
# one at a time.
Facil.cluster(joinpath(@__DIR__, "cluster_app.jl"), "0.0.0.0", 8080;
              workers = 4, threads = 2, verbose = true)
