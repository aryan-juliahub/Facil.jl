@test http(ex, "GET", "/").body == "home\n"
@test http(ex, "GET", "/users").body == "ada\ngrace\n"
@test http(ex, "GET", "/users/").body == "ada\ngrace\n"
@test http(ex, "GET", "/users/1").body == "ada\n"
@test http(ex, "GET", "/users/1?verbose=1").body == "ada\n"
@test http(ex, "GET", "/users/9").status == 404
@test http(ex, "GET", "/users/x").status == 404
@test http(ex, "DELETE", "/users/2").status == 204
@test http(ex, "GET", "/users/2/posts/5").body == "post 5 of user 2\n"
@test http(ex, "GET", "/files/docs/caf%C3%A9.txt").body == "file docs/café.txt\n"
r = http(ex, "HEAD", "/users/1")
@test r.status == 200 && r.body == ""
r = http(ex, "PUT", "/users/2"; body = "x")
@test r.status == 405 && r.headers["allow"] == "DELETE, GET, HEAD, OPTIONS"
r = http(ex, "OPTIONS", "/users/2")
@test r.status == 204 && r.headers["allow"] == "DELETE, GET, HEAD, OPTIONS"
r = http(ex, "GET", "/nope")
@test r.status == 404 && r.body == "Not Found"
# The transcript in the guide.
@test curl(base_url(ex) * "/users/1") == "ada\n"
@test curl(base_url(ex) * "/users/2/posts/5") == "post 5 of user 2\n"
out = curl("-i", "-X", "PUT", base_url(ex) * "/users/2")
@test startswith(out, "HTTP/1.1 405 Method Not Allowed\r\n") && occursin("allow:DELETE, GET, HEAD, OPTIONS\r\n", out)
