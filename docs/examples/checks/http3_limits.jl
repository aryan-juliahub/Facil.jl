# mode: process
# env: TLS_CERT=@repo/test/certs/rsa_cert.pem TLS_KEY=@repo/test/certs/rsa_key.pem
url = "https://127.0.0.1:$(ex.port)/"
@test curl("-k", url) == "ok"
@test occursin("h3=\":$(ex.port)\"; ma=3600", curl("-k", "-i", url))
curl3 = get(ENV, "FACIL_H3_CURL", "")
if !isempty(curl3) && occursin("HTTP3", read(`$curl3 --version`, String))
    @test read(`$curl3 -sk --http3-only --max-time 10 $url`, String) == "ok"
end
