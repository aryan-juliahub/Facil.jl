# Run by hand, the worker program is an ordinary server; test/cluster.jl runs it under the launcher.
@test http(ex, "GET", "/health").body == "ok"
@test startswith(http(ex, "GET", "/").body, "worker 0, pid ")
@test http(ex, "GET", "/nope").status == 404
