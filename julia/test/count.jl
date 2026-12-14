using Test, DataFrames, CategoricalArrays
using TableAlgebra: count_rows

@testset "count rows" begin
    df = DataFrame(g=[2, 1, 2, 1], x=["a", "a", "b", "a"], n=1:4)
    @test count_rows(df, Symbol[], Symbol[]) == DataFrame(n=[4])
    @test (@dplyr df tally()) == DataFrame(n=[4])
    @test (@dplyr df summarize(rows=n())) == DataFrame(rows=[4])
    @test (@dplyr df |> group_by(g) |> tally(wt=n, name="total") |> ungroup()) ==
        DataFrame(g=[1, 2], total=[6, 4])
    @test count_rows(df[Int[], :], Symbol[], Symbol[]) == DataFrame(n=[0])
    @test count_rows(df[Int[], :], [:g], Symbol[]; drop=false) == DataFrame(g=Int[], n=Int[])

    keys, added = [:g], [:x, :g]
    @test count_rows(df, keys, added) == DataFrame(g=[1, 2, 2], x=["a", "a", "b"], n=[2, 1, 1])
    @test (keys, added) == ([:g], [:x, :g])
    @test count_rows(df, [:g], Symbol[]; name="rows") == DataFrame(g=[1, 2], rows=[2, 2])
    @test count_rows(df, [:g], Symbol[]; name=:g) == DataFrame(g=[2, 2])
    @test df.g == [2, 1, 2, 1]

    conflicts = DataFrame(n=[1, 1, 2], nn=[1, 1, 1], nnn=[4, 5, 6])
    @test count_rows(conflicts, [:n], [:nn]) == DataFrame(n=[1, 2], nn=[1, 1], nnn=[2, 1])
end

@testset "weighted and sorted counts" begin
    ints = DataFrame(k=["b", "a", "b", "b"], g=[1, missing, 2, 1], w=[7, 3, 4, -7])
    @test isequal(count_rows(ints, [:k], [:g]; wt=:w),
                  DataFrame(k=["a", "b", "b"], g=[missing, 1, 2], n=[3, 0, 4]))
    @test count_rows(ints[1:0, :], [:k], [:g]; wt=:w).n == Int[]

    df = DataFrame(g=[3, 1, 2, 1, 2, 3, 3, 4, 4],
                   w=[2.0, missing, NaN, NaN, 2.0, missing, NaN, -Inf, Inf])
    @test isequal(count_rows(df, Symbol[], [:g]; wt=:w), DataFrame(g=1:4, n=[0.0, 2.0, 2.0, NaN]))
    @test isequal(count_rows(df, Symbol[], [:g]; wt=:w, sort=true),
                  DataFrame(g=[2, 3, 1, 4], n=[2.0, 2.0, 0.0, NaN]))
    @test count_rows(view(df, [2, 3, 5], :), [:g], Symbol[]; wt=:w) == DataFrame(g=[1, 2], n=[0.0, 2.0])
    @test count_rows(df[1:7, :], Symbol[], Symbol[]; wt=:w) == DataFrame(n=[4.0])
    empty = count_rows(df[Int[], :], Symbol[], Symbol[]; wt=:w)
    @test empty.n == [0.0] && eltype(empty.n) === Float64
    @test count_rows(df, Symbol[], [:g]; sort=true) == DataFrame(g=[3, 1, 2, 4], n=[3, 2, 2, 2])
end

@testset "compact mixed count keys" begin
    lo = typemin(Int64)
    df = DataFrame(k=["b", "a", "b", "a", "a", "b"],
                   j=lo .+ [2, 2, 0, 2, 2, 2], w=[4, 2, -2, 5, -7, -1])
    labels = [:k, :j]
    @test !isnothing(TableAlgebra.count_codes(df, labels))
    @test (@dplyr df count(k, j; wt=w)) == DataFrame(k=["a", "b", "b"], j=[lo+2, lo, lo+2], n=[0, -2, 3])
    @test (@dplyr julia_only=true df count(j, k; wt=w, sort=true)) ==
        DataFrame(j=[lo+2, lo+2, lo], k=["b", "a", "b"], n=[3, 0, -2])
    df.j[1] = typemax(Int64)
    @test isnothing(TableAlgebra.count_codes(df, labels))
    @test (@dplyr df count(k, j; wt=w)).n == [0, -2, -1, 4]

    for keys in (["zzzzzz", "aaaaaa", "zzzzzz"], ["a\0", "a", "a\0"])
        data = DataFrame(k=keys)
        @test isnothing(TableAlgebra.count_codes(data, [:k]))
        @test (@dplyr data count(k)) == DataFrame(k=sort(unique(keys)), n=[1, 2])
    end
    data = DataFrame(k=["ê", "é", "ê"])
    @test TableAlgebra.count_codes(data, [:k]) == ([1, 0, 1], 2)
end

@testset "count categorical groups with drop=false" begin
    df = DataFrame(f=categorical(["b", "b", missing]; levels=["b", "c", "a"]),
                   g=["b", missing, "a"], w=[2.0, NaN, missing])
    observed = count_rows(df, Symbol[], [:f]; drop=true)
    @test isequal(observed.f, ["b", missing])
    @test observed.n == [2, 1]

    complete = count_rows(df, [:f], [:g]; wt=:w, drop=false)
    @test isequal(complete.f, ["b", "b", "c", "a", missing])
    @test isequal(complete.g, ["b", missing, missing, missing, "a"])
    @test complete.n == [2.0, 0.0, 0.0, 0.0, 0.0]
    @test levels(complete.f) == ["b", "c", "a"]
    @test isequal(count_rows(view(df, :, :), [:f], [:g]; wt=:w, drop=false), complete)

    reversed = count_rows(df, [:g], [:f]; drop=false, sort=true)
    @test isequal(reversed.g, ["a", "b", missing, "a", "a", "a", "b", "b", missing, missing])
    @test isequal(reversed.f, [missing, "b", "b", "b", "c", "a", "c", "a", "c", "a"])
    @test reversed.n == [1, 1, 1, 0, 0, 0, 0, 0, 0, 0]

    empty = DataFrame(f=df.f[Int[]], g=Int[], h=categorical(String[]; levels=["y", "x"]))
    all_empty = count_rows(empty, Symbol[], [:g, :f, :h]; drop=false)
    @test all(ismissing, all_empty.g) && length(all_empty.g) == 6
    @test all_empty.f == ["b", "b", "c", "c", "a", "a"]
    @test all_empty.h == ["y", "x", "y", "x", "y", "x"]
    @test all_empty.n == zeros(Int, 6)
    empty.h = categorical(String[])
    @test size(count_rows(empty, Symbol[], [:f, :h]; drop=false)) == (0, 3)
end
