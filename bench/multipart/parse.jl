# Throughput of the multipart parser, without a server. The body is one file
# between two small fields, fed to the parser in 64 KiB pieces as a streamed
# upload arrives; `parse.js` does the same with busboy.
#   julia --project=. bench/multipart/parse.jl [MiB ...]
using Facil, Random

const PIECE = 64 * 1024

mutable struct Pieces <: IO
    data::Vector{UInt8}
    pos::Int
end
Base.eof(p::Pieces) = p.pos > length(p.data)
function Base.readbytes!(p::Pieces, b::AbstractVector{UInt8}, nb = length(b))
    n = min(nb, PIECE, length(p.data) - p.pos + 1)
    copyto!(b, 1, p.data, p.pos, n)
    p.pos += n
    n
end

function payload(kind, n)
    kind == "random" && return rand(Xoshiro(1), UInt8, n)
    line = Vector{UInt8}(codeunits(repeat("lorem ipsum dolor sit amet ", 3)[1:78] * "\r\n"))
    repeat(line, cld(n, length(line)))[1:n]
end

function streamed(body, ct)
    n = 0
    for part in multipart_parts(Pieces(body, 1), ct)
        while !eof(part)
            n += length(readavailable(part))
        end
    end
    n
end

buffered(body, ct) = sum(p -> sizeof(p.second), multipart(body, ct).files)

function measure(f, body, ct, runs)
    f(body, ct)
    times = [@elapsed(f(body, ct)) for _ in 1:runs]
    sort!(times)
    mib = length(body) / 2^20
    round(Int, mib / times[cld(runs, 2)]), round(Int, mib / times[1])
end

sizes = isempty(ARGS) ? [1, 100] : parse.(Int, ARGS)
println("julia ", VERSION, ", threads ", Threads.nthreads())
println(rpad("case", 34), lpad("median MiB/s", 14), lpad("best MiB/s", 12))
for mib in sizes, kind in ("random", "text")
    form = Facil.multipart_body(["title" => "upload", "file" => FormFile("data.bin", "application/octet-stream", payload(kind, mib * 2^20)),
                                 "note" => "end"])
    runs = mib <= 8 ? 200 : 9
    for (name, f) in (("streamed", streamed), ("buffered", buffered))
        med, best = measure(f, form.body, form.content_type, runs)
        println(rpad("facil $name $(mib) MiB $kind", 34), lpad(med, 14), lpad(best, 12))
    end
end
