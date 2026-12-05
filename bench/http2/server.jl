# Facil over HTTP/2 (and HTTP/1.1). usage: julia -t N server.jl <port> <inline: true|false>
using Facil

const TINY = "Hello, World!"
const BIG = "x"^(100 * 1024)
const TEXT = [header.CONTENT_TYPE => "text/plain"]

app(req) = Response(StatusCodes.OK, path(uri(req)) == "/100k" ? BIG : TINY; headers = TEXT)

serve!(app, "127.0.0.1", parse(Int, ARGS[1]); inline = parse(Bool, ARGS[2]), http2_max_concurrent_streams = 1000)
println("ready")
wait(Condition())
