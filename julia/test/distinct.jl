@testset "distinct" begin
    df = DataFrame(g=[2, 2, 1, 2, 1, 1], x=[missing, missing, NaN, NaN, NaN, 3.],
                   id=[10, 11, 12, 13, 12, 15])
    @test isequal((@dplyr df distinct()), df[[1, 2, 3, 4, 6], :])
    @test isequal((@dplyr df distinct(x, x)), df[[1, 3, 6], [:x]])
    @test isequal((@dplyr df distinct(x; keep_all=true)), df[[1, 3, 6], :])
    @test isequal((@dplyr df distinct(x, g)), df[[1, 3, 4, 6], [:x, :g]])
    @test isequal((@dplyr df[1:0, :] distinct(x)), df[1:0, [:x]])
    @test isequal((@dplyr df[1:1, :] distinct(x)), df[1:1, [:x]])
    @test isempty(@dplyr DataFrame() distinct())

    grouped = @dplyr df |> group_by(g; drop=false) |> distinct(x)
    @test grouped isa GroupedDataFrame
    @test groupcols(grouped) == [:g]
    @test DataFrames.metadata(parent(grouped), "dplyr.drop") === false
    @test isequal(parent(grouped), df[[1, 3, 4, 6], [:g, :x]])
    kept = @dplyr df |> group_by(g) |> distinct(x; keep_all=true)
    @test groupcols(kept) == [:g]
    @test isequal(parent(kept), df[[1, 3, 4, 6], :])

    subgroups = groupby(df, :g; sort=true)[[1]]
    @test isequal((@dplyr subgroups |> distinct(x; keep_all=true) |> ungroup()), df[[3, 6], :])
    @test_throws ArgumentError @dplyr df distinct(absent)
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr df distinct(x; other=true)))
end

@testset "distinct mixed keys across the small-table cutoff" begin
    df = DataFrame(year=[2001, 2002, 2001, 2001, 2001, 2001, 2002, 2001, 2001],
                   name=["a", "a", "a", "a", "b", "a", "a", "a", "a"],
                   peak=[-0.0, NaN, NaN, +0.0, NaN, missing, NaN, NaN, missing])
    rows = [1, 2, 3, 5, 6]
    for n in (119, 256, 257)
        repeated = df[mod1.(1:n, nrow(df)), :]
        repeated.id = 1:n
        @test isequal((@dplyr repeated distinct(year, name, peak; keep_all=true)), repeated[rows, :])
    end
    table_view = view(df, :, :)
    @test isequal((@dplyr table_view distinct()), df[rows, :])
end

struct DistinctHashCollision
    value::Int
end

Base.hash(::DistinctHashCollision, ::UInt) = UInt(0)

@testset "indexed row copies and column selection" begin
    df = DataFrame(id=[3, 1, 3, 2], label=Union{String,Missing}["c", missing, "c", "b"],
                   value=[3.0, -0.0, NaN, 2.0])
    for rows in ([4, 1, 1], Int[], BitVector([1, 1, 0, 1])), cols in (:, [:label, :id])
        out = TableAlgebra.gather_rows(df, rows, cols)
        @test isequal(out, df[rows, cols])
        @test all(out[!, k] !== df[!, k] for k in propertynames(out))
    end
    @test isequal((@dplyr df distinct(label, id)), df[[1, 2, 4], [:label, :id]])
    for table in (view(df, [4, 2, 1], :), DataFrame(bits=trues(4)), DataFrame(x=view(df.id, 1:3); copycols=false))
        @test isequal(TableAlgebra.gather_rows(table, [3, 1]), table[[3, 1], :])
    end
    metadata!(df, "source", "note"; style=:note)
    colmetadata!(df, :label, "private", true)
    out = @dplyr df distinct(label)
    @test metadata(out, "source") == "note"
    @test isempty(colmetadatakeys(out, :label))
end

@testset "distinct collisions preserve first rows" begin
    df = DataFrame(g=[1, 2, 1, 2, 1, 2, 1, 2, 2],
                   x=DistinctHashCollision.([0, 0, 1, 1, 2, 1, 1, 0, 2]), id=1:9)
    rows = [1, 2, 3, 4, 5, 9]
    keys = AbstractVector[df.g, df.x]
    # Force all non-representatives into the same probe chain, including across parents.
    @test findall(TableAlgebra.distinct_first_rows(keys, nrow(df))) == rows
    @test !TableAlgebra.distinct_fast_key(df.x)
    @test isequal((@dplyr df distinct(g, x; keep_all=true)), df[rows, :])
end

@testset "distinct DataFrames fallback across the small-table cutoff" begin
    wide = Int64(1) << 53
    rounded = Float64(wide + 2)
    # Integer refpool offsets can round for mixed numbers and large homogeneous floats.
    for key in (Union{Int64,Float64}[rounded, wide + 3],
                Real[rounded, wide + 3],
                Union{Missing,Float64}[rounded, missing]), n in (256, 257)
        df = DataFrame(g=[1, 1, 2, 2][mod1.(1:n, 4)], x=key[mod1.(1:n, 2)], id=1:n)
        expected = df[.!DataFrames.nonunique(df, :x), :]
        @test isequal((@dplyr df distinct(x; keep_all=true)), expected)

        grouped = @dplyr df |> group_by(g) |> distinct(x; keep_all=true)
        expected_grouped = df[.!DataFrames.nonunique(df, [:g, :x]), :]
        @test groupcols(grouped) == [:g]
        @test isequal(parent(grouped), expected_grouped)
    end
end

@testset "n_distinct" begin
    df = DataFrame(g=[2, 1, 2, 1, 1, 1, 2], x=[1., 1., 1., missing, NaN, 1., 1.],
                   y=["b", "a", "b", "a", "a", missing, "a"], z=1:7)
    out = @dplyr df summarise(single = n_distinct(x), pair = n_distinct(x, y),
                              complete = n_distinct(x, y; na_rm=true), same = n_distinct(x, x))
    @test out == DataFrame(single=[3], pair=[5], complete=[2], same=[3])
    @test (@dplyr df summarise(; complete = n_distinct(x, y, na_rm=true))).complete == [2]
    @test (@dplyr df summarise(across(z, sum), d = n_distinct(y))) == DataFrame(z=[28.], d=[3])

    grouped = @dplyr df |> filter(z > 1) |> group_by(g) |>
        summarise(rows = n(), total = sum(z), d = n_distinct(x, y; na_rm=true))
    @test grouped == DataFrame(g=[1, 2], rows=UInt32[4, 2], total=[17., 10.], d=[1, 2])
    group_view = groupby(df, :g; sort=true)[[1]]
    @test (@dplyr group_view summarise(d = n_distinct(x, y))).d == [4]

    empty = df[1:0, :]
    @test (@dplyr empty summarise(d = n_distinct(x, y; na_rm=true))).d == [0]
    @test (@dplyr df[4:6, :] summarise(d = n_distinct(x, y; na_rm=true))).d == [0]
    no_groups = @dplyr empty |> group_by(g) |> summarise(d = n_distinct(x, y))
    @test no_groups == DataFrame(g=Int[], d=Int[])
    @test eltype(no_groups.d) === Int
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr df summarise(d = n_distinct())))
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr df summarise(d = n_distinct(x; na_rm=1))))
end

@testset "distinct signed zero keys" begin
    zero_df = DataFrame(x=[-0.0, +0.0])
    @test isequal((@dplyr zero_df distinct()), DataFrame(x=[-0.0]))
    @test (@dplyr zero_df summarise(d = n_distinct(x))).d == [1]

    df = DataFrame(x=Union{Missing,Float32}[-0.0, +0.0, +0.0, -0.0, missing, NaN],
                   y=Any[+0.0, -0.0, -0.0, +0.0, +0.0, +0.0],
                   g=["a", "a", "b", "b", "a", "a"], id=1:6)
    rows = [1, 3, 5, 6]
    projected, kept = df[rows, [:x, :y, :g]], df[rows, :]
    @test isequal((@dplyr df distinct(x, y, g)), projected)
    @test isequal((@dplyr df distinct(x, y, g; keep_all=true)), kept)
    out = @dplyr df |> group_by(g) |>
        summarise(d = n_distinct(x, y), complete = n_distinct(x, y; na_rm=true))
    @test out == DataFrame(g=["a", "b"], d=[3, 1], complete=[1, 1])
    @test isequal(df.x[1:4], Float32[-0.0, +0.0, +0.0, -0.0])
    @test isequal(df.y[1:4], [+0.0, -0.0, -0.0, +0.0])
end

@testset "n_distinct with signed zero grouping keys" begin
    g = [-0.0, +0.0, +0.0, -0.0, 1.0, missing]
    df = DataFrame(g=g, k=["b", "a", "b", "a", "a", "a"], h=.-g, x=[1, 1, 2, 1, 3, 4])
    out = @dplyr df |> group_by(g, k, h) |>
        summarise(d = n_distinct(x), rows = n(), lo = minimum(g))
    @test isequal(out, DataFrame(g=[+0.0, -0.0, 1.0, missing], k=["a", "b", "a", "a"],
                                 h=[-0.0, +0.0, -1.0, missing], d=[1, 2, 1, 1],
                                 rows=UInt32[2, 2, 1, 1], lo=[-0.0, -0.0, 1.0, missing]))
    @test eltype(out.rows) === UInt32
    @test isequal(df.g, g) && isequal(df.h, .-g)
    @test propertynames(df) == [:g, :k, :h, :x]

    grouped = groupby(view(df, 2:4, :), :g; sort=true)
    reduced = @dplyr grouped summarise(d = n_distinct(k))
    @test isequal(reduced, DataFrame(g=[+0.0], d=[2]))
end
