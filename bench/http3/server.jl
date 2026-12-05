# Facil over HTTP/3, HTTP/2 and HTTPS/1.1 on one port number.
# usage: julia -t N server.jl <port> <inline: true|false> <cert.pem> <key.pem>
using Facil

const TINY = "Hello, World!"
const BIG = Vector{UInt8}("x"^(1 << 20))
const TEXT = [header.CONTENT_TYPE => "text/plain"]

# CPU seconds this process has used (user + system), from getrusage.
function cpu_seconds()
    ru = zeros(Int64, 18)
    ccall(:getrusage, Cint, (Cint, Ptr{Int64}), 0, ru)
    ru[1] + ru[3] + ((ru[2] & 0xffffffff) + (ru[4] & 0xffffffff)) / 1e6
end

function app(req)
    p = path(uri(req))
    p == "/1mb" && return Response(StatusCodes.OK, BIG)
    p == "/cpu" && return Response(StatusCodes.OK, string(cpu_seconds()))
    p == "/up" && return Response(StatusCodes.OK, string(sizeof(body(req))))
    Response(StatusCodes.OK, TINY; headers = TEXT)
end

serve!(app, "127.0.0.1", parse(Int, ARGS[1]); inline = parse(Bool, ARGS[2]),
       tls = TLSConfig(ARGS[3], ARGS[4]), http3 = true, alt_svc_max_age = 0,
       http3_max_concurrent_streams = 100, max_body_size = 64 << 20)
println("ready")
wait(Condition())
