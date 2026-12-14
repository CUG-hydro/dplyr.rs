@testset "joins and binding" begin
    x = DataFrame(id=[2, 1, 3], x=[20, 10, 30])
    y = DataFrame(id=[1, 2, 2, 4], y=[100, 200, 201, 400])
    @test isequal(@dplyr(x |> left_join(y)), DataFrame(id=[2, 2, 1, 3], x=[20, 20, 10, 30], y=[200, 201, 100, missing]))
    @test isequal(@dplyr(x |> right_join(y)), DataFrame(id=[1, 2, 2, 4], x=[10, 20, 20, missing], y=[100, 200, 201, 400]))
    @test isequal(@dplyr(x |> full_join(y)), DataFrame(id=[2, 2, 1, 3, 4], x=[20, 20, 10, 30, missing], y=[200, 201, 100, missing, 400]))
    @test (@dplyr x |> semi_join(y)) == x[1:2, :]
    @test (@dplyr x |> anti_join(y)) == x[3:3, :]
    @test (@dplyr x |> inner_join(y)).id == [2, 2, 1]
    @test (@dplyr x |> left_join(y[1:0, :])).id == x.id

    a = DataFrame(g=[1, 2], id=[missing, 1], x=[3, 5])
    b = DataFrame(g=[1, 2], key=[missing, 1], x=[4, 6])
    calls = Ref(0)
    get_b() = (calls[] += 1; b)
    joined = @dplyr a |> group_by(g) |> inner_join(get_b(), by=join_by(g, id == key))
    @test calls[] == 1
    @test DataFrames.groupcols(joined) == [:g]
    @test isequal(parent(joined), DataFrame(g=[1, 2], id=[missing, 1], x=[3, 5], x_1=[4, 6]))
    @test (@dplyr a |> inner_join(b, by=(g, id => key), na_matches=:never)).id == [1]
    out = @dplyr a |> full_join(b, by=(g, id => key), na_matches=:never)
    @test isequal(out.id, [missing, 1, missing])
    @test isequal(out.x, [3, 5, missing])
    @test isequal(out.x_1, [missing, 6, 4])
    @test_throws ArgumentError @dplyr x |> left_join(DataFrame(other=[1]))

    bound = @dplyr x |> bind_rows(y, id="source")
    @test bound.source == [1, 1, 1, 2, 2, 2, 2]
    @test isequal(bound.x, [20, 10, 30, missing, missing, missing, missing])
    @test isequal(bound.y, [missing, missing, missing, 100, 200, 201, 400])
    same = @dplyr x bind_rows(x)
    @test same == vcat(x, x) && same.x !== x.x
    tagged = colmetadata!(copy(x), :x, "units", "m"; style=:note)
    @test colmetadata((@dplyr tagged bind_rows(tagged)), :x, "units") == "m"
    parts = [x, x]
    @test (@dplyr x |> bind_rows(parts...)) == vcat(x, x, x)
    @test (@dplyr x |> bind_cols(x)) == DataFrame(id=x.id, x=x.x, id_1=x.id, x_1=x.x)
    @test_throws ArgumentError @dplyr x |> bind_cols(y)
    @test propertynames(x) == [:id, :x]
end

@testset "left_join with unique right keys" begin
    labels = ["b", "a", "b", "c"]
    lhs = DataFrame(key=labels, alias=labels; copycols=false)
    rhs = DataFrame(key=["a", "b"], value=[1, 2], note=[missing, "ok"])
    for (x, y) in ((lhs, rhs), (lhs[1:3, :], rhs), (lhs[1:0, :], rhs), (lhs, rhs[1:0, :]),
                   (lhs, rhs[:, [:key, :value]]), (lhs, rhs[:, [:key]]),
                   (DataFrame(key=[2, 1]), DataFrame(key=[1], value=[true])))
        expected = leftjoin(x, y; on=:key, order=:left)
        @test isequal(TableAlgebra.unique_right_join(x, y, :key, :left_join), expected)
        out = @dplyr x left_join(y; by=key)
        @test isequal(out, expected)
        @test eltype.(eachcol(out)) == eltype.(eachcol(expected))
    end
    out = @dplyr lhs left_join(rhs; by=key)
    @test isequal(out.value, [2, 1, 2, missing])
    out.key[1] = "changed"
    out.value[1] = 0
    @test lhs.key[1] == out.alias[1] == "b"
    @test rhs.value[2] == 2

    duplicate = rhs[[1, 2, 2], :]
    duplicate.value[3] = 3
    @test isnothing(TableAlgebra.unique_right_join(lhs, duplicate, :key, :left_join))
    @test isequal((@dplyr lhs left_join(duplicate; by=key)), leftjoin(lhs, duplicate; on=:key, order=:left))
end

@testset "inner_join with dense unique right keys" begin
    labels = ["a", "b", "c", "d", "e"]
    lhs = DataFrame(label=labels, key=[-1, 3, -1, 0, typemax(Int)], alias=labels; copycols=false)
    rhs = DataFrame(key=[3, -1], value=Union{Missing,Float64}[missing, 1.5])
    expected = DataFrame(label=["a", "b", "c"], key=[-1, 3, -1], alias=["a", "b", "c"],
                         value=Union{Missing,Float64}[1.5, missing, 1.5])
    @test isequal(TableAlgebra.unique_right_join(lhs, rhs, :key), expected)
    out = @dplyr lhs inner_join(rhs; by=key)
    @test isequal(out, expected)
    @test eltype.(eachcol(out)) == eltype.(eachcol(expected))
    out.label[1] = "changed"
    out.key[1] = 2
    out.value[1] = 0.0
    @test lhs.label[1] == out.alias[1] == "a"
    @test lhs.key[1] == -1
    @test rhs.value[2] == 1.5

    for (left, right) in ((lhs[1:0, :], rhs), (lhs, rhs[1:0, :]))
        @test isequal(TableAlgebra.unique_right_join(left, right, :key), expected[1:0, :])
        empty_join = @dplyr left inner_join(right; by=key)
        @test isequal(empty_join, expected[1:0, :])
        @test eltype.(eachcol(empty_join)) == eltype.(eachcol(expected))
    end

    duplicate = rhs[[1, 2, 2], :]
    duplicate.value[3] = 2.5
    wide = DataFrame(key=[typemin(Int), -1, typemax(Int)], value=[1, 2, 3])
    tagged = colmetadata!(copy(rhs), :value, "units", "m"; style=:note)
    for right in (duplicate, wide, tagged)
        @test isnothing(TableAlgebra.unique_right_join(lhs, right, :key))
        @test isequal((@dplyr lhs inner_join(right; by=key)), innerjoin(lhs, right; on=:key, order=:left))
    end
    @test colmetadata((@dplyr lhs inner_join(tagged; by=key)), :value, "units") == "m"

    left = metadata!(copy(lhs), "source", "lab"; style=:note)
    right = metadata!(copy(rhs), "source", "lab"; style=:note)
    @test isnothing(TableAlgebra.unique_right_join(left, right, :key))
    @test metadata((@dplyr left inner_join(right; by=key)), "source") == "lab"
end

@testset "filtered join lookups" begin
    for right in ([3, 1], [typemin(Int), typemin(Int) + 1], [typemax(Int), typemax(Int) - 1],
                  [typemin(Int), typemax(Int)], ["west", "east"])
        firstkey, lastkey = right
        left = [lastkey, firstkey, firstkey, lastkey]
        @test TableAlgebra.join_filter_rows(left, right, [4, 3, 4, 4], [3, 4]) == [1, 2, 4]
        @test isnothing(TableAlgebra.join_filter_rows(left, left, [4, 3, 4, 4], [4, 3, 4, 4]))
    end
    @test TableAlgebra.join_filter_rows([-1, 0, 1, 2, 3], [0, 2], ones(5), ones(2)) == [2, 4]
end

@testset "inner_join followed by equality filter" begin
    x = DataFrame(key=["b", "a", "b", "a", "c", "z", "x", "b", "b"],
                  value=Union{Missing,Int}[4, 2^53+1, 3, 2^53, 1, 0, 9, missing, 4], row=1:9)
    y = DataFrame(key=["a", "c", "b", "z"], peak=[Float64(2^53), NaN, 4.0, -0.0])
    colmetadata!(x, :value, "units", "m"; style=:note)
    colmetadata!(y, :peak, "units", "m"; style=:note)
    metadata!(x, "left_only", true; style=:note)
    separate(a, b) = @dplyr (@dplyr a |> inner_join(b, by=key)) filter(value == peak)
    combined(a, b) = @dplyr a |> inner_join(b, by=key) |> filter(value == peak)

    calls = Ref(0)
    rhs(b) = (calls[] += 1; b)
    out = @dplyr x |> inner_join(rhs(y), key) |> filter(peak == value)
    @test calls[] == 1
    @test out.row == [1, 4, 6, 9]
    @test isequal(out, separate(x, y))
    @test eltype.(eachcol(out)) == eltype.(eachcol(separate(x, y)))
    @test isempty(metadatakeys(out))
    @test colmetadata(out, :value, "units") == colmetadata(out, :peak, "units") == "m"

    duplicates = vcat(y, y[3:3, :])
    @test isequal(@dplyr(x |> inner_join(rhs(duplicates), by=key) |> filter(value == peak)), separate(x, duplicates))
    @test calls[] == 2
    collisions = transform(y, :peak => identity => :value)
    for (a, b) in ((x, collisions), (view(x, :, :), y), (x[1:0, :], y),
                   (x, y[1:0, :]), (x, transform(y, :peak => (p -> fill(-1, length(p))) => :peak)))
        @test isequal(combined(a, b), separate(a, b))
    end
    @test_throws ArgumentError combined(x, rename(y, :peak => :other))
    @test_throws ArgumentError combined(x, rename(y, :key => :id))
    @test_throws ArgumentError @dplyr x |> inner_join(collisions, by=key, makeunique=false) |> filter(value == peak)

    grouped = groupby(x, :key)
    @test isequal(parent(combined(grouped, y)), parent(separate(grouped, y)))
    @test DataFrames.groupcols(combined(grouped, y)) == [:key]
    let (==) = (a, b) -> a > b
        @test isequal((@dplyr x |> inner_join(y, by=key) |> filter(value == peak)).row, [2])
    end

    a = DataFrame(key=[missing, 1], value=[1, 2])
    b = DataFrame(key=[missing, 1], peak=[1, 2])
    @test isequal(combined(a, b), separate(a, b))
    @test (@dplyr a |> inner_join(b, by=key, na_matches=:never) |> filter(value == peak)).key == [1]
    for bad in (NaN, -0.0)
        @test_throws ArgumentError combined(DataFrame(key=[1.0, bad], value=[2, 0]), b[2:2, :])
        @test_throws ArgumentError combined(a[2:2, :], DataFrame(key=[1.0, bad], peak=[2, 0]))
    end
    dense = DataFrame(key=repeat([2, 1], 64), value=fill(5, 128))
    peaks = DataFrame(key=[1, 2], peak=[5, 5])
    @test combined(dense, peaks) == separate(dense, peaks)

    payload = Vector{String}(undef, 2)
    payload[1] = "ok"
    @test_throws UndefRefError combined(DataFrame(key=[1, 2], value=[1, 0], payload=payload),
                                       DataFrame(key=[1, 2], peak=[1, 2]))
end

import Tables
struct BindToken
    id::Int
end
Tables.allocatecolumn(::Type{BindToken}, n) = view(Vector{BindToken}(undef, n), :)

@testset "bind_rows column union" begin
    token = DataFrame(x=[BindToken(1)])
    tokens = @dplyr token bind_rows(token)
    @test tokens.x isa SubArray && tokens == vcat(token, token)

    a = DataFrame(z=[1], key=["x"], value=[1], score=Union{Missing,Int}[missing])
    b = DataFrame(value=[2.5], key=["y"], score=[3.5], extra=[true])
    empty = DataFrame(extra=Bool[], key=String[], empty_only=Float32[])
    for frames in ((a, b), (b, a), (DataFrame(), a, empty, b), (a, DataFrame()),
                   (a[1:0, :], empty), (DataFrame(), DataFrame()))
        first, rest = frames[1], Base.tail(frames)
        got = @dplyr first bind_rows(rest...)
        ref = vcat(frames...; cols=:union)
        @test isequal(got, ref)
        @test eltype.(eachcol(got)) == eltype.(eachcol(ref))
    end

    tagged = colmetadata!(copy(b), :extra, "label", "flag"; style=:note)
    metadata!(tagged, "origin", "lab"; style=:note)
    got = @dplyr a bind_rows(tagged)
    @test colmetadata(got, :extra, "label") == "flag"
    @test isempty(metadatakeys(got))
    metadata!(a, "origin", "lab"; style=:note)
    @test metadata((@dplyr a bind_rows(tagged)), "origin") == "lab"

    bits = DataFrame(extra=BitVector([false]), copycols=false)
    got = @dplyr bits bind_rows(a)
    ref = vcat(bits, a; cols=:union)
    @test isequal(got, ref)
    @test typeof(got.extra) === typeof(ref.extra)
end
