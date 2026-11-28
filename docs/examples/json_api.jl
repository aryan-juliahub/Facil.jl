using Facil, JSON

# The request body as parsed JSON, or `nothing` when it is not JSON.
function json_body(req)
    try
        JSON.parse(body(req))
    catch
        nothing
    end
end

function is_json(req)
    ct = get(headers(req), header.CONTENT_TYPE, nothing)
    ct !== nothing && startswith(lowercase(as_str(ct)), "application/json")
end

serve("127.0.0.1", 8080; body_in_memory = 1024 * 1024) do req
    m, p = method(req), path(uri(req))
    if m == Methods.GET && p == "/status"
        json_response((status = "ok", julia = string(VERSION)))
    elseif m == Methods.POST && p == "/greet"
        is_json(req) || return json_response((error = "send application/json",); status = StatusCodes.UNSUPPORTED_MEDIA_TYPE)
        data = json_body(req)
        data isa AbstractDict || return json_response((error = "the body must be a JSON object",); status = StatusCodes.BAD_REQUEST)
        name = get(data, "name", nothing)
        name isa AbstractString || return json_response((error = "name must be a string",); status = StatusCodes.UNPROCESSABLE_ENTITY)
        json_response((greeting = "hello $name", length = length(name)); status = StatusCodes.CREATED)
    else
        json_response((error = "not found",); status = StatusCodes.NOT_FOUND)
    end
end
