form = Facil.multipart_body(["name" => "Ada Lovelace", "avatar" => FormFile("ada.png", "image/png", rand(UInt8, 5000))])
r = http(ex, "POST", "/profile"; headers = ["Content-Type" => form.content_type], body = String(copy(form.body)))
@test r.status == 200 && r.body == "hello Ada Lovelace, avatar ada.png (image/png, 5000 bytes)\n"
form = Facil.multipart_body(["name" => "Ada"])
@test http(ex, "POST", "/profile"; headers = ["Content-Type" => form.content_type], body = String(copy(form.body))).body == "hello Ada, no avatar\n"
form = Facil.multipart_body(["avatar" => FormFile("a.png", "image/png", "x")])
@test http(ex, "POST", "/profile"; headers = ["Content-Type" => form.content_type], body = String(copy(form.body))).status == 400
form = Facil.multipart_body(["name" => "Ada", "avatar" => FormFile("big.png", "image/png", rand(UInt8, 2 * 1024 * 1024 + 1))])
@test http(ex, "POST", "/profile"; headers = ["Content-Type" => form.content_type], body = String(copy(form.body))).status == 413
form = Facil.multipart_body(["name" => "Ada", "avatar" => FormFile("a.png", "image/png", "x"), "more" => FormFile("b.png", "image/png", "y")])
@test http(ex, "POST", "/profile"; headers = ["Content-Type" => form.content_type], body = String(copy(form.body))).status == 413
@test http(ex, "POST", "/profile"; headers = ["Content-Type" => "application/x-www-form-urlencoded"], body = "name=Ada").status == 415
@test http(ex, "POST", "/profile"; headers = ["Content-Type" => "multipart/form-data; boundary=X"], body = "--X\r\nbroken").status == 400
# The transcript in the guide.
dir = mktempdir()
write(joinpath(dir, "ada.png"), rand(UInt8, 48213))
@test curl("-F", "name=Ada Lovelace", "-F", "avatar=@" * joinpath(dir, "ada.png"), base_url(ex) * "/profile") ==
      "hello Ada Lovelace, avatar ada.png (image/png, 48213 bytes)\n"
@test curl("-F", "name=Ada Lovelace", base_url(ex) * "/profile") == "hello Ada Lovelace, no avatar\n"
out = curl("-i", "-d", "name=Ada", base_url(ex) * "/profile")
@test startswith(out, "HTTP/1.1 415 Unsupported Media Type\r\n")
rm(dir; recursive = true)
