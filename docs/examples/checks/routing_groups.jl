@test http(ex, "GET", "/users/42").body == "user number 42\n"
@test http(ex, "GET", "/users/ada").body == "user named ada\n"
@test http(ex, "GET", "/users/99999999999999999999").body == "user named 99999999999999999999\n"
@test http(ex, "GET", "/archive/2026/12").body == "posts of 2026-12\n"
@test http(ex, "GET", "/archive/2026/13").status == 404
@test http(ex, "GET", "/archive/26/12").status == 404
@test http(ex, "GET", "/api/v1/orders/7").status == 401
key = ["X-API-Key" => "k-123"]
@test http(ex, "GET", "/api/v1/orders/7"; headers = key).body == "order 7\n"
@test http(ex, "GET", "/api/v1/orders/seven"; headers = key).status == 404
@test http(ex, "GET", "/api/v1/admin/stats"; headers = key).body == "42 orders\n"
@test http(ex, "GET", "/api/v1/admin/stats"; headers = ["X-API-Key" => "wrong"]).status == 401
@test http(ex, "GET", "/api/v1/admin/stats").body == "key required\n"
# The transcript in the guide.
@test curl(base_url(ex) * "/users/42") == "user number 42\n"
@test curl(base_url(ex) * "/users/ada") == "user named ada\n"
@test curl(base_url(ex) * "/archive/2026/12") == "posts of 2026-12\n"
@test curl("-o", "/dev/null", "-w", "%{http_code}", base_url(ex) * "/archive/2026/13") == "404"
@test curl(base_url(ex) * "/api/v1/orders/7") == "key required\n"
@test curl("-H", "X-API-Key: k-123", base_url(ex) * "/api/v1/admin/stats") == "42 orders\n"
