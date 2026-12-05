# One worker of the cluster tests. usage: app.jl <port> [tls]
using Facil

const CERTS = joinpath(dirname(@__DIR__), "certs")
const TLS = length(ARGS) >= 2 && ARGS[2] == "tls" ?
            TLSConfig(joinpath(CERTS, "ec_cert.pem"), joinpath(CERTS, "ec_key.pem")) : nothing

serve("127.0.0.1", parse(Int, ARGS[1]); listener = Facil.inherited_listener(), tls = TLS, shutdown_grace = 5) do req
    path(uri(req)) == "/slow" && Facil.sleep(1.0)
    Response(StatusCodes.OK, string(Facil.worker_id(), ":", getpid()))
end
