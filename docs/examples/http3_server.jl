using Facil

# Paths to a PEM certificate (chain, leaf first) and its private key.
tls = TLSConfig(get(ENV, "TLS_CERT", "cert.pem"), get(ENV, "TLS_KEY", "key.pem"))

# `http3 = true` opens a UDP socket on the port number of the HTTPS listener.
# The handler is the same for HTTP/1.1, HTTP/2 and HTTP/3.
serve("0.0.0.0", 8443; tls, http3 = true) do req
    Response(StatusCodes.OK, "you spoke $(version(req))\n")
end
