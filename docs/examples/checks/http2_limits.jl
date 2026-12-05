o = ex.server.options
@test o.http2
@test (o.http2_max_concurrent_streams, o.http2_max_frame_size) == (32, 65_536)
@test (o.http2_initial_window_size, o.http2_connection_window_size) == (256 * 1024, 1024 * 1024)
@test curl("--http2-prior-knowledge", "http://127.0.0.1:$(ex.port)/") == "ok"
