@testset "method::test_method_eq" begin
    @test Methods.GET == Methods.GET
    @test Methods.GET == "GET"
    @test "GET" == Methods.GET
    @test Methods.GET != Methods.POST
end

@testset "method::test_invalid_method" begin
    @test_throws InvalidMethod HTTPMethod("")
    @test_throws InvalidMethod HTTPMethod(UInt8[])
    @test_throws InvalidMethod HTTPMethod([0xc0])
    @test_throws InvalidMethod HTTPMethod([0x10])
    @test tryparse(HTTPMethod, "") === nothing
    @test tryparse(HTTPMethod, UInt8[]) === nothing
    @test tryparse(HTTPMethod, [0xc0]) === nothing
    @test tryparse(HTTPMethod, [0x10]) === nothing
end

@testset "method::test_is_idempotent" begin
    for m in (Methods.OPTIONS, Methods.GET, Methods.PUT, Methods.DELETE, Methods.HEAD, Methods.TRACE, Methods.QUERY)
        @test is_idempotent(m)
    end
    for m in (Methods.POST, Methods.CONNECT, Methods.PATCH)
        @test !is_idempotent(m)
    end
end

@testset "method::test_extension_method" begin
    @test HTTPMethod("WOW") == "WOW"
    @test HTTPMethod("wOw!!") == "wOw!!"
    long = "This_is_a_very_long_method.It_is_valid_but_unlikely."
    @test HTTPMethod(long) == long
    @test HTTPMethod(fill(UInt8('A'), 15)) == HTTPMethod("A"^15)
    @test HTTPMethod(fill(UInt8('A'), 16)) == HTTPMethod("A"^16)
end

@testset "method::test_extension_method_chars" begin
    for c in "!#\$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
        @test HTTPMethod(string(c)) == string(c)
    end
end

@testset "method::doc examples" begin
    @test Methods.GET == HTTPMethod(b"GET")
    @test is_idempotent(Methods.GET)
    @test as_str(Methods.POST) == "POST"
end
