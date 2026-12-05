# multipart/form-data: boundaries, part headers, file names, limits, malformed
# input, streamed reading, fuzzing against generated bodies, and real uploads
# with curl and Node's fetch. FACIL_FUZZ=50 runs fifty times the fuzz cases.
module MultipartTests

using Facil, Test, Random, SHA

const FUZZ = parse(Int, get(ENV, "FACIL_FUZZ", "1"))
const NODE = something(Sys.which("node"), "node")
const FETCH = """
    const fd = new FormData();
    fd.append('title', 'caf\\u00e9 \\u65e5\\u672c');
    fd.append('multi', 'line1\\r\\nline2');
    fd.append('doc', new Blob([Buffer.alloc(300000, 'ab\\r\\n--')], { type: 'application/x-test' }), 'r\\u00e9sum\\u00e9 "final".pdf');
    fd.append('empty', new Blob([]), '');
    const r = await fetch(process.argv[1], { method: 'POST', body: fd });
    process.stdout.write(r.status + ' ' + await r.text());
    """

const CT = "multipart/form-data; boundary=XY"
curl(args...) = read(ignorestatus(`curl -s --max-time 60 $(collect(args))`), String)

part(name, data; filename = nothing, ct = nothing, extra = "") =
    "--XY\r\ncontent-disposition: form-data; name=\"$name\"" *
    (filename === nothing ? "" : "; filename=\"$filename\"") * "\r\n" *
    (ct === nothing ? "" : "content-type: $ct\r\n") * extra * "\r\n" * data * "\r\n"
body_of(parts...) = join(parts) * "--XY--\r\n"
raw(head, data = "x") = "--XY\r\n" * head * "\r\n\r\n" * data * "\r\n--XY--\r\n"

# An IO that hands out its bytes in pieces of the given sizes, cycling.
mutable struct Pieces <: IO
    data::Vector{UInt8}
    pos::Int
    sizes::Vector{Int}
    k::Int
end
Pieces(data, sizes) = Pieces(Vector{UInt8}(data), 1, collect(Int, sizes), 0)
Base.eof(p::Pieces) = p.pos > length(p.data)
function Base.readbytes!(p::Pieces, b::AbstractVector{UInt8}, nb = length(b))
    p.k = p.k % length(p.sizes) + 1
    n = min(nb, p.sizes[p.k], length(p.data) - p.pos + 1)
    copyto!(b, 1, p.data, p.pos, n)
    p.pos += n
    n
end

status_of(f) =
    try
        f()
        0
    catch e
        e isa MultipartError ? Int(e.status.code) : rethrow()
    end
message_of(f) =
    try
        f()
        ""
    catch e
        e isa MultipartError ? e.message : rethrow()
    end

# What a parse gives, in a form two parses can be compared by.
function outcome(src, ct = CT; kw...)
    try
        f = src isa Function ? multipart(src(), ct; kw...) : multipart(src, ct; kw...)
        (f.fields, [k => (v.filename, v.content_type, v.data) for (k, v) in f.files])
    catch e
        e isa MultipartError || rethrow()
        (Int(e.status.code), e.message)
    end
end

@testset "multipart" begin
    @testset "boundary from the content-type" begin
        b = "--abc\r\ncontent-disposition: form-data; name=\"a\"\r\n\r\n1\r\n--abc--\r\n"
        for ct in ("multipart/form-data; boundary=abc", "Multipart/Form-Data;boundary=abc",
                   "multipart/form-data; charset=utf-8; boundary=\"abc\"", "multipart/form-data ; BOUNDARY=abc ; x=y",
                   "multipart/form-data; boundary=abc;")
            @test multipart(b, ct).fields == ["a" => "1"]
        end
        sp = replace(b, "abc" => "a b:c'()+_,-./=?")
        @test multipart(sp, "multipart/form-data; boundary=\"a b:c'()+_,-./=?\"").fields == ["a" => "1"]
        for ct in ("application/json", "multipart/mixed; boundary=abc", "text/plain", "", "multipart/form-datax; boundary=abc")
            @test status_of(() -> multipart(b, ct)) == 415
        end
        for ct in ("multipart/form-data", "multipart/form-data; boundary=", "multipart/form-data; boundary=\"\"",
                   "multipart/form-data; boundary=" * "a"^71, "multipart/form-data; boundary=a\u00e9",
                   "multipart/form-data; boundary=\"a \"", "multipart/form-data; boundary=\"abc", "multipart/form-data; boundary=a<b",
                   "multipart/form-data; =abc", "multipart/form-data boundary=abc")
            @test status_of(() -> multipart(b, ct)) in (400, 415)
        end
        @test status_of(() -> multipart(b, "multipart/form-data; boundary=" * "a"^71)) == 400
        b70 = replace(b, "abc" => "a"^70)
        @test multipart(b70, "multipart/form-data; boundary=" * "a"^70).fields == ["a" => "1"]
        @test status_of(() -> multipart(Request(Methods.POST, "/", b))) == 415
        @test status_of(() -> multipart_parts(Request(Methods.POST, "/", b))) == 415
        req = Facil.test_request("POST", "/", b; headers = ["content-type" => "multipart/form-data; boundary=abc"])
        @test multipart(req).fields == ["a" => "1"]
        @test multipart(Request(Methods.POST, "/", Vector{UInt8}(b); headers = ["content-type" => "multipart/form-data; boundary=abc"])).fields == ["a" => "1"]
    end

    @testset "fields and files" begin
        f = multipart(body_of(part("a", "1"), part("b", ""), part("a", "2"), part("f", "DATA"; filename = "x.bin", ct = "application/x-thing"),
                              part("g", ""; filename = ""), part("h", "plain"; filename = "n.txt")), CT)
        @test f.fields == ["a" => "1", "b" => "", "a" => "2"]
        @test [k for (k, _) in f.files] == ["f", "g", "h"]
        @test f["f"] == FormFile("x.bin", "application/x-thing", "DATA")
        @test f["g"] == FormFile("", "text/plain", "") && sizeof(f["g"]) == 0
        @test f["h"].content_type == "text/plain"
        @test f["a"] == "1" && get(f, "a", nothing) == "1" && get(f, "zz", 7) == 7
        @test haskey(f, "a") && haskey(f, "f") && !haskey(f, "zz")
        @test_throws KeyError f["zz"]
        @test sprint(show, f) == "MultipartForm(3 fields, 3 files)"
        @test sprint(show, f["f"]) == "FormFile(\"x.bin\", \"application/x-thing\", 4 bytes)"
        @test hash(f["f"]) == hash(FormFile("x.bin", "application/x-thing", "DATA"))
        @test isempty(multipart("--XY--\r\n", CT).fields) && isempty(multipart("--XY--", CT).files)
        @test multipart("junk before\r\n--XY\r\ncontent-disposition: form-data; name=a\r\n\r\n1\r\n--XY--\r\ntrailing junk", CT).fields == ["a" => "1"]
        @test multipart("--XY  \t\r\ncontent-disposition: form-data; name=a\r\n\r\n1\r\n--XY--", CT).fields == ["a" => "1"]
        @test multipart("\r\n--XY\r\ncontent-disposition: form-data; name=a\r\n\r\n1\r\n--XY--", CT).fields == ["a" => "1"]
        @test multipart("--XY\r\nContent-Disposition:form-data;name=a\r\nX-Other:  v \r\n\r\n1\r\n--XY--", CT).fields == ["a" => "1"]
    end

    @testset "data that looks like a boundary" begin
        for data in ("\r\n", "\r", "\n", "--XY", "--XY--", "\r\n--X", "\r\n--XZ", "\r\n-", "\r\n\r\n", "a\r\n--Xb\r\n--", "\r\n--X\r\n--X\r\n--XW",
                     "\r\r\n--X", "--XY\r\n", String(rand(Xoshiro(1), UInt8, 5000)), "\0\0\0", "\r\n--"^50)
            occursin("\r\n--XY", data) && continue
            f = multipart(body_of(part("a", data; filename = "f"), part("b", data)), CT)
            @test f["a"].data == codeunits(data)
            @test codeunits(f["b"]) == codeunits(data)
            for n in (1, 2, 3, 5, 8)
                g = multipart(Pieces(body_of(part("a", data; filename = "f"), part("b", data)), [n]), CT)
                @test g["a"].data == codeunits(data) && codeunits(g["b"]) == codeunits(data)
            end
        end
    end

    @testset "names and file names" begin
        name(head) = first(multipart(raw(head), CT).fields).first
        file(head) = first(multipart(raw(head), CT).files).second.filename
        cd = "content-disposition: form-data; "
        @test name(cd * "name=\"a b\"") == "a b"
        @test name(cd * "name=plain") == "plain"
        @test name(cd * "name=\"\"") == ""
        @test name(cd * "name=\"semi;colon\"") == "semi;colon"
        @test name(cd * "name=\"q\\\"uote\\\\\"") == "q\"uote\\"
        @test name(cd * "name=\"caf\u00e9\"") == "caf\u00e9"
        @test name(cd * "NAME=\"a\"; other=1; x=\"y;z\"") == "a"
        @test name(String(vcat(codeunits(cd * "name=\"caf"), 0xe9, codeunits("\"")))) == "caf\u00e9"
        @test file(cd * "name=f; filename=\"a.txt\"") == "a.txt"
        @test file(cd * "name=f; filename=a.txt") == "a.txt"
        @test file(cd * "filename=\"a.txt\"; name=f") == "a.txt"
        @test file(cd * "name=f; filename=\"C:\\Users\\ada\\my file.txt\"") == "my file.txt"
        @test file(cd * "name=f; filename=\"/etc/passwd\"") == "passwd"
        @test file(cd * "name=f; filename=\"../../x\"") == "x"
        @test file(cd * "name=f; filename=\"dir/\"") == ""
        @test file(cd * "name=f; filename=\"a%22b.txt\"") == "a%22b.txt"
        @test file(cd * "name=f; filename=\"\u65e5\u672c.txt\"") == "\u65e5\u672c.txt"
        @test file(cd * "name=f; filename*=UTF-8''%E2%82%AC%20rates.txt") == "\u20ac rates.txt"
        @test file(cd * "name=f; filename=\"fallback.txt\"; filename*=utf-8'en'na%C3%AFve.txt") == "na\u00efve.txt"
        @test file(cd * "name=f; filename*=UTF-8''x.txt; filename=\"fallback.txt\"") == "x.txt"
        @test file(cd * "name=f; filename*=ISO-8859-1''caf%E9.txt") == "caf\u00e9.txt"
        @test file(cd * "name=f; filename*=UTF-8''..%2F..%2Fup.txt") == "up.txt"
        for bad in ("UTF-8''%FF", "UTF-8''%4", "UTF-8''%zz", "KOI8-R''abc", "nocharset", "UTF-8'x")
            @test file(cd * "name=f; filename=\"fallback.txt\"; filename*=$bad") == "fallback.txt"
        end
        @test status_of(() -> multipart(raw(cd * "name=f; filename*=UTF-8''a%00b"), CT)) == 400
        @test status_of(() -> multipart(raw(cd * "name=f; filename*=UTF-8''a%0Ab"), CT)) == 400
        f = first(multipart(raw(cd * "name=f; filename=\"a.txt\"\r\nContent-Type: image/png; q=1"), CT).files).second
        @test f.content_type == "image/png; q=1"
    end

    @testset "charsets" begin
        latin = String(UInt8[0x63, 0x61, 0x66, 0xe9])
        f = multipart(body_of(part("a", latin; ct = "text/plain; charset=ISO-8859-1"), part("b", latin),
                              part("c", "caf\u00e9"; ct = "text/plain; charset=utf-8")), CT)
        @test f.fields == ["a" => "caf\u00e9", "b" => latin, "c" => "caf\u00e9"]
        f = multipart(body_of(part("a", latin), part("_charset_", "iso-8859-1"), part("b", latin),
                              part("c", "caf\u00e9"; ct = "text/plain; charset=UTF-8")), CT)
        @test f.fields == ["a" => "caf\u00e9", "_charset_" => "iso-8859-1", "b" => "caf\u00e9", "c" => "caf\u00e9"]
        f = multipart(body_of(part("a", latin; ct = "text/plain; charset=\"koi8-r\"")), CT)
        @test f.fields == ["a" => latin]
    end

    @testset "malformed bodies" begin
        cd = "content-disposition: form-data; name=a"
        bad = [
            "", "x", "--X", "--XY", "--XY\r\n", "--XYZ--", "-- XY--", "no boundary here at all",
            "--XY\r\n$cd\r\n\r\n1", "--XY\r\n$cd\r\n\r\n1\r\n", "--XY\r\n$cd\r\n\r\n1\r\n--XY", "--XY\r\n$cd\r\n\r\n1\r\n--XY-",
            "--XY\r\n$cd\r\n\r\n1\r\n--XYjunk\r\n", "--XY\r\n$cd\r\n\r\n1\r\n--XY\r\n",
            "--XY\r\n$cd\r\n", "--XY\r\n$cd", "--XY\r\n\r\n1\r\n--XY--", "--XY\r\n\r\n\r\n1\r\n--XY--",
            "--XY\n$cd\n\n1\n--XY--\n", "--XY\r\n$cd\n\r\n1\r\n--XY--",
            raw("content-type: text/plain"), raw("content-disposition: attachment; name=a"),
            raw("content-disposition: form-data"), raw("content-disposition: form-data; filename=\"x\""),
            raw("content-disposition: form-data; name=a; name=b"), raw("$cd; filename=x; filename=y"),
            raw("$cd; filename*=UTF-8''x; filename*=UTF-8''y"),
            raw("$cd\r\ncontent-disposition: form-data; name=b"), raw("$cd\r\ncontent-type: a/b\r\ncontent-type: c/d"),
            raw("content-disposition: form-data; name=\"unclosed"), raw("content-disposition: form-data; name"),
            raw("content-disposition: form-data name=a"), raw("content-disposition: form-data; =a"),
            raw("no colon here"), raw(": empty name"), raw("bad name: x\r\n$cd"), raw("$cd\r\n folded: x"),
            raw("$cd\r\nx: a\0b"), raw("$cd\r\nx: a\rb"), raw("$cd\r\nx: a\nb"), raw("$cd\r\nx: a\x7fb"),
            raw("content-disposition: form-data; name=\"a\x01\""),
        ]
        for b in bad
            @test status_of(() -> multipart(b, CT)) == 400
            for n in (1, 3)
                @test status_of(() -> multipart(Pieces(b, [n]), CT)) == 400
            end
        end
        @test message_of(() -> multipart("--XY\r\n$cd\r\n\r\n1", CT)) == "the body ended before the closing boundary"
        @test message_of(() -> multipart("nothing", CT)) == "the body has no multipart boundary"
        @test sprint(showerror, MultipartError(StatusCodes.BAD_REQUEST, "why")) == "MultipartError (400): why"
    end

    @testset "limits" begin
        many = body_of((part("f$i", "v") for i in 1:10)...)
        @test length(multipart(many, CT; max_parts = 10).fields) == 10
        @test status_of(() -> multipart(many, CT; max_parts = 9)) == 413
        @test status_of(() -> multipart(many, CT; max_parts = 0)) == 413
        @test length(multipart(many, CT; max_files = 0).fields) == 10
        files = body_of(part("a", "1"), part("f", "x"; filename = "1"), part("g", "y"; filename = "2"))
        @test length(multipart(files, CT; max_files = 2).files) == 2
        @test status_of(() -> multipart(files, CT; max_files = 1)) == 413
        @test status_of(() -> multipart(files, CT; max_parts = 3, max_files = 1)) == 413
        sized = body_of(part("a", "x"^100), part("f", "y"^1000; filename = "f"))
        @test multipart(sized, CT; max_field_size = 100, max_file_size = 1000)["a"] == "x"^100
        @test message_of(() -> multipart(sized, CT; max_field_size = 99)) == "a field is larger than max_field_size"
        @test message_of(() -> multipart(sized, CT; max_file_size = 999)) == "a file is larger than max_file_size"
        @test status_of(() -> multipart(sized, CT; max_file_size = 999)) == 413
        @test status_of(() -> multipart(Pieces(sized, [7]), CT; max_file_size = 999)) == 413
        @test status_of(() -> multipart(body_of(part("a", "x"^(1024 * 1024 + 1))), CT)) == 413
        @test length(multipart(body_of(part("a", "x"^(1024 * 1024))), CT)["a"]) == 1024 * 1024
        head = "content-disposition: form-data; name=a\r\nx-pad: " * "p"^200
        @test multipart(raw(head), CT; max_header_size = sizeof(head)).fields == ["a" => "x"]
        @test status_of(() -> multipart(raw(head), CT; max_header_size = sizeof(head) - 1)) == 413
        @test status_of(() -> multipart(Pieces(raw(head), [5]), CT; max_header_size = sizeof(head) - 1)) == 413
        @test status_of(() -> multipart("--XY\r\nx: " * "p"^20000, CT)) == 413
        @test status_of(() -> multipart("--XY" * " "^20000, CT)) == 413
        @test status_of(() -> multipart(Pieces("--XY\r\nx: " * "p"^20000, [100]), CT)) == 413
        for k in (:max_parts, :max_files, :max_field_size, :max_file_size, :max_header_size)
            @test_throws ArgumentError multipart(many, CT; k => -1)
            @test_throws ArgumentError multipart_parts(many, CT; k => -1)
        end
        @test_throws MethodError multipart(many, CT; max_size = 1)
        # A limit stops the read before the rest of an oversized part is taken in.
        src = Pieces(body_of(part("f", "y"^100_000; filename = "f")), [1000])
        @test status_of(() -> multipart(src, CT; max_file_size = 5000)) == 413
        @test src.pos < 80_000
    end

    @testset "reading parts" begin
        b = body_of(part("a", "alpha"), part("f", "0123456789"^1000; filename = "n.bin", ct = "x/y", extra = "X-Id: 7\r\n"),
                    part("skipped", "zzz"), part("b", "beta"), part("last", "omega"))
        for sizes in ([1], [2], [3], [7, 1, 64], [4096], [100_000])
            parts = multipart_parts(Pieces(b, sizes), CT)
            @test Base.IteratorSize(typeof(parts)) == Base.SizeUnknown() && eltype(typeof(parts)) == FormPart
            seen = String[]
            first_part = nothing
            for p in parts
                push!(seen, p.name)
                if p.name == "a"
                    first_part = p
                    @test p.filename === nothing && p.content_type === nothing
                    @test p.headers == ["content-disposition" => "form-data; name=\"a\""]
                    @test isopen(p) && isreadable(p) && !iswritable(p) && !eof(p)
                    @test read(p, UInt8) == UInt8('a')
                    @test read(p, 2) == b"lp"
                    @test read(p, String) == "ha"
                    @test eof(p) && read(p) == UInt8[] && readavailable(p) == UInt8[]
                    @test_throws EOFError read(p, UInt8)
                elseif p.name == "f"
                    @test eof(first_part) && !isopen(first_part) && bytesavailable(first_part) == 0
                    @test p.filename == "n.bin" && p.content_type == "x/y"
                    @test p.headers[3] == ("x-id" => "7")
                    @test sprint(show, p) == "FormPart(\"f\", filename = \"n.bin\", content_type = \"x/y\")"
                    buf = Vector{UInt8}(undef, 15)
                    @test readbytes!(p, buf) == 15 && String(buf) == "012345678901234"
                    out = IOBuffer()
                    @test write(out, p) == 10_000 - 15
                    @test String(take!(out)) == ("0123456789"^1000)[16:end]
                    @test eof(p)
                elseif p.name == "b"
                    chunks = UInt8[]
                    while !eof(p)
                        @test bytesavailable(p) > 0
                        append!(chunks, readavailable(p))
                    end
                    @test String(chunks) == "beta"
                elseif p.name == "last"
                    @test read(p, 3) == b"ome"
                    close(p)
                    @test eof(p)
                    close(p)
                end
            end
            @test seen == ["a", "f", "skipped", "b", "last"]
            @test iterate(parts) === nothing
            @test eof(first_part) && read(first_part) == UInt8[]
        end
        @test_throws EOFError read!(first(multipart_parts(b, CT)), Vector{UInt8}(undef, 6))
        @test read(first(multipart_parts(b, CT)), 6) == b"alpha"
        @test [p.name for p in multipart_parts(b, CT)] == ["a", "f", "skipped", "b", "last"]
        @test [p.name for p in multipart_parts(IOBuffer(b), CT)] == ["a", "f", "skipped", "b", "last"]
        @test [p.name for p in multipart_parts(codeunits(b), CT)] == ["a", "f", "skipped", "b", "last"]
        @test occursin("multipart_parts", sprint(show, multipart_parts(b, CT)))

        # A part that passes its limit throws from the read; skipping it does not.
        parts = multipart_parts(Pieces(b, [50]), CT; max_file_size = 100)
        p = first(parts)
        p, st = iterate(parts)
        @test p.name == "f"
        @test_throws MultipartError read(p)
        @test [q.name for q in parts] == ["skipped", "b", "last"]
        @test [q.name for q in multipart_parts(b, CT; max_file_size = 100, max_field_size = 1)] == ["a", "f", "skipped", "b", "last"]

        # After a parse error the iterator stays failed.
        broken = multipart_parts("--XY\r\nbroken\r\n\r\nx\r\n--XY--", CT)
        @test_throws MultipartError iterate(broken)
        @test_throws MultipartError iterate(broken)
        cut = multipart_parts("--XY\r\ncontent-disposition: form-data; name=a\r\n\r\n123", CT)
        p = first(cut)
        @test_throws MultipartError read(p)

        # A large part passes through a buffer of about one piece of the body.
        n = 8 * 1024 * 1024
        mp = Facil.multipart_body(["f" => FormFile("f", "a/b", rand(Xoshiro(5), UInt8, n)), "after" => "x"])
        parts = multipart_parts(Pieces(mp.body, [16 * 1024]), mp.content_type)
        held, total = 0, 0
        for p in parts
            while !eof(p)
                held = max(held, length(parts.buf))
                total += length(readavailable(p))
            end
        end
        @test total == n + 1 && held <= 64 * 1024 + 256
    end

    @testset "multipart_body" begin
        mp = Facil.multipart_body(["a" => "1", :b => "two\r\nlines", "q\"uo\\te" => "v",
                                   "f" => FormFile("we\"ird\\name.txt", "text/x-test", "file\r\n--data")])
        @test startswith(mp.content_type, "multipart/form-data; boundary=FacilFormBoundary")
        f = multipart(mp.body, mp.content_type)
        @test f.fields == ["a" => "1", "b" => "two\r\nlines", "q\"uo\\te" => "v"]
        @test f["f"] == FormFile("name.txt", "text/x-test", "file\r\n--data")
        @test Facil.multipart_body(["a" => "1"]).content_type != Facil.multipart_body(["a" => "1"]).content_type
        mp = Facil.multipart_body(Dict("a" => "1"); boundary = "a b")
        @test mp.content_type == "multipart/form-data; boundary=\"a b\""
        @test multipart(mp.body, mp.content_type).fields == ["a" => "1"]
        e = Facil.multipart_body(Pair{String,String}[]; boundary = "Z")
        @test String(copy(e.body)) == "--Z--\r\n" && isempty(multipart(e.body, e.content_type).fields)
        @test_throws ArgumentError Facil.multipart_body(["a" => "has --B inside"]; boundary = "B")
        @test_throws ArgumentError Facil.multipart_body(["a" => "1"]; boundary = "")
        @test_throws ArgumentError Facil.multipart_body(["a" => "1"]; boundary = "bad<boundary")
        @test_throws ArgumentError Facil.multipart_body(["a\r\nb" => "1"])
        @test_throws ArgumentError Facil.multipart_body(["a" => FormFile("x\ny", "t/t", "")])
        @test_throws ArgumentError Facil.multipart_body(["a" => 1])
    end

    @testset "safe_filename" begin
        sf = Facil.safe_filename
        @test sf("report.pdf") == "report.pdf"
        @test sf("../../etc/passwd") == "passwd"
        @test sf("C:\\Users\\ada\\a b.txt") == "a_b.txt"
        @test sf(".htaccess") == "htaccess" && sf("...") == "upload" && sf("") == "upload" && sf("/") == "upload"
        @test sf("a\0b\n.txt") == "a_b_.txt"
        @test sf("x.tar.gz.") == "x.tar.gz"
        @test sf("CON") == "upload" && sf("nul.txt") == "upload" && sf("com1.log") == "upload" && sf("console.txt") == "console.txt"
        @test sf("na\u00efve \u65e5\u672c.txt") == "na\u00efve_\u65e5\u672c.txt"
        @test sf(String(UInt8[0x61, 0xff, 0x62])) == "a\u00ffb"
        @test sf("a"^300) == "a"^100 && sf("a"^300; max_length = 5) == "aaaaa"
        @test sf("ab..."; max_length = 3) == "ab" && sf(""; default = "blob") == "blob"
        for name in ("..", ".", "a/..", "..\\..", "~", "-", "a b", "\u202e", "x/./y")
            s = sf(name)
            @test !isempty(s) && !startswith(s, '.') && !occursin('/', s) && !occursin('\\', s) && dirname(joinpath("d", s)) == "d"
        end
    end

    @testset "fuzz: generated bodies, any chunking" begin
        rng = Xoshiro(20261205)
        spice = ["\r\n", "\r", "\n", "--", "\r\n--", "-", "\r\n-"]
        for iter in 1:1500*FUZZ
            boundary = String(rand(rng, collect("abcXYZ019-_'()+,./:=?"), rand(rng, 1:70)))
            endswith(boundary, ' ') && continue
            delim = "\r\n--" * boundary
            push!(spice, delim[1:rand(rng, 1:lastindex(delim))], "--" * boundary)
            expected_fields, expected_files, items = Pair{String,String}[], Pair{String,FormFile}[], Pair{String,Any}[]
            for _ in 1:rand(rng, 0:6)
                io = IOBuffer()
                for _ in 1:rand(rng, 0:8)
                    r = rand(rng)
                    r < 0.4 ? write(io, rand(rng, spice)) : r < 0.8 ? write(io, rand(rng, UInt8, rand(rng, 0:40))) :
                    write(io, rand(rng, UInt8, rand(rng, 0:3000)))
                end
                data = take!(io)
                findfirst(Vector{UInt8}(delim), data) === nothing || continue
                name = String(rand(rng, collect("ab \"\\;=c\u00e9"), rand(rng, 0:6)))
                if rand(rng) < 0.5
                    push!(expected_files, name => FormFile(String(last(split("f" * name, ('/', '\\')))), "x/y", data))
                    push!(items, name => FormFile("dir/f" * name, "x/y", data))
                else
                    push!(expected_fields, name => String(copy(data)))
                    push!(items, name => String(copy(data)))
                end
            end
            io = IOBuffer()
            quoted(x) = replace(x, "\\" => "\\\\", "\"" => "\\\"")
            for (name, v) in items
                print(io, "--", boundary, "\r\nContent-Disposition: form-data; name=\"", quoted(name), "\"")
                v isa FormFile && print(io, "; filename=\"", quoted(v.filename), "\"\r\nContent-Type: ", v.content_type)
                print(io, "\r\n\r\n")
                write(io, v isa FormFile ? v.data : v)
                print(io, "\r\n")
            end
            print(io, "--", boundary, "--\r\n")
            mp = (body = take!(io), content_type = "multipart/form-data; boundary=\"$boundary\"")
            whole = rand(rng, Bool) ? String(copy(mp.body)) : mp.body
            f = multipart(whole, mp.content_type; max_field_size = typemax(Int))
            ok = f.fields == expected_fields && f.files == expected_files
            for _ in 1:3
                sizes = rand(rng) < 0.5 ? [rand(rng, 1:4)] : rand(rng, 1:200, rand(rng, 1:5))
                g = multipart(Pieces(mp.body, sizes), mp.content_type; max_field_size = typemax(Int))
                ok &= g.fields == expected_fields && g.files == expected_files
            end
            ok || @info "multipart fuzz mismatch" iter boundary
            @test ok
        end
    end

    @testset "fuzz: damaged bodies never crash or hang" begin
        rng = Xoshiro(7)
        good = String(Facil.multipart_body(["title" => "a\r\nb", "f" => FormFile("x.txt", "text/plain", "one\r\n--two"),
                                            "n" => "3", "g" => FormFile("y", "a/b", String(rand(rng, UInt8, 300)))]; boundary = "XY").body)
        junk = ["\r\n", "--XY", "\r\n--XY", "--", "\r\n\r\n", "content-disposition: form-data; name=\"z\"", ";", "\"", ":", "\0", "filename*=UTF-8''%"]
        same = 0
        for iter in 1:4000*FUZZ
            b = Vector{UInt8}(good)
            for _ in 1:rand(rng, 1:4)
                isempty(b) && break
                i = rand(rng, 1:length(b))
                r = rand(rng, 1:5)
                if r == 1
                    b[i] = rand(rng, UInt8)
                elseif r == 2
                    deleteat!(b, i:min(length(b), i + rand(rng, 0:20)))
                elseif r == 3
                    splice!(b, i:i-1, codeunits(rand(rng, junk)))
                elseif r == 4
                    resize!(b, i)
                else
                    splice!(b, i:i-1, b[max(1, i - rand(rng, 1:60)):i])
                end
            end
            a = outcome(String(copy(b)))
            c = outcome(() -> Pieces(b, [rand(rng, 1:9)]))
            d = outcome(() -> Pieces(b, rand(rng, 1:300, 3)))
            same += a == c == d
            a == c == d || @info "multipart fuzz: chunking changed the outcome" iter
            @test a isa Tuple
        end
        @test same == 4000 * FUZZ
        for iter in 1:500*FUZZ
            b = rand(rng, UInt8, rand(rng, 0:400))
            rand(rng, Bool) && prepend!(b, codeunits("--XY\r\n"))
            @test outcome(b) == outcome(() -> Pieces(b, [rand(rng, 1:5)]))
        end
    end

    @testset "scan time does not depend on the data" begin
        boundary = "A"^70
        n = 16 * 1024 * 1024
        worst = Facil.multipart_body(["f" => FormFile("f", "a/b", "A"^n)]; boundary = "B" * "A"^69)
        near = Facil.multipart_body(["f" => FormFile("f", "a/b", ("\r\n--" * "A"^68)^(n ÷ 72))]; boundary)
        plain = Facil.multipart_body(["f" => FormFile("f", "a/b", rand(Xoshiro(3), UInt8, n))]; boundary = "XY")
        t(mp) = minimum(@elapsed(sum(p -> length(read(p)), multipart_parts(mp.body, mp.content_type))) for _ in 1:3)
        t(plain)
        base, w, m = t(plain), t(worst), t(near)
        @test sizeof(multipart(worst.body, worst.content_type)["f"]) == n
        limit = get(ENV, "CI", "") == "true" ? 10.0 : 2.0
        @test base < limit && w < limit && m < limit
    end

    @testset "server" begin
        dir = mktempdir()
        big = joinpath(dir, "big.bin")
        write(big, rand(Xoshiro(11), UInt8, 24 * 1024 * 1024 + 123))
        small = joinpath(dir, "sm all.txt")
        write(small, "small file\r\n--not a boundary\r\n")
        digest = bytes2hex(sha256(read(big)))

        buffered(req) =
            let f = multipart(req; max_file_size = 1000)
                join(vcat(["$k=$v" for (k, v) in f.fields], ["$k:$(v.filename):$(v.content_type):$(sizeof(v))" for (k, v) in f.files]), "\n")
            end
        function streamed(req)
            out = String[]
            for p in multipart_parts(req; max_field_size = 100)
                if p.filename === nothing
                    push!(out, "$(p.name)=$(read(p, String))")
                else
                    ctx = SHA.SHA256_CTX()
                    n = 0
                    while !eof(p)
                        c = readavailable(p)
                        n += length(c)
                        SHA.update!(ctx, c)
                    end
                    push!(out, "$(p.name):$(p.filename):$n:$(bytes2hex(SHA.digest!(ctx)))")
                end
            end
            join(out, "\n")
        end
        fetched(req) =
            let f = multipart(req)
                join(vcat(["$k=$v" for (k, v) in f.fields], ["$k:$(v.filename):$(v.content_type):$(sizeof(v))" for (k, v) in f.files]), "\n")
            end
        app(req) = (p = path(uri(req)); p == "/buffered" ? buffered(req) : p == "/fetch" ? fetched(req) : streamed(req))

        modes = [(inline = true, before_body = head -> Buffer(), name = "inline"),
                 (inline = false, before_body = head -> Buffer(), name = "task"),
                 (inline = false, before_body = head -> Stream(), name = "stream"),
                 (inline = false, before_body = head -> Spool(), name = "spool")]
        for mode in modes
            @testset "$(mode.name)" begin
                srv = serve!(app, "127.0.0.1", 0; inline = mode.inline, before_body = mode.before_body, max_body_size = 64 * 1024 * 1024,
                             body_in_memory = 64 * 1024 * 1024)
                try
                    base = "http://127.0.0.1:$(port(srv))"
                    @test curl("-F", "title=caf\u00e9 au lait", "-F", "note=", "-F", "doc=@$small;type=text/x-note", "$base/buffered") ==
                          "title=caf\u00e9 au lait\nnote=\ndoc:sm all.txt:text/x-note:$(filesize(small))"
                    @test curl("-F", "a=1", "-F", "up=@$big", "-F", "b=2", "$base/streamed") ==
                          "a=1\nup:big.bin:$(filesize(big)):$digest\nb=2"
                    @test curl("-F", "a=1", "-F", "up=@$big;filename=../../x y.bin", "-H", "Transfer-Encoding: chunked", "$base/streamed") ==
                          "a=1\nup:x y.bin:$(filesize(big)):$digest"
                    code(args...) = curl("-o", "/dev/null", "-w", "%{http_code}", args...)
                    @test code("-F", "doc=@$big", "$base/buffered") == "413"
                    @test code("-F", "a=" * "x"^101, "$base/streamed") == "413"
                    @test code("-d", "a=1", "$base/buffered") == "415"
                    @test code("-X", "POST", "$base/streamed") == "415"
                    @test code("-H", "Content-Type: multipart/form-data; boundary=XY", "--data-binary", "--XY\r\nnope\r\n\r\n", "$base/buffered") == "400"
                    @test code("-H", "Content-Type: multipart/form-data; boundary=XY", "--data-binary", "--XY\r\ncontent-disposition: form-data; name=a\r\n\r\ncut", "$base/streamed") == "400"
                    @test curl("-F", "a=still up", "$base/buffered") == "a=still up"
                    out = read(`$NODE --input-type=module -e $FETCH $base/fetch`, String)
                    @test out == "200 title=caf\u00e9 \u65e5\u672c\nmulti=line1\r\nline2\nempty=\n" *
                                 "doc:r\u00e9sum\u00e9 %22final%22.pdf:application/x-test:300000"
                finally
                    close(srv)
                    wait(srv)
                end
            end
        end
        rm(dir; recursive = true, force = true)
    end
end

end
