using Facil

const STARTED = time()

function app(req)
    p = path(uri(req))
    p == "/health" && return Response(StatusCodes.OK, "ok")
    p == "/" && return Response(StatusCodes.OK, "worker $(Facil.worker_id()), pid $(getpid()), up for $(round(Int, time() - STARTED)) s\n")
    Response(StatusCodes.NOT_FOUND, "not found\n")
end

# Compile the handler before this worker takes its first request.
app(Request(Methods.GET, "/health", ""))

# Under `Facil.cluster` the server shares the launcher's port with the other
# workers; started by hand, `inherited_listener()` is `nothing` and it binds
# 127.0.0.1:8080 itself.
serve(app, "127.0.0.1", 8080;
      listener = Facil.inherited_listener(),
      shutdown_grace = 10)     # seconds for requests in flight when the worker is told to stop
