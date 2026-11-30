@testset "error::inner_error_is_invalid_status_code" begin
    e = try
        StatusCode(6666)
        nothing
    catch ex
        ex
    end
    @test e !== nothing
    err = HTTPTypes.Error(e)
    ie = HTTPTypes.get_ref(err)
    @test !(ie isa InvalidHeaderValue)
    @test ie isa InvalidStatusCode
    @test err isa HTTPError
end

@testset "error: wrapper behaviour" begin
    for (inner, msg) in ((InvalidMethod(), "invalid HTTP method"),
                         (InvalidStatusCode(), "invalid status code"),
                         (InvalidHeaderName(), "invalid HTTP header name"),
                         (InvalidHeaderValue(), "failed to parse header value"),
                         (MaxSizeReached(), "max size reached"))
        err = HTTPTypes.Error(inner)
        @test HTTPTypes.get_ref(err) === inner
        @test sprint(showerror, err) == msg
    end
    u = try
        Uri("")
    catch ex
        ex
    end
    @test HTTPTypes.get_ref(HTTPTypes.Error(u)) isa InvalidUri
    @test sprint(showerror, HTTPTypes.Error(u)) == sprint(showerror, u)
    err = HTTPTypes.Error(InvalidMethod())
    @test HTTPTypes.Error(err) === err
    @test convert(HTTPTypes.Error, InvalidStatusCode()) isa HTTPTypes.Error
    @test sprint(show, err) == "HTTPTypes.Error(InvalidMethod())"
    @test !isdefined(Main, :Error) || Main.Error !== HTTPTypes.Error
    @test_throws HTTPTypes.Error throw(HTTPTypes.Error(InvalidUriParts(InvalidUri(:SchemeMissing))))
end
