# mode: process
# env: TLS_CERT=@repo/test/certs/rsa_cert.pem TLS_KEY=@repo/test/certs/rsa_key.pem
url = "https://127.0.0.1:$(ex.port)/"
@test curl("-k", "--http2", url) == "you spoke HTTP/2.0\n"
@test curl("-k", "--http1.1", url) == "you spoke HTTP/1.1\n"
# both TCP protocols name the UDP port
@test occursin("h3=\":$(ex.port)\"; ma=86400", curl("-k", "-i", url))
# a UDP socket is bound on the same port number
@test !isempty(readchomp(ignorestatus(`lsof -nP -t -iUDP:$(ex.port)`)))
# with a curl that speaks HTTP/3 (FACIL_H3_CURL), ask over QUIC as well
curl3 = get(ENV, "FACIL_H3_CURL", "")
if !isempty(curl3) && occursin("HTTP3", read(`$curl3 --version`, String))
    @test read(`$curl3 -sk --http3-only --max-time 10 $url`, String) == "you spoke HTTP/3.0\n"
end
