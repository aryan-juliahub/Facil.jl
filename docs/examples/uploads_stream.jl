using Facil

const UPLOADS = mktempdir()

# Each file goes to disk in pieces while it uploads, whatever its size.
function upload(req)
    saved = String[]
    for part in multipart_parts(req; max_files = 10, max_file_size = 10 * 1024^3)
        part.filename === nothing && continue
        name = Facil.safe_filename(part.filename)
        file = joinpath(UPLOADS, name)
        try
            bytes = open(io -> write(io, part), file, "w")
            push!(saved, "$name: $bytes bytes")
        catch
            rm(file; force = true)
            rethrow()
        end
    end
    join(saved, "\n") * "\n"
end

const app = Router()
route!(app, "POST", "/upload", upload)

# Only /upload may have a large body, and only it is streamed.
function choose(head)
    path(uri(head)) == "/upload" && return Stream()
    head.content_length > 100_000 ? Reject(413) : Buffer()
end

serve(app, "127.0.0.1", 8080; before_body = choose, max_body_size = 10 * 1024^3)
