# mode: process
r = http(ex, "GET", "/")
@test r.status == 200 && r.body == "public\n"
@test startswith(r.headers["server-timing"], "app;dur=")
@test !haskey(r.headers, "access-control-allow-origin")
@test http(ex, "GET", "/admin").status == 401
r = http(ex, "GET", "/admin"; headers = ["Authorization" => "Bearer secret"])
@test r.status == 200 && r.body == "admin area\n"
r = http(ex, "GET", "/"; headers = ["Origin" => "https://app.example"])
@test r.headers["access-control-allow-origin"] == "https://app.example" && r.headers["vary"] == "origin"
r = http(ex, "OPTIONS", "/admin"; headers = ["Origin" => "https://app.example", "Access-Control-Request-Method" => "GET",
                                             "Access-Control-Request-Headers" => "authorization"])
@test r.status == 204 && r.headers["access-control-allow-headers"] == "authorization"
@test http(ex, "GET", "/nope").status == 404
@test wait_until(() -> occursin(r"127\.0\.0\.1 GET /nope 404 [\d.]+ms", output(ex)))
@test occursin(r"127\.0\.0\.1 GET /admin 401 ", output(ex))
@test occursin(r"127\.0\.0\.1 OPTIONS /admin 204 ", output(ex))
# The transcript in the guide.
out = curl("-i", "-H", "Authorization: Bearer secret", base_url(ex) * "/admin")
@test startswith(out, "HTTP/1.1 200 OK\r\n") && occursin("server-timing:app;dur=", out) && endswith(out, "admin area\n")
