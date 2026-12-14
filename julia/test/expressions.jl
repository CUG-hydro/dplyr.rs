@testset "query argument normalization" begin
    call = :(mutate(delta=high - low; by=site))
    positional = :(mutate(delta=high - low, by=site))
    @test (@inferred TableAlgebra.query_calls(call)) == TableAlgebra.query_calls(Expr(:block, call))
    @test (@inferred TableAlgebra.ordered_args(call)) == positional.args[2:end]
end

using TableAlgebra: Mutation, query_compare
using Statistics: mean

macro test_expression(rhs)
    TableAlgebra.expression_mutation(:result, rhs)
end

@testset "reusable column expressions" begin
    df = DataFrame(g=["a", "b", "a", "b"], x=[2, missing, 5, 4], y=[3, 1, 2, 5], z=[1., 2., 3., 4.])
    first_formula = @test_expression (x - y) * (z + 1) + x * x
    second_formula = @test_expression y - mean(abs(z - 3))
    @test first_formula.f isa TableAlgebra.ColumnProgram
    @test typeof(first_formula.f) === typeof(second_formula.f)
    @test first_formula.inputs == [:x, :y, :z]
    @test isequal(first_formula(df.x, df.y, df.z), (df.x .- df.y) .* (df.z .+ 1) .+ df.x .* df.x)
    @test second_formula(df.y, df.z) == df.y .- mean(abs.(df.z .- 3))

    result = @dplyr df |> group_by(g) |>
        mutate(score=(y - minimum(abs(y - 3))) * (z + 1), filled=coalesce(x, 0) + sum(skipmissing(x))) |>
        ungroup()
    @test result.score == [6., -3., 8., 15.]
    @test result.filled == [9, 4, 12, 8]
    @test (@dplyr df mutate(a=y - mean(abs(z - 3)))).a == second_formula(df.y, df.z)
    @test isempty((@dplyr df[1:0, :] mutate(a=(x - y) * (z + 1))).a)
    nan = DataFrame(x=[missing, NaN, 2.])
    cmp = @test_expression if_else(x > 1, :high, :low, :unknown)
    @test cmp.f isa TableAlgebra.ColumnProgram
    @test (@dplyr nan mutate(a=if_else(x > 1, :high, :low, :unknown))).a == [:unknown, :unknown, :high]

    let (+) = (-)
        overridden = @test_expression (y + 1) + y
        @test !(overridden.f isa TableAlgebra.ColumnProgram)
        @test (@dplyr df mutate(a=(y + 1) + y)).a == fill(-1, nrow(df))
    end
    let minimum = maximum
        @test (@dplyr df mutate(a=y - minimum(y + 1))).a == df.y .- 6
    end
    let (+) = Base.:+
        change_operator(y) = ((+) = (-); y)
        @test (@dplyr df mutate(b=change_operator(y), a=b + y)).a == zeros(Int, nrow(df))
        (+) = Base.:+
        @test (@dplyr df mutate(b=change_operator(y), a=(b + 1) + y)).a == fill(-1, nrow(df))
    end
    calls = Int[]
    custom(y; shift) = (push!(calls, first(y)); y .+ shift)
    shift = 2
    opaque = @test_expression 2 * custom(y; shift=shift)
    @test !(opaque.f isa TableAlgebra.ColumnProgram)
    @test isempty(calls)
    @test (@dplyr df mutate(a=2 * custom(y; shift=shift))).a == 2 .* (df.y .+ shift)
    @test calls == [3]
end

@testset "consecutive mutations" begin
    copies = 2048
    df = repeat(DataFrame(g=[1, 2, 1], x=[2, 4, 6], y=[3, 1, 2]), copies)
    original = copy(df)
    out = @dplyr df |> mutate(a=x+y, x=a-y) |> mutate(b=abs(x-a)) |> mutate(c=a+b)
    @test out.c == repeat([8, 6, 10], copies)
    @test all(!Base.mightalias(df[!, k], out[!, k]) for k in propertynames(df))
    @test (@dplyr df |> mutate(a=x+y) |> mutate(b=a*2) |> summarise(s=sum(b))).s == [36 * copies]

    # A callable can change the input even before the first row is evaluated.
    let source = copy(df)
        resolve() = (source.x .= 0; identity)
        got = @dplyr source |> mutate(a=x+y) |> mutate(b=resolve()(x))
        @test got.b == df.x && all(iszero, source.x)
    end
    let source = copy(df), (+) = (a, b) -> (source.y .= 0; a - b)
        got = @dplyr source |> mutate(a=x+y) |> mutate(b=y*2)
        @test got.a == df.x .- df.y && got.b == 2 .* df.y
    end
    fail(x) = (x .= 0; error("stop"))
    @test_throws ErrorException (@dplyr df |> mutate(a=x+y) |> mutate(b=fail(x)))
    @test df == original

    grouped = groupby(df, :g)
    got = @dplyr grouped |> mutate(g=g*0) |> mutate(s=sum(x))
    @test groupcols(got) == [:g] && all(==(12 * copies), parent(got).s)
    tagged = metadata!(copy(df), "source", "obs"; style=:note)
    colmetadata!(tagged, :y, "unit", "m"; style=:note)
    got = @dplyr tagged |> mutate(a=x+y) |> mutate(b=a*2)
    @test metadata(got, "source") == "obs" && colmetadata(got, :y, "unit") == "m"
end

@testset "mutate replaces a column without sharing inputs" begin
    df = DataFrame(x=-4096:4095, y=ones(8192))
    df[!, :alias] = df.x
    out = @dplyr mutate(df, x=x + y)
    @test out == DataFrame(x=df.x .+ df.y, y=df.y, alias=df.x)
    @test all(c -> out[!, c] !== df[!, c], propertynames(df))
    @test (@dplyr mutate(df, x=(x - y) * 2)).x == (df.x .- df.y) .* 2
    @test_throws DomainError @dplyr mutate(df, x=sqrt(x))

    reset!(x) = fill!(x, 0)
    @test all(isone, (@dplyr mutate(df, x=reset!(x) + y)).x)
    @test df.x == -4096:4095

    metadata!(df, "source", "raw"; style=:note)
    colmetadata!(df, :x, "units", "kg"; style=:note)
    measured = @dplyr mutate(df, x=abs(x))
    @test metadata(measured, "source") == "raw"
    @test colmetadata(measured, :x, "units") == "kg"
end

struct FilterRank <: Real
    rank::Int
end

Base.:(==)(x::FilterRank, y::FilterRank) = x.rank == y.rank ? missing : x.rank > y.rank

@testset "column-to-column filters" begin
    k = Int64(1) << 53
    df = DataFrame(id=1:7, g=["a", "b", "a", "b", "a", "b", "a"],
                   x=Union{Missing,Int64}[1, k + 1, 3, missing, 4, 5, 6],
                   y=Union{Missing,Float64}[1, k, 4, 0, NaN, missing, Inf])
    @test (@dplyr df filter(x == y)).id == [1]
    @test (@dplyr df filter(x != y)).id == [2, 3, 7]
    @test (@dplyr df filter(x < y)).id == [3, 7]
    @test (@dplyr df filter(x <= y)).id == [1, 3, 7]
    @test (@dplyr df filter(x > y)).id == [2]
    @test (@dplyr df filter(x >= y)).id == [1, 2]
    @test (@dplyr df filter(y != x)).id == [2, 3, 7]
    @test (@dplyr df filter(y == y)).id == [1, 2, 3, 4, 7]
    @test (@dplyr df filter(x > 9007199254740992.0, y != 0)).id == [2]
    @test (@dplyr df filter(x > 0, y != 0, x < 7)).id == [1, 3, 7]
    let (>) = (x, k) -> x < k
        @test isequal((@dplyr df filter(x > 4, y != 0)).id, [1, 3])
    end
    @test isequal((@dplyr df[1:0, :] filter(x == y)), df[1:0, :])

    floats = DataFrame(x=[0.0, NaN, 2.0], y=[-0.0, 2.0, NaN])
    @test (@dplyr floats filter(x == y)) == floats[1:1, :]
    @test isempty(@dplyr floats filter(x != y))
    @test (@dplyr df filter(y == NaN)).id == Int[]
    let (==) = (x, y) -> x > y
        @test isequal((@dplyr df filter(x == y)).id, [2])
    end
    let (==) = (x, y) -> 1
        @test_throws ArgumentError @dplyr df filter(x == y)
    end
    ranks = DataFrame(x=FilterRank.([1, 2, 3]), y=FilterRank.([1, 3, 2]), id=1:3)
    @test (@dplyr ranks filter(x == y)).id == [3]

    grouped = @dplyr df |> group_by(g; drop=false) |> filter(x != y)
    @test groupcols(grouped) == [:g]
    @test !TableAlgebra.drop_policy(grouped)
    @test parent(grouped).id == [2, 3, 7]
    @test (@dplyr df filter(x != y; by=g)).id == [2, 3, 7]
    let (==) = (x, y) -> false
        first_group(x, y) = ((==) = (x, y) -> false; true)
        (==) = first_group
        @test isequal(parent(@dplyr df |> group_by(g) |> filter(x == y)).id, [1, 3, 7])
    end
end

@testset "unary predicate filters" begin
    df = DataFrame(id=1:7, g=["b", "b", "a", "b", "a", "a", "b"],
                   x=Union{Missing,Float64}[missing, NaN, -Inf, 0.0, 1.0, Inf, NaN])
    @test (@dplyr df filter(ismissing(x))).id == [1]
    @test (@dplyr df filter(!ismissing(x))).id == [2, 3, 4, 5, 6, 7]
    @test (@dplyr df filter(isnan(x))).id == [2, 7]
    @test (@dplyr df filter(!isnan(x))).id == [3, 4, 5, 6]
    @test (@dplyr df filter(isfinite(x))).id == [4, 5]
    @test (@dplyr df filter(!isfinite(x))).id == [2, 3, 6, 7]
    @test (@dplyr df filter(isinf(x))).id == [3, 6]
    @test (@dplyr df filter(!isinf(x))).id == [2, 4, 5, 7]
    @test isempty(@dplyr df[1:0, :] filter(!isnan(x)))
    @test (@dplyr view(df, [6, 1, 5, 2], :) filter(!isnan(x))).id == [6, 5]
    @test (@dplyr df filter(!isnan(x), !isinf(x))).id == [4, 5]
    @test (@dplyr df filter(id > 2, !ismissing(x), isfinite(x))).id == [4, 5]
    @test isempty(@dplyr df[1:0, :] filter(id > 2, !ismissing(x)))
    @test (@dplyr df filter(!isnan(x); by=g)).id == [3, 4, 5, 6]

    seen = Int[]
    record(ids) = (append!(seen, ids); ids .< 5)
    @test (@dplyr df filter(id > 2, record(id), !ismissing(x))).id == [3, 4]
    @test seen == df.id
    @test_throws ArgumentError (@dplyr df filter(id < 0, x .+ 1))

    metadata!(df, "source", "test"; style=:note)
    colmetadata!(df, :x, "units", "kg"; style=:note)
    filtered = @dplyr df filter(id > 0, isfinite(x))
    @test metadata(filtered, "source") == "test"
    @test colmetadata(filtered, :x, "units") == "kg"
    filtered.x[1] = 2.0
    @test df.x[4] == 0.0
    grouped = @dplyr df |> group_by(g; drop=false) |> filter(!isnan(x))
    @test groupcols(grouped) == [:g]
    @test !TableAlgebra.drop_policy(grouped)
    @test parent(grouped).id == [3, 4, 5, 6]
    @test parent(@dplyr df |> group_by(g) |> filter(n() == 3, !isnan(x))).id == [3, 5, 6]

    let isnan = ismissing
        @test (@dplyr df filter(!isnan(x))).id == [2, 3, 4, 5, 6, 7]
        @test (@dplyr df filter(id > 1, isnan(x))).id == Int[]
    end
    let (!) = identity
        @test (@dplyr df filter(!isnan(x))).id == [2, 7]
        @test (@dplyr df filter(id > 1, !isnan(x))).id == [2, 7]
    end
    let ismissing = Base.ismissing
        function rebind(ids)
            ismissing = x -> x === 0.0
            ids .> 1
        end
        @test (@dplyr df filter(rebind(id), ismissing(x))).id == [4]
    end
    text = DataFrame(x=["a", missing, "b"])
    @test (@dplyr text filter(!ismissing(x))).x == ["a", "b"]
    @test (@dplyr text filter(!ismissing(x), x != "a")).x == ["b"]
end

@testset "column expressions" begin
    df = DataFrame(g=["b", "a", "b", "a", "b"], x=[1, 2, 3, 4, missing], y=[10, 20, 30, 40, 50])
    sums = @dplyr mutate(df, total=x + y, twice=x + x)
    @test isequal(sums.total, df.x .+ df.y)
    @test isequal(sums.twice, df.x .+ df.x)
    bound = 1
    allowed = [2, 4]
    @test (@dplyr df filter(!!bound < x <= 4, x in !!allowed)) == df[[2, 4], :]
    @test isequal((@dplyr df filter(x > 3 || ismissing(x))).x, [4, missing])
    @test (@dplyr df filter(startswith(g, "b") && x .< 3)) == df[[1], :]
    @test (@dplyr df filter(false)) == df[1:0, :]
    @test_throws ArgumentError @dplyr df filter(x .+ 1)
    @test_throws ArgumentError @dplyr df filter(!![true])
    @test (@dplyr df |> group_by(g) |> filter(x > sum(skipmissing(x)) / length(collect(skipmissing(x)))) |> ungroup()) ==
        df[[3, 4], :]
    @test (@dplyr df |> filter(g == "a") |> mutate(t=x * y + 1) |> summarize(total=maximum(t) - minimum(t))) ==
        DataFrame(total=[120])
    @test (@dplyr df transmute(label=g, k=2, value=coalesce(x, 0) + y)) ==
        DataFrame(label=df.g, k=fill(2, 5), value=[11, 22, 33, 44, 50])
    t = @dplyr df |> group_by(g) |> transmute(across(starts_with("y"), sum, names="{col}_sum"), shifted=y - x)
    @test groupcols(t) == [:g]
    @test isequal(parent(t), DataFrame(g=df.g, y_sum=[90, 60, 90, 60, 90], shifted=[9, 18, 27, 36, missing]))
    @test (@dplyr df summarize(total=sum(skipmissing(x)) + sum(y))) == DataFrame(total=[160])

    labels = @dplyr df transmute(a=if_else(x > 2, "hi", "lo", "NA"),
                                b=case_when(x > 2 => "hi", x < 2 => "lo", true => "other"))
    @test labels.a == ["lo", "lo", "hi", "hi", "NA"]
    @test labels.b == ["lo", "other", "hi", "hi", "other"]
    text = DataFrame(x=["1.9", "-2.1", "bogus", missing, "9223372036854775808"])
    fixed = @dplyr text transmute(a=as_integer(x), b=as_float(x), c=as_string(replace_missing(a, 0)))
    @test isequal(fixed.a, [1, -3, missing, missing, missing])
    @test isequal(fixed.b[1:4], [1.9, -2.1, missing, missing])
    @test fixed.c == ["1", "-3", "0", "0", "0"]
    @test isequal((@dplyr df transmute(a=missing_if(x, 1))).a, [missing, 2, 3, 4, missing])

    windows = parent(@dplyr df |> group_by(g) |> transmute(l=lag(y), r=lead(y, 1; default=0), bin=ntile(x, 3)))
    @test isequal(windows.l, [missing, missing, 10, 20, 30])
    @test windows.r == [30, 40, 50, 0, 0]
    @test isequal(windows.bin, [1, 1, 2, 2, missing])
    numbered = parent(@dplyr df |> group_by(g) |> transmute(i=row_number(), nr=n(), scaled=y / n()))
    @test numbered.i == [1, 1, 2, 2, 3]
    @test numbered.nr == [3, 2, 3, 2, 3]
    @test numbered.scaled == df.y ./ numbered.nr
    @test (@dplyr df |> group_by(g) |> filter(row_number() == n()) |> ungroup()).y == [40, 50]
    @test (@dplyr df |> group_by(g) |> summarize(doubled=n() * 2)).doubled == [4, 6]
    @test size(@dplyr DataFrame() transmute(i=row_number())) == (0, 1)

    measured = DataFrame(x=[-2., 3.])
    colmetadata!(measured, :x, "units", "kg"; style=:note)
    magnitude = @dplyr mutate(measured, x=abs(x))
    rows = @dplyr mutate(measured, x=n())
    @test colmetadata(magnitude, :x, "units") == "kg"
    @test colmetadata(rows, :x, "units", nothing) === nothing
    @test measured.x == [-2., 3.]
end
