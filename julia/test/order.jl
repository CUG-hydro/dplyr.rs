struct ArrangeTestKey
    rank::Int
end
Base.isless(a::ArrangeTestKey, b::ArrangeTestKey) = a.rank > b.rank
Base.ismissing(x::ArrangeTestKey) = iszero(x.rank)

@testset "arrange composite keys" begin
    df = DataFrame(a=Union{Missing,Int}[2, 1, 2, 2, 1, missing, missing, 2, 1],
                   b=[0.0, NaN, -0.0, NaN, -Inf, 0.0, 3.0, 0.0, NaN],
                   c=["z", "c", "a", "b", "a", "a", "a", "a", "b"], id=1:9)
    @test (@dplyr df arrange(a, desc(b), c)).id == [5, 9, 2, 3, 8, 1, 4, 7, 6]
    @test (@dplyr df arrange(desc(b), c)).id == [7, 3, 6, 8, 1, 5, 4, 9, 2]
    @test (@dplyr view(df, [8, 1, 3], :) arrange(b, c)).id == [8, 3, 1]
    @test_throws ArgumentError @dplyr df arrange(id, unknown)

    ids = collect(1:4096)
    for base in (typemin(Int), -5, typemax(Int) - 10)
        dense = DataFrame(x=base .+ mod.(ids, 11), y=mod.(ids, 7), constant=ones(Int, length(ids)), id=ids)
        order = sortperm(ids; by=i -> (dense.x[i], -dense.y[i]))
        @test (@dplyr dense arrange(x, constant, desc(y))).id == order
        dense.x[1:2] = [typemax(Int), typemin(Int)]
        @test (@dplyr dense arrange(x)).id == sortperm(dense.x)
    end

    custom = DataFrame(x=ArrangeTestKey.([0, 2, 1, 2, 0, 2]), y=[1, 3, 0, 2, 0, 2], id=1:6)
    @test (@dplyr custom arrange(x, y)).id == [4, 6, 2, 3, 5, 1]
    @test (@dplyr custom arrange(desc(x))).id == [3, 2, 4, 6, 1, 5]
end

@testset "arrange row copies" begin
    df = DataFrame(a=[1, 1, 2], b=["a", "b", "a"], hits=UInt32[4, 5, 6])
    tagged = copy(df)
    for (key, style) in (("note", :note), ("private", :default))
        metadata!(tagged, key, key; style)
        colmetadata!(tagged, :hits, key, key; style)
    end
    permuted = df[[3, 2, 1], :]
    for input in (df, permuted, tagged, view(tagged, :, :), df[Int[], :])
        expected = input[sortperm(input, [:a, :b]), :]
        out = @dplyr input arrange(a, b)
        @test out == expected
        @test all(x !== y for (x, y) in zip(eachcol(out), eachcol(input)))
        @test collect(metadata(out; style=true)) == collect(metadata(expected; style=true))
        @test collect(colmetadata(out, :hits; style=true)) == collect(colmetadata(expected, :hits; style=true))
    end
    metadata!(permuted, "note", "note"; style=:note)
    colmetadata!(permuted, :hits, "private", "private")
    sorted = @dplyr permuted arrange(a, b)
    @test sorted == df && metadata(sorted, "note") == "note" && isempty(colmetadatakeys(sorted, :hits))

    grouped = @dplyr df group_by(a; drop=false)
    out = @dplyr grouped arrange(b; by_group=true)
    @test groupcols(out) == [:a] && !TableAlgebra.drop_policy(out)
    @test parent(out) == df && parent(out).hits !== df.hits
    for T in (String, Union{Missing,String})
        payload = Vector{T}(undef, 2)
        payload[1] = "assigned"
        incomplete = DataFrame(a=[1, 2], payload=payload; copycols=false)
        @test_throws UndefRefError @dplyr incomplete arrange(a)
    end
end

@testset "arrange repeated labels and integer keys" begin
    id = 1:4096
    labels = ["", "a", "a\0", "春", "é", "long station name"]
    df = DataFrame(id=id, site=labels[mod1.(id, length(labels))], day=mod.(id, 17))
    @test (@dplyr df arrange(site, desc(day))).id == sort(df, [:site, order(:day; rev=true)]).id
    @test (@dplyr df arrange(day, desc(site))).id == sort(df, [:day, order(:site; rev=true)]).id
    subset = view(df, [4096; 8:13:4080; 4096], :)
    @test (@dplyr subset arrange(site, desc(day))).id == sort(subset, [:site, order(:day; rev=true)]).id
    @test df.id == id

    df.site = string.(id)  # High cardinality: fall back without partially permuting rows.
    @test (@dplyr df arrange(site, day)).id == sortperm(df.site)
end

@testset "arrange and ordered slices" begin
    df = DataFrame(g=["b", "a", "b", "a", "b", "c"], x=[missing, NaN, 2., missing, 2., 1.],
                   y=[3, 4, 1, 2, 0, 5], id=1:6)
    @test (@dplyr df arrange(x)).id == [6, 3, 5, 1, 2, 4]
    @test (@dplyr df |> arrange(desc(x))).id == [3, 5, 6, 1, 2, 4]
    @test (@dplyr df arrange(desc(x), y)).id == [5, 3, 6, 4, 1, 2]
    @test (@dplyr df arrange()).id == 1:6
    @test df.id == 1:6

    @test (@dplyr df slice_min(x)).id == [6]
    @test (@dplyr df slice_max(x)).id == [3, 5]
    @test (@dplyr df slice_max(x; with_ties=false)).id == [3]
    @test (@dplyr df slice_min(order_by=x, n=4)).id == [6, 3, 5, 1, 2, 4]
    @test (@dplyr df slice_min(x; n=4, with_ties=false)).id == [6, 3, 5, 1]
    @test (@dplyr df slice_max(x, n=4, na_rm=true)).id == [3, 5, 6]
    @test (@dplyr df slice_min((x, y); n=2)).id == [6, 5]
    incomplete = DataFrame(x=[0, 1, 2], y=[missing, 1, 1], id=1:3)
    @test isempty(@dplyr incomplete slice_min((x, y); na_rm=true))
    @test (@dplyr incomplete slice_min((x, y); n=2, na_rm=true)).id == [2]
    late = DataFrame(x=[2, 2, missing, 1, 3, 1], id=1:6)
    @test (@dplyr late slice_min(x)).id == [4, 6]
    @test (@dplyr late slice_min(x; with_ties=false)).id == [4]
    all_na = df[[1, 2, 4], :]
    @test (@dplyr all_na slice_max(x)).id == [1, 2, 4]
    @test (@dplyr all_na slice_max(x; with_ties=false)).id == [1]
    @test isempty(@dplyr all_na slice_max(x; na_rm=true))
    signed = DataFrame(x=[0.0, -0.0], id=1:2)
    @test (@dplyr signed slice_min(x)).id == [1, 2]
    @test (@dplyr signed arrange(x)).id == [1, 2]

    amount = 0.34
    @test (@dplyr df slice_max(x; prop=amount, with_ties=false)).id == [3, 5]
    @test (@dplyr df slice_max(x; prop=-0.5)).id == [3, 5, 6]
    @test (@dplyr df slice_min(x; n=-1, with_ties=false)).id == [6, 3, 5, 1, 2]
    @test (@dplyr df slice_min(x; n=20, na_rm=true)).id == [6, 3, 5]
    @test isempty(@dplyr df slice_min(x; n=-20))
    @test isempty(@dplyr df[1:0, :] slice_max(x; prop=Inf))

    g = @dplyr df group_by(g; drop=false)
    sorted = @dplyr g arrange(desc(x))
    @test groupcols(sorted) == [:g]
    @test !TableAlgebra.drop_policy(sorted)
    @test parent(sorted).id == [3, 5, 6, 1, 2, 4]
    @test parent(@dplyr g arrange(desc(x); by_group=true)).id == [2, 4, 3, 5, 1, 6]
    lowest = @dplyr g slice_min(x; prop=0.5)
    @test groupcols(lowest) == [:g]
    @test parent(lowest).id == [2, 4, 3, 5]
    @test !TableAlgebra.drop_policy(lowest)
    @test parent(@dplyr g slice_max(x; na_rm=true)).id == [3, 5, 6]
    @test (@dplyr g[[2, 1]] |> slice_min(x) |> ungroup()).id == [2, 4, 3, 5]
    @test (@dplyr df slice_min(x; by=g)).id == [3, 5, 2, 4, 6]
    @test (@dplyr view(df, 2:5, :) slice_max(y; by=(g, x))).id == [2, 3, 4]
    skipped = groupby(df, :x; skipmissing=true)
    @test parent(@dplyr skipped slice_max(y)).id == [6, 3, 2]
    zero_keys = DataFrame(g=[-0.0, 1.0, 0.0, -0.0], x=[1, 10, 2, 1], id=1:4)
    @test isequal(@dplyr(zero_keys, slice_min(x; by=g)), zero_keys[[1, 4, 2], :])
    grouped_zeros = @dplyr zero_keys group_by(g)
    @test isequal(parent(@dplyr grouped_zeros slice_min(x)), zero_keys[[1, 4, 2], :])

    @test_throws ArgumentError @dplyr g slice_min(x; by=g)
    @test_throws ArgumentError @dplyr df slice_min(x; n=1.5)
    @test_throws ArgumentError @dplyr df slice_max(x; prop=NaN)
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr df slice_max(x; n=1, prop=0.5)))
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr df slice_min(x; order_by=y)))
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr df arrange(desc(x, y))))
end
