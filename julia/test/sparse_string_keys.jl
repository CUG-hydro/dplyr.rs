using Test, DataFrames, TableAlgebra

@testset "consecutive string key ranks" begin
    keys = repeat(Union{Missing,String}[missing, "界", "a", "界"]; inner=32)
    codes, levels = TableAlgebra.string_ranks(keys)
    @test isequal(levels, ["a", "界", missing])
    @test codes == repeat([3, 2, 1, 2]; inner=32)

    keys[1] = "a"
    codes, levels = TableAlgebra.string_ranks(keys)
    @test isequal(levels[codes], keys)
end

@testset "distinct string key order" begin
    levels = ["界$i" for i in 1100:-1:1]
    append!(levels, ["", "\0", "\0\0", "a", "a\0", "a\0a", "é", "界", "abcdefghijkl"])
    push!(levels, String(UInt8[0xff, 0x00]))  # Lexical order is bytewise, not a UTF-8 validation step.
    keys = repeat(levels, 20)
    push!(keys, String(collect(codeunits(first(keys)))))
    for extra in (String[], ["abcdefghijklm"], Union{Missing,String}[missing])
        v = vcat(keys, extra)
        codes, sorted = TableAlgebra.string_ranks(v)
        @test isequal(sorted, sort!(unique(v)))
        @test isequal(sorted[codes], v)
    end

    @test_throws DimensionMismatch TableAlgebra.native_string_ranks(keys, Int64[])
    @test_throws MethodError TableAlgebra.native_string_ranks(keys, zeros(Int32, length(keys)))
    encoded = group_key(keys)
    expected = copy(keys)
    keys[1] = "changed"
    @test collect(encoded) == expected
end

@testset "sparse short string keys" begin
    keys = ["", "\0", "\0\0", "a", "a\0", "a\0a", "abcdeff", "abcdefg", "é", "界", "界世a"]
    df = DataFrame(key=fill("excluded long key", 5000), x=zeros(5000))
    rows = 10:10:(10 * length(keys))
    df.key[rows] = reverse(keys)
    df.x[rows] .= 16.0
    df.key[500] = "a\0"
    df.x[500] = 17.0

    query(d) = @dplyr d begin
        filter(x > 15)
        group_by(key)
        summarise(rows = n(), total = sum(x))
    end
    # These candidates trigger packing. A selected long key must fall back
    # to ranks, including when the earlier candidates were already packed.
    for include_long in (false, true)
        df.x[end] = include_long ? 16.0 : 0.0
        selected = df[df.x .> 15, :]
        expected = combine(groupby(selected, :key; sort=true), nrow => :rows, :x => sum => :total)
        @test isequal(query(df), expected)
    end
end
