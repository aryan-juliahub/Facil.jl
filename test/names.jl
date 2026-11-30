# Every HTTPTypes name that Facil re-exports is the HTTPTypes binding itself,
# and the API pages, the exports and the `public` names agree.

module NamesTests

using Test, Facil, HTTPTypes

const HAS_PUBLIC = isdefined(Base, :ispublic)
exported(m::Module) = filter(n -> n !== nameof(m) && (!HAS_PUBLIC || Base.isexported(m, n)), names(m))
public_only(m::Module) = HAS_PUBLIC ? filter(n -> n !== nameof(m) && !Base.isexported(m, n), names(m)) : Symbol[]

# The entries of every `@docs` block under docs/src/api, as (module, name);
# the module is `nothing` for a name written bare.
function documented()
    out = Tuple{Union{Symbol,Nothing},Symbol}[]
    for (root, _, files) in walkdir(joinpath(@__DIR__, "..", "docs", "src", "api")), f in files
        endswith(f, ".md") || continue
        inblock = false
        for line in eachline(joinpath(root, f))
            if startswith(line, "```")
                inblock = startswith(line, "```@docs")
            elseif inblock && !isempty(strip(line))
                m = match(r"^(?:(\w+)\.)?(@?[\w!]+)", strip(line))
                push!(out, (m[1] === nothing ? nothing : Symbol(m[1]), Symbol(m[2])))
            end
        end
    end
    out
end

@testset "re-exported HTTPTypes names" begin
    shared = intersect(exported(Facil), exported(HTTPTypes))
    @test :drain! in shared
    @test isempty([n for n in shared if getfield(Facil, n) !== getfield(HTTPTypes, n)])
    @test issubset(exported(HTTPTypes), exported(Facil))
    @test isempty(intersect(public_only(HTTPTypes), exported(Facil)))
    m = HeaderMap{HeaderValue}()
    insert!(m, header.ACCEPT, HeaderValue("text/plain"))
    @test length(collect(drain!(m))) == 1
    @test isempty(m)
end

@testset "documented names are exported or public" begin
    docs = documented()
    @test length(docs) > 150
    bare = Set(n for (m, n) in docs if m === nothing)
    facil = Set(n for (m, n) in docs if m === :Facil)
    http = Set(n for (m, n) in docs if m === :HTTPTypes)

    @test isempty(setdiff(bare, exported(Facil), [:Facil, :HTTPTypes]))
    @test isempty(setdiff(exported(Facil), bare, [:HTTPTypes]))
    @test all(n -> isdefined(Facil, n), facil)
    @test all(n -> isdefined(HTTPTypes, n), http)
    @test isempty(intersect(facil, exported(Facil)))
    if HAS_PUBLIC
        @test Set(public_only(Facil)) == facil
        @test Set(public_only(HTTPTypes)) == setdiff(http, exported(HTTPTypes))
        @test Base.ispublic(Facil, :sleep) && !Base.isexported(Facil, :sleep)
        @test Base.ispublic(HTTPTypes, :Error) && !Base.isexported(HTTPTypes, :Error)
    else
        @test :sleep ∉ names(Facil) && :Error ∉ names(HTTPTypes)
    end
end

end
