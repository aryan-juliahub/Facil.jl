url = "http://127.0.0.1:$(ex.port)/"
@test curl("--http2-prior-knowledge", url) == "you spoke HTTP/2.0\n"
@test curl("--http2", url) == "you spoke HTTP/2.0\n"
@test curl("--http1.1", url) == "you spoke HTTP/1.1\n"
