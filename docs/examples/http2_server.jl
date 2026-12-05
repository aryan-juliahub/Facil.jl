using Facil

# Nothing to switch on: this server answers HTTP/1.1 and HTTP/2 clients on the
# same port, and the handler is the same for both.
serve("127.0.0.1", 8080) do req
    Response(StatusCodes.OK, "you spoke $(version(req))\n")
end
