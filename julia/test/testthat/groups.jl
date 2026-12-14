using Dates: Date, DateTime

@testset "test-group-by.R" begin
    # L3, L13, L606: add or replace keys; computed keys see the whole input.
    df = DataFrame(g=[1, 1, 2, 2], x=1:4)
    g = @dplyr group_by(df, g)
    above_mean(x) = x .> sum(x) / length(x)
    added = @dplyr group_by(g, big=above_mean(x); add=true)
    opposite(x) = .!x
    replaced = @dplyr group_by(g, big=above_mean(x), small=opposite(big))
    @test groupcols(added) == [:g, :big]
    @test groupcols(replaced) == [:big, :small]
    @test parent(added).big == parent(replaced).big == [false, false, true, true]
    @test parent(replaced).small == [true, true, false, false]
    within = @dplyr g |> mutate(big=above_mean(x)) |> group_by(big)
    @test parent(within).big == [false, true, false, true]

    # L69, L198, L335: joins and column selection preserve the left groups.
    rhs = DataFrame(x=[2, 4], label=["a", "b"])
    inner = @dplyr inner_join(g, rhs; by=x)
    left = @dplyr left_join(g, rhs; by=x)
    semi = @dplyr semi_join(g, rhs; by=x)
    anti = @dplyr anti_join(g, rhs; by=x)
    @test all(out -> groupcols(out) == [:g], (inner, left, semi, anti))
    @test parent(semi) == df[[2, 4], :]
    @test parent(anti) == df[[1, 3], :]
    @test parent(@dplyr select(g, x)) == df
    renamed = @dplyr select(g, key=g, value=x)
    @test groupcols(renamed) == [:key]
    @test groupcols(g) == [:g]
    @test propertynames(df) == [:g, :x]

    # L95, L154, L414, L626: grouping is a shallow view; no keys means ungrouped.
    metadata!(df, "origin", "input"; style=:note)
    @test DataFrame(g) == df
    @test (@dplyr ungroup(g)) === df
    @test (@dplyr group_by(df)) === df
    @test parent(g)[!, :x] === df[!, :x]
    @test metadata(parent(@dplyr group_by(g, x; add=true)), "origin") == "input"

    # L100, L125, L165, L190, L319: constant, typed, sorted and list keys.
    @test (@dplyr df |> group_by(label="all") |> summarise(n=n())) ==
        DataFrame(label=["all"], n=[4])
    for values in ([true, false], [2, 1], [2.5, 1.5], ["b", "a"], UInt8[2, 1],
                   [Date(2024), Date(2023)], [DateTime(2024), DateTime(2023)])
        df_var = DataFrame(x=values)
        out = @dplyr df_var |> group_by(x) |> summarise(n=n())
        @test out == DataFrame(x=reverse(values), n=[1, 1])
        @test eltype(out.x) === eltype(values)
    end
    logical = DataFrame(x=[missing, true, false, missing, true])
    @test isequal((@dplyr logical |> group_by(x) |> summarise(n=n())),
                  DataFrame(x=[false, true, missing], n=[1, 2, 2]))
    lists = DataFrame(x=[1:2, 1:3, 1:2])
    grouped = @dplyr group_by(lists, x)
    @test [key.x for key in keys(grouped)] == [1:2, 1:3]
    @test [parentindices(rows)[1] for rows in grouped] == [[1, 3], [2]]

    # L205, L553: one missing-key group, ordered last.
    missing_keys = DataFrame(x=["apple", missing, "banana", missing])
    out = @dplyr missing_keys |> group_by(x) |> summarise(n=n())
    @test isequal(out, DataFrame(x=["apple", "banana", missing], n=[1, 1, 2]))

    # L273: arrange determines the input order for grouped lag.
    logs = DataFrame(log=[1, 2, 1, 2, 1, 2], time=[10, 1, 3, 0, 15, 11])
    out = @dplyr logs |> arrange(time) |> group_by(log) |> mutate(gap=time - lag(time)) |> ungroup()
    @test isequal(out.gap, [missing, 1, missing, 7, 10, 5])

    # L214, L221, L376–408: empty groups through each verb.
    empty = DataFrame(g=String[], x=Int[])
    g0 = @dplyr group_by(empty, g; drop=false)
    @test isempty(g0)
    mutated = @dplyr mutate(g0, y=x + 1, rows=n())
    @test groupcols(mutated) == [:g]
    @test parent(mutated) == DataFrame(g=String[], x=Int[], y=Int[], rows=Int[])
    @test (@dplyr summarise(g0, rows=n())) == DataFrame(g=String[], rows=Int[])
    for out in (@dplyr(filter(g0, x > 3)), @dplyr(select(g0, x)), @dplyr(arrange(g0, x)))
        @test isempty(out) && groupcols(out) == [:g] && parent(out) == empty
    end

    # L464, L655: grouping remembers drop; missing columns are rejected.
    @test TableAlgebra.drop_policy(@dplyr group_by(g0, x)) === false
    @test TableAlgebra.drop_policy(empty) === true
    @test_throws ArgumentError (@dplyr group_by(df, unknown))
end

@testset "test-group-data.R" begin
    # L19, L43, L80: DataFrames exposes the keys, row sets and inverse row map.
    df = DataFrame(x=["b", "a", "b"], y=[1, 2, 1])
    g = @dplyr group_by(df, x, y)
    @test [(k.x, k.y) for k in keys(g)] == [("a", 2), ("b", 1)]
    @test [parentindices(rows)[1] for rows in g] == [[2], [1, 3]]
    @test groupindices(g) == [2, 1, 2]

    # L88, L98, L111: zero rows and group sizes.
    @test isempty(groupindices(@dplyr group_by(df[1:0, :], x)))
    numbers = DataFrame(x=repeat(1:3; inner=10), y=repeat(1:6; inner=5))
    @test (@dplyr summarise(numbers, n=n())) == DataFrame(n=[30])
    grouped = @dplyr group_by(numbers, x)
    @test length(grouped) == 3
    @test [nrow(rows) for rows in grouped] == [10, 10, 10]
end

@testset "test-grouped-df.R" begin
    # L47, L79, L90, L99: verb equivalents of editing grouped columns.
    df = DataFrame(z=[2, 1, 2], x=[2, 1, 1], y=1:3)
    g = @dplyr group_by(df, x, z)
    updated = @dplyr mutate(g, x=1)
    @test groupcols(updated) == [:x, :z]
    @test [k.x for k in keys(updated)] == [1, 1]
    @test groupindices(updated) == [2, 1, 2]
    renamed = @dplyr rename(g, w=z)
    @test groupcols(renamed) == [:x, :w]
    @test groupindices(@dplyr rename(g, w=y)) == groupindices(g)
    @test groupcols(@dplyr filter(g, y < 0)) == [:x, :z]

    # L202, L208: missing and NaN are different; strings sort bytewise.
    numeric = @dplyr group_by(DataFrame(x=[missing, NaN, missing, 1.0]), x)
    @test isequal([k.x for k in keys(numeric)], [1.0, NaN, missing])
    @test [nrow(rows) for rows in numeric] == [1, 1, 2]
    strings = @dplyr group_by(DataFrame(x=["a", "A", "Z", "b"]), x)
    @test [k.x for k in keys(strings)] == ["A", "Z", "a", "b"]
end

@testset "test-context.R" begin
    # L1, L15, L26, L40: DataFrames accessors replace the R mask-only helpers.
    df = DataFrame(x=["b", "a", "b"], y=1:3)
    g = @dplyr group_by(df, x)
    key = keys(g)[1]
    @test key.x == "a" && g[key].y == [2]
    @test g[keys(g)[2]].y == [1, 3]
    @test (@dplyr summarise(g, n=n())) == DataFrame(x=["a", "b"], n=[1, 2])
    @test isempty(keys(@dplyr group_by(df[1:0, :], x)))
end

@testset "test-by.R" begin
    # L1, L14: observe the temporary grouping through its group counts and rows.
    df = DataFrame(x=[5, 4, 5, 5], y=[2, 3, 1, 2], row=1:4)
    @test (@dplyr summarise(df, n=n(); by=x)) == DataFrame(x=[5, 4], n=[3, 1])
    rows = @dplyr summarise(df, rows=Ref(collect(row)); by=c(x, y))
    @test rows == DataFrame(x=[5, 4, 5], y=[2, 3, 1], rows=[[1, 4], [2], [3]])

    # L31, L58, L67, L75: no selection, invalid selection and existing groups.
    @test (@dplyr summarise(df, n=n(); by=c())) == DataFrame(n=[4])
    g = @dplyr group_by(df, x)
    @test (@dplyr summarise(g, n=n(); by=nothing)) == DataFrame(x=[4, 5], n=[1, 3])
    @test_throws ArgumentError (@dplyr summarise(df, n=n(); by=absent))
    @test_throws ArgumentError (@dplyr summarise(g; by=x))
end

@testset "test-count-tally.R" begin
    # L3, L10, L16, L58, L153: default key order, frequency order and grouping.
    df = DataFrame(x=[2, 1, 2, 1, 2])
    expected = DataFrame(x=[1, 2], n=[2, 3])
    @test (@dplyr count(df, x)) == expected
    @test (@dplyr count(df, x; sort=true)) == expected[[2, 1], :]
    @test (@dplyr count(df, y=x)) == rename(expected, :x => :y)
    g = @dplyr group_by(df, x)
    counted = @dplyr count(g)
    @test groupcols(counted) == [:x] && parent(counted) == expected
    @test (@dplyr g tally(sort=true)) == expected[[2, 1], :]

    # L164: tally drops only the last key; count restores every input group.
    df2 = DataFrame(x=[1, 1, 1], y=[2, 2, 3], z=[3, 4, 5])
    grouped = @dplyr df2 group_by(x, y; drop=false)
    totals = @dplyr grouped tally(wt=z)
    @test groupcols(totals) == [:x]
    @test parent(totals) == DataFrame(x=[1, 1], y=[2, 3], n=[7, 5])
    @test !TableAlgebra.drop_policy(totals)
    @test groupcols(@dplyr grouped count(wt=z)) == [:x, :y]

    # L23, L43: automatic name repair, explicit override and invalid name types.
    collisions = DataFrame(n=[1, 1, 2, 2, 2], nn=[1, 1, 2, 2, 2])
    @test (@dplyr count(collisions, n, nn)) == DataFrame(n=[1, 2], nn=[1, 2], nnn=[2, 3])
    @test (@dplyr count(collisions, n; name="n")) == DataFrame(n=[2, 3])
    @test_throws TypeError (@dplyr count(df, x; name=1))

    # L126, L159, L171: weights are explicit column names; missings are skipped.
    weighted = DataFrame(g=[1, 1, 2, 2], n=1:4)
    @test (@dplyr count(weighted, g)) == DataFrame(g=[1, 2], n=[2, 2])
    @test (@dplyr weighted |> count(g; wt=n) |> count(wt=n)) == DataFrame(n=[10])
    @test (@dplyr tally(DataFrame(x=[1, 1, missing]); wt=x)) == DataFrame(n=[2])
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr tally(df; wt=x + 1)))
end

@testset "test-summarise.R" begin
    # L8, L20, L33: ungrouped empty input is still one group; no expressions give keys.
    empty = DataFrame(x=Int[])
    @test (@dplyr summarise(empty, n=n(), total=sum(x))) == DataFrame(n=[0], total=[0])
    @test (@dplyr empty |> group_by(x) |> summarise(y=1)) == DataFrame(x=Int[], y=Int[])
    df = DataFrame(x=[2, 1, 2], y=1:3)
    @test (@dplyr df |> group_by(x) |> summarise()) == DataFrame(x=[1, 2])

    # L82, L253, L264: scalar constants, boxed collections and missing results.
    @test (@dplyr summarise(df, value=1)) == DataFrame(value=[1])
    values = DataFrame(x=1:10, g=repeat(1:2; inner=5))
    @test (@dplyr values |> group_by(g) |> summarise(y=Ref(collect(x)))) ==
        DataFrame(g=1:2, y=[collect(1:5), collect(6:10)])
    maybe_number(x) = only(x) == 1 ? missing : 2.5
    out = @dplyr summarise(DataFrame(g=1:2), x=maybe_number(g); by=g)
    @test isequal(out.x, [missing, 2.5])
    @test eltype(out.x) === Union{Missing,Float64}

    # L336–369: by is transient, keeps first appearance and drops table metadata.
    df = DataFrame(g=[2, 1, 2, 0], x=[4, 2, 8, 5])
    metadata!(df, "origin", "input")
    out = @dplyr summarise(df, avg=mean(x); by=g)
    @test out isa DataFrame && out == DataFrame(g=[2, 1, 0], avg=[6, 2, 5])
    @test !haskey(metadata(out), "origin")

    # L546: vectors, even empty ones, are not scalar summaries.
    indices(x) = findall(<(3), x)
    g = @dplyr group_by(df, g)
    @test_throws ArgumentError (@dplyr summarise(df, x=indices(x)))
    @test_throws ArgumentError (@dplyr summarise(df, x=indices(x); by=g))
    @test_throws ArgumentError (@dplyr summarise(g, x=indices(x)))
end

@testset "test-reframe.R" begin
    # L1, L99, L113, L306, L328: shared scalar semantics only (no reframe verb).
    df = DataFrame(g=[2, 1, 2, 0], h=[1, 2, 1, 3], x=[4, 2, 8, 5])
    @test (@dplyr summarise(df, avg=mean(x))) == DataFrame(avg=[4.75])
    @test (@dplyr df |> group_by(g, h) |> summarise(avg=mean(x))) ==
        DataFrame(g=[0, 1, 2], h=[3, 2, 1], avg=[5, 2, 6])
    @test (@dplyr summarise(df; by=g)) == DataFrame(g=[2, 1, 0])
    @test (@dplyr summarise(df[1:0, :]; by=g)) == DataFrame(g=Int[])
end

@testset "test-n-distinct.R" begin
    # L1, L6, L13, L18: empty input, simple vectors and combinations of columns.
    @test (@dplyr summarise(DataFrame(x=Int[]), n=n_distinct(x))) == DataFrame(n=[0])
    for x in ([true, false, missing, false], [1.0, 2.0, missing, 1.0],
              [1, 2, missing, 1], ["x", "y", missing, "y"])
        @test (@dplyr summarise(DataFrame(x=x), n=n_distinct(x))) == DataFrame(n=[3])
    end
    pairs = DataFrame(x=[1, 1, 2], y=[1, 2, 2])
    @test (@dplyr summarise(pairs, n=n_distinct(x, y))) == DataFrame(n=[3])
    @test (@dplyr summarise(pairs[[1, 1, 1], :], n=n_distinct(x, y))) == DataFrame(n=[1])

    # L23, L39: na_rm excludes a tuple if any component is missing.
    miss = DataFrame(x=[missing, 0, 0], y=[0, missing, 0])
    @test (@dplyr summarise(miss, n=n_distinct(x; na_rm=true))) == DataFrame(n=[1])
    @test (@dplyr summarise(miss[1:1, :], n=n_distinct(x; na_rm=true))) == DataFrame(n=[0])
    @test (@dplyr summarise(miss[1:2, :], n=n_distinct(x, y; na_rm=true))) == DataFrame(n=[0])
    @test (@dplyr summarise(miss, n=n_distinct(x, y; na_rm=true))) == DataFrame(n=[1])
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr summarise(miss, n=n_distinct())))
end
