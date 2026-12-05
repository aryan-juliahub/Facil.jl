# The server side of the upload measurement in run.sh: counts the bytes of
# every file in a multipart upload while it streams in.
#   julia -t 4 --project=. bench/multipart/upload.jl 3801
using Facil

function count_files(req)
    n = 0
    for part in multipart_parts(req)
        while !eof(part)
            n += length(readavailable(part))
        end
    end
    string(n)
end

serve(count_files, "127.0.0.1", parse(Int, ARGS[1]); before_body = head -> Stream(), max_body_size = 4 * 1024^3)
