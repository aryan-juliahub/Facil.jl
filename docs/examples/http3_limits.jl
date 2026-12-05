using Facil

tls = TLSConfig(get(ENV, "TLS_CERT", "cert.pem"), get(ENV, "TLS_KEY", "key.pem"))

# The HTTP/3 limits at other values than the defaults: fewer requests at once
# per connection, smaller flow-control windows, fewer connections, every new
# client address checked with a Retry, and Alt-Svc remembered for an hour.
serve(req -> "ok", "0.0.0.0", 8443; tls,
      http3 = true,
      http3_max_concurrent_streams = 32,
      http3_initial_window_size = 256 * 1024,
      http3_connection_window_size = 1024 * 1024,
      http3_max_connections = 2000,
      http3_retry = true,
      alt_svc_max_age = 3600)
