# The built-in JSON writer: every output is parsed back with JSON.jl, plus escaping, numbers and a real server.
module JSONTests

using Facil, Test, Dates, Random
import JSON

text(x; kw...) = String(Facil.json_bytes(x; kw...))
back(x) = JSON.parse(text(x))
curl(args...) = read(ignorestatus(`curl -s --max-time 30 $(collect(args))`), String)

struct Point
    x::Int
    y::Float64
end
struct Line
    from::Point
    to::Point
    label::Union{String,Nothing}
    tags::Vector{Symbol}
end
struct Empty end
mutable struct Counter
    n::Int
    var"odd \"name\""::Bool
end
struct Celsius
    degrees::Float64
end
Facil.json_value(c::Celsius) = (unit = "C", value = c.degrees)
@enum Colour red green

@testset "json" begin
    @testset "scalars" begin
        @test text(nothing) == "null"
        @test text(missing) == "null"
        @test text(true) == "true"
        @test text(false) == "false"
        @test text(0) == "0"
        @test text(-7) == "-7"
        @test text(1234567890) == "1234567890"
        for T in (Int8, Int16, Int32, Int64, UInt8, UInt16, UInt32, UInt64, Int128, UInt128), v in (typemin(T), typemax(T), zero(T), one(T))
            @test text(v) == string(v)
        end
        for k in 0:19, s in (-1, 1)
            @test text(s * 10^k) == string(s * 10^k)
            @test text(s * (10^k - 1)) == string(s * (10^k - 1))
        end
        @test text(big(2)^100) == string(big(2)^100)
        @test text('a') == "\"a\""
        @test text(:sym) == "\"sym\""
        @test text(green) == "\"green\""
        @test text(Date(2024, 1, 2)) == "\"2024-01-02\""
        @test text(DateTime(2024, 1, 2, 3, 4, 5)) == "\"2024-01-02T03:04:05\""
        @test text(Base.UUID("123e4567-e89b-12d3-a456-426614174000")) == "\"123e4567-e89b-12d3-a456-426614174000\""
    end

    @testset "floats read back as the same number" begin
        @test text(1.5) == "1.5"
        @test text(3.0) == "3.0"
        @test text(-0.0) == "-0.0"
        @test text(1.0e-7) == "1.0e-7"
        @test text(0.1f0) == "0.1"
        @test text(Float16(0.5)) == "0.5"
        @test text(1 // 4) == "0.25"
        @test text(big"0.5") == "0.5"
        @test text(pi) == string(Float64(pi))
        rng = Xoshiro(1)
        for x in (0.1, 1e22, 1e23, 5e-324, floatmax(), floatmin(), -floatmax(), 123456789.125, 1e15, 1e16, 1e-5, 1e-6)
            @test parse(Float64, text(x)) === x
            @test JSON.parse(text(x)) === x
        end
        doubles = filter(isfinite, reinterpret(Float64, rand(rng, UInt64, 20_000)))
        @test filter(x -> parse(Float64, text(x)) !== x || JSON.parse(text(x)) !== x, doubles) == []
        singles = filter(isfinite, reinterpret(Float32, rand(rng, UInt32, 5_000)))
        @test filter(x -> parse(Float32, text(x)) !== x, singles) == []
        for bad in (NaN, Inf, -Inf, NaN32, Inf32, Inf16, big"inf")
            @test_throws ArgumentError text(bad)
            @test_throws ArgumentError text((a = [1.0, bad],))
        end
    end

    @testset "string escaping" begin
        @test text("") == "\"\""
        @test text("plain") == "\"plain\""
        @test text("say \"hi\"") == "\"say \\\"hi\\\"\""
        @test text("a\\b") == "\"a\\\\b\""
        @test text("\b\t\n\f\r") == "\"\\b\\t\\n\\f\\r\""
        @test text("\0\x01\x1f") == "\"\\u0000\\u0001\\u001f\""
        @test text("\x7f") == "\"\x7f\""
        @test text("/") == "\"/\""
        @test text("café ☃ 😀 \u2028") == "\"café ☃ 😀 \u2028\""
        for b in 0x00:0x7f
            s = string("x", Char(b), "y")
            out = text(s)
            @test isascii(out)
            @test JSON.parse(out) == s
            @test (length(out) > 5) == (b < 0x20 || b == UInt8('"') || b == UInt8('\\'))
        end
        @test text(SubString("xx\"yy", 2, 4)) == "\"x\\\"y\""
        long = repeat("0123456789abcdef", 70_000)
        @test text(long) == "\"" * long * "\""
        @test JSON.parse(text(long * "\n" * long)) == long * "\n" * long
    end

    @testset "invalid UTF-8 becomes U+FFFD" begin
        @test text("a\xffb") == "\"a\ufffdb\""
        @test text("\xc3") == "\"\ufffd\""
        @test text("ok\xe2\x82") == "\"ok\ufffd\""
        @test text("\xed\xa0\x80") == "\"\ufffd\""
        @test text("\xc0\xaf\"") == "\"\ufffd\\\"\""
        @test text((k = "\xf0\x9f",)) == "{\"k\":\"\ufffd\"}"
        rng = Xoshiro(2)
        repaired(s) = map(c -> isvalid(c) ? c : '\ufffd', s)
        random = [String(rand(rng, UInt8, rand(rng, 0:24))) for _ in 1:3_000]
        @test filter(s -> !isvalid(text(s)) || JSON.parse(text(s)) != repaired(s), random) == []
        mostly_ascii = [String(rand(rng, vcat(0x00:0x7f, 0xc3, 0xa9), rand(rng, 0:40))) for _ in 1:3_000]
        @test filter(s -> !isvalid(text(Dict(s => s))) || JSON.parse(text(Dict(s => s))) != Dict(repaired(s) => repaired(s)), mostly_ascii) == []
    end

    @testset "objects" begin
        @test text((a = 1, b = "x")) == "{\"a\":1,\"b\":\"x\"}"
        @test text(NamedTuple()) == "{}"
        @test text(Empty()) == "{}"
        @test text(Point(1, 2.5)) == "{\"x\":1,\"y\":2.5}"
        @test text(Line(Point(0, 0.0), Point(1, 1.5), nothing, [:a, :b])) ==
              "{\"from\":{\"x\":0,\"y\":0.0},\"to\":{\"x\":1,\"y\":1.5},\"label\":null,\"tags\":[\"a\",\"b\"]}"
        @test back(Counter(3, true)) == Dict("n" => 3, "odd \"name\"" => true)
        @test text(Dict{String,Any}()) == "{}"
        @test text(Dict("a" => 1)) == "{\"a\":1}"
        @test text(Dict(:a => 1)) == "{\"a\":1}"
        @test text(Dict(7 => "x")) == "{\"7\":\"x\"}"
        @test text(Dict("k\n" => nothing)) == "{\"k\\n\":null}"
        @test back(Dict("a" => 1, "b" => [1, 2], "c" => Dict("d" => nothing))) == Dict("a" => 1, "b" => [1, 2], "c" => Dict("d" => nothing))
        @test text("a" => 1) == "{\"first\":\"a\",\"second\":1}"
        @test text(Celsius(21.5)) == "{\"unit\":\"C\",\"value\":21.5}"
        @test text([Celsius(1.0)]) == "[{\"unit\":\"C\",\"value\":1.0}]"
        @test_throws ArgumentError text(Dict(1.5 => 1))
        @test_throws ArgumentError text(Dict((1, 2) => 1))
    end

    @testset "arrays" begin
        @test text(Int[]) == "[]"
        @test text([1, 2, 3]) == "[1,2,3]"
        @test text(Any[1, "a", nothing, true, 1.5, [2], Dict("k" => 1), (z = 0,), :s]) == "[1,\"a\",null,true,1.5,[2],{\"k\":1},{\"z\":0},\"s\"]"
        @test text(()) == "[]"
        @test text((1,)) == "[1]"
        @test text((1, "a", nothing, 2.5)) == "[1,\"a\",null,2.5]"
        @test text(Set([4])) == "[4]"
        @test text(i * 2 for i in 1:3) == "[2,4,6]"
        @test text(1:3) == "[1,2,3]"
        @test text(view([1, 2, 3], 2:3)) == "[2,3]"
        @test text(Union{Int,Missing}[1, missing]) == "[1,null]"
        @test text([[1, 2], [3]]) == "[[1,2],[3]]"
        @test_throws ArgumentError text([1 2; 3 4])
    end

    @testset "values with no JSON form" begin
        @test_throws ArgumentError text(sin)
        @test_throws ArgumentError text((f = x -> x,))
        @test_throws ArgumentError text(Int)
        @test_throws ArgumentError text(Base)
        @test_throws ArgumentError text(stdout)
        @test_throws ArgumentError text(Ptr{Cvoid}(0))
    end

    @testset "agrees with JSON.jl" begin
        doc(n) = Dict("count" => n, "items" => [Dict("id" => i, "name" => "user$i", "email" => "user$i@example.com",
            "active" => iseven(i), "score" => i * 1.5, "tags" => ["admin", "reviewer"]) for i in 1:n])
        typed(n) = (count = n, items = [(id = i, name = "user$i", email = "user$i@example.com",
            active = iseven(i), score = i * 1.5, tags = ["admin", "reviewer"]) for i in 1:n])
        for n in (0, 1, 9, 440)
            @test back(doc(n)) == JSON.parse(JSON.json(doc(n)))
            @test back(typed(n)) == JSON.parse(JSON.json(doc(n)))
            @test text(typed(n)) == JSON.json(typed(n))
        end
        parsed = JSON.parse("""{"a":[1,2.5,"x",null,true,{"b":{"c":[]}}],"d":"é\\n","e":-1e-3}""")
        @test back(parsed) == parsed
        mixed = (id = 7, name = "Ada \"the\" first\n", tags = ["a", "b"], score = 1.5, pair = (1, 2.0), none = nothing, when = Date(2024, 1, 2))
        @test text(mixed) == JSON.json(mixed)
    end

    @testset "sizehint" begin
        x = (items = collect(1:5000),)
        @test text(x; sizehint = 1) == text(x) == text(x; sizehint = 1 << 20)
        @test length(Facil.json_bytes([1]; sizehint = 4096)) == 3
        @test_throws ArgumentError Facil.json_bytes(1; sizehint = -1)
    end

    @testset "json_response" begin
        res = json_response((a = 1,))
        @test res isa Response{Vector{UInt8}}
        @test status(res) == StatusCodes.OK
        @test body(res) == b"{\"a\":1}"
        @test headers(res)["content-type"] == "application/json"
        @test length(headers(res)) == 1
        res = json_response([1, 2]; status = StatusCodes.CREATED, headers = [header.LOCATION => "/x", "x-id" => "7"])
        @test status(res) == StatusCodes.CREATED
        @test headers(res)["location"] == "/x" && headers(res)["x-id"] == "7" && headers(res)["content-type"] == "application/json"
        @test status(json_response(nothing; status = 404)) == StatusCodes.NOT_FOUND
        res = json_response((a = 1,); headers = [header.CONTENT_TYPE => "application/problem+json"])
        @test headers(res)["content-type"] == "application/problem+json" && length(headers(res)) == 1
        @test body(json_response(nothing)) == b"null"
        @test_throws ArgumentError json_response(NaN)
    end

    @testset "through a server" begin
        for inline in (true, false)
            server = serve!("127.0.0.1", 0; inline) do req
                p = path(uri(req))
                p == "/doc" ? json_response((count = 2, items = [(id = i, name = "user$i", ok = iseven(i)) for i in 1:2])) :
                p == "/big" ? json_response([(i = i, s = "é\"$i\"") for i in 1:20_000]) :
                p == "/missing" ? json_response((error = "not found",); status = StatusCodes.NOT_FOUND, headers = ["x-reason" => "test"]) :
                p == "/nan" ? json_response((x = NaN,)) :
                Response(StatusCodes.NOT_FOUND)
            end
            try
                url = "http://127.0.0.1:$(port(server))"
                out = curl("-i", url * "/doc")
                @test startswith(out, "HTTP/1.1 200")
                @test occursin(r"content-type: ?application/json\r\n"i, out)
                @test endswith(out, "\r\n\r\n{\"count\":2,\"items\":[{\"id\":1,\"name\":\"user1\",\"ok\":false},{\"id\":2,\"name\":\"user2\",\"ok\":true}]}")
                @test occursin(r"content-length: ?90\r\n"i, out)
                big = JSON.parse(curl(url * "/big"))
                @test length(big) == 20_000 && big[20_000] == Dict("i" => 20_000, "s" => "é\"20000\"")
                out = curl("-i", url * "/missing")
                @test startswith(out, "HTTP/1.1 404") && occursin(r"x-reason: ?test\r\n"i, out) && endswith(out, "{\"error\":\"not found\"}")
                @test startswith(curl("-i", url * "/nan"), "HTTP/1.1 500")
            finally
                close(server)
            end
        end
    end
end

end
