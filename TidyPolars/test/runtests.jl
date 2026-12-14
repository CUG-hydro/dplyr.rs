using Test, DataFrames, TableAlgebra, TidyPolars

@testset "native backend registration" begin
    @test TableAlgebra.native_ready()
end

@testset "native input preparation" begin
    df = DataFrame(k=["界", missing, "a", "界", missing], j=["x", "b", "z", "a", "b"], Q=[20., 16., 30., 19., NaN])
    keys = group_key(df.k)
    roots = Any[]
    input, levels = TidyPolars.prepare(keys, true, roots)
    @test only(roots) === keys.codes && input.data == pointer(keys.codes)
    @test levels === keys.levels
    @test_throws ArgumentError TidyPolars.prepare(keys, false, Any[])
    roots = Any[]
    input, _ = TidyPolars.prepare(df.Q, false, roots)
    @test only(roots) === df.Q && input.data == pointer(df.Q)
end

@testset "native string ranking" begin
    keys = ["b", "a", "b"]
    @test_throws DimensionMismatch TidyPolars.native_string_ranks(keys, Int64[])
    @test_throws MethodError TidyPolars.native_string_ranks(keys, zeros(Int32, length(keys)))
end

@testset "encode only candidate string keys" begin
    df = DataFrame(x=zeros(5000), k=fill!(Vector{Union{String,Missing}}(undef, 5000), "unused"),
                   j=fill("unused", 5000))
    df.x[1:6] = [NaN, -Inf, 15.0, nextfloat(15.0), Inf, 80.0]
    df.k[4:6] = ["界", missing, "a"]
    df.j[4:6] = ["b", "a", "a"]
    code = quote
        filter(x > 15)
        group_by(k, j)
        summarise(rows = n())
    end
    names, steps, _ = TableAlgebra.plan(code)
    @test TidyPolars.key_candidates(df, names, steps) == [4, 5, 6]
    grouped(d) = @dplyr d begin
        filter(x > 15)
        filter(x < 100.0)
        group_by(k, j)
        summarise(rows = n())
    end
    encoded = DataFrame(x=df.x, k=group_key(df.k), j=group_key(df.j); copycols=false)
    @test isequal(grouped(df), grouped(encoded))
    @test isequal(grouped(df).k, ["a", "界"])
    @test isnothing(TidyPolars.key_candidates(encoded, names, steps))
    empty = @dplyr df begin
        filter(x > 15.5)
        filter(x < 0)
        group_by(k, j)
        summarise(rows = n())
    end
    @test isempty(empty)
    df.x .= 15.0
    @test isempty(grouped(df))
    df.x .= 80.0
    @test isnothing(TidyPolars.key_candidates(df, names, steps))
end

@testset "native execution matches Julia" begin
    df = DataFrame(site=["B", "A", "A", "B", "A", "C"], Q=[20., 16., 30., 19., NaN, 15.])
    native = @dplyr df begin
        filter(Q > 15)
        group_by(site)
        summarise(Q_mean = mean(Q), count = n())
    end
    julia = @dplyr julia_only=true df begin
        filter(Q > 15)
        group_by(site)
        summarise(Q_mean = mean(Q), count = n())
    end
    @test isequal(native, julia)
    # The native reducer accepts only Int64 and Float64 columns.
    @test_throws ArgumentError (@dplyr DataFrame(x=Int32[1]) summarize(total = sum(x)))
    for x in (Int64[], Float64[], Union{Missing,Int64}[1, 2], [NaN, missing, 2.0])
        d = DataFrame(; x)
        native = @dplyr d summarise(rows = n(), total = sum(x), m = mean(x),
            clean = sum(x, na_rm = true), lo = minimum(x, na_rm = true))
        julia = @dplyr julia_only=true d summarise(rows = n(), total = sum(x), m = mean(x),
            clean = sum(x, na_rm = true), lo = minimum(x, na_rm = true))
        @test isequal(native, julia)
    end
end

@testset "native grouped mutate keeps groups" begin
    df = DataFrame(g=["b", "a", "b"], x=[1., 2., 3.])
    native = @dplyr df |> group_by(g) |> mutate(y = sum(x))
    julia = @dplyr julia_only=true df |> group_by(g) |> mutate(y = sum(x))
    @test native isa GroupedDataFrame && DataFrames.groupcols(native) == [:g]
    @test parent(native) == parent(julia)
end

@testset "native macro expansion" begin
    df = DataFrame(species=["droid", missing, "droid", missing, "human"], fleet=[2, 1, 2, 1, 1])
    expanded = macroexpand(@__MODULE__, :(@dplyr df |> group_by(fleet) |> summarise(rows = n()) |> arrange(rows)))
    has_ref(x, ref) = x === ref
    has_ref(x::Expr, ref) = any(a -> has_ref(a, ref), x.args)
    @test has_ref(expanded, GlobalRef(TableAlgebra, :run_plan))
    @test !has_ref(expanded, GlobalRef(TableAlgebra, :group_table))
end

include("native_segments.jl")
