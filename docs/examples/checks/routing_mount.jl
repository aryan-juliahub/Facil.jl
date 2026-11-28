@test http(ex, "GET", "/").body == "home\n"
@test http(ex, "GET", "/orgs/acme/users").body == "users of acme\n"
@test http(ex, "GET", "/orgs/acme/users/7").body == "user 7 of acme\n"
r = http(ex, "GET", "/orgs/umbrella/users/7")
@test r.status == 404 && r.body == "no such org\n"
@test http(ex, "GET", "/assets/css/site.css").body == "asset css/site.css\n"
@test http(ex, "POST", "/assets/x"; body = "b").body == "asset x\n"
r = http(ex, "GET", "/orgs/acme/nope/1/2")
@test r.status == 404 && r.body == "Not Found"
r = http(ex, "DELETE", "/orgs/acme/users/7")
@test r.status == 405 && r.headers["allow"] == "GET, HEAD, OPTIONS"
# The transcript in the guide.
@test curl(base_url(ex) * "/orgs/acme/users/7") == "user 7 of acme\n"
@test curl(base_url(ex) * "/orgs/umbrella/users/7") == "no such org\n"
@test curl(base_url(ex) * "/assets/css/site.css") == "asset css/site.css\n"
