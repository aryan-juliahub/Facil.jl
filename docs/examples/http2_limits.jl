using Facil

# The HTTP/2 settings this server announces to each client, at other values
# than the defaults. `max_header_size` is also the header list size.
serve(req -> "ok", "127.0.0.1", 8080;
      http2_max_concurrent_streams = 32,
      http2_max_frame_size = 65_536,
      http2_initial_window_size = 256 * 1024,
      http2_connection_window_size = 1024 * 1024,
      max_header_size = 16 * 1024)
