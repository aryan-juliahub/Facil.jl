jar = tempname()
base = base_url(ex)
form_token(html) = match(r"name=\"_csrf\" value=\"([\w-]{32})\"", html)[1]
try
    @test curl("-b", jar, "-c", jar, "$base/") == "not logged in\n"
    @test !isfile(jar) || !occursin("session", read(jar, String))
    token = form_token(curl("-b", jar, "-c", jar, "$base/login"))
    before = read(jar, String)
    @test occursin("#HttpOnly_127.0.0.1", before) && occursin("session", before)
    # No token, a wrong token, a wrong password.
    @test curl("-b", jar, "-o", "/dev/null", "-w", "%{http_code}", "-d", "user=ada&password=lovelace-1815", "$base/login") == "403"
    @test curl("-b", jar, "-o", "/dev/null", "-w", "%{http_code}", "-d", "user=ada&password=lovelace-1815&_csrf=" * "A"^32, "$base/login") == "403"
    @test curl("-b", jar, "-d", "user=ada&password=nope&_csrf=$token", "$base/login") == "wrong user or password\n"
    @test curl("-b", jar, "-d", "user=eve&password=&_csrf=$token", "$base/login") == "wrong user or password\n"
    @test curl("-b", jar, "$base/") == "not logged in\n"
    # Login: a redirect, and a new session id.
    @test curl("-b", jar, "-c", jar, "-o", "/dev/null", "-w", "%{http_code} %{redirect_url}", "-d", "user=ada&password=lovelace-1815&_csrf=$token", "$base/login") ==
          "303 $base/"
    after = read(jar, String)
    @test after != before
    @test curl("-b", jar, "$base/") == "hello ada\n"
    @test curl("$base/") == "not logged in\n"
    # The id from before the login no longer names a session.
    old = tempname()
    write(old, before)
    @test curl("-b", old, "$base/") == "not logged in\n"
    rm(old)
    # Logout needs the token too, and ends the session on the server.
    @test curl("-b", jar, "-o", "/dev/null", "-w", "%{http_code}", "-X", "POST", "$base/logout") == "403"
    @test curl("-b", jar, "$base/") == "hello ada\n"
    @test curl("-b", jar, "-c", jar, "-o", "/dev/null", "-w", "%{http_code}", "-X", "POST", "-H", "X-CSRF-Token: $token", "$base/logout") == "303"
    @test curl("-b", jar, "$base/") == "not logged in\n"
    stale = tempname()
    write(stale, after)
    @test curl("-b", stale, "$base/") == "not logged in\n"
    rm(stale)
finally
    rm(jar; force = true)
end
