dir = mktempdir()
big, small = joinpath(dir, "video.mp4"), joinpath(dir, "notes one.txt")
write(big, rand(UInt8, 30 * 1024 * 1024))
write(small, "hello\n")
out = curl("-F", "title=holiday", "-F", "video=@$big", "-F", "notes=@$small", base_url(ex) * "/upload")
@test out == "video.mp4: 31457280 bytes\nnotes_one.txt: 6 bytes\n"
# A client's path never leaves the upload directory.
out = curl("-F", "f=@$small;filename=../../../etc/passwd", base_url(ex) * "/upload")
@test out == "passwd: 6 bytes\n"
@test sort(readdir(example.UPLOADS)) == ["notes_one.txt", "passwd", "video.mp4"]
@test read(joinpath(example.UPLOADS, "video.mp4")) == read(big)
# An upload that is cut short leaves no partial file behind and the server stays up.
s = connect("127.0.0.1", ex.port)
head = "--B\r\ncontent-disposition: form-data; name=\"f\"; filename=\"cut.bin\"\r\n\r\n"
write(s, "POST /upload HTTP/1.1\r\nHost: x\r\nContent-Type: multipart/form-data; boundary=B\r\nContent-Length: 5000000\r\n\r\n" * head * "x"^100_000)
sleep(0.3)
close(s)
@test wait_until(() -> Facil.pending_bodies() == 0)
@test wait_until(() -> !isfile(joinpath(example.UPLOADS, "cut.bin")))
r = http(ex, "POST", "/upload"; headers = ["Content-Type" => "multipart/form-data; boundary=B"], body = head * "data but no closing boundary")
@test r.status == 400
@test !isfile(joinpath(example.UPLOADS, "cut.bin"))
r = http(ex, "POST", "/other"; body = "x"^200_000)
@test r.status == 413
@test curl("-F", "f=@$small", base_url(ex) * "/upload") == "notes_one.txt: 6 bytes\n"
rm(dir; recursive = true)
