using Random: seed!

@testset "positional slices" begin
    df = DataFrame(g=["b", "a", "b", "a", "b", "c"], id=1:6)
    positions = [3, 1, 3]
    @test (@dplyr df slice(positions, 0, missing, NaN, 99; by=nothing)).id == positions
    @test (@dplyr df |> slice(2:4)).id == [2, 3, 4]
    @test (@dplyr df slice(-(2:3), -2, -99)).id == [1, 4, 5, 6]
    @test (@dplyr df slice((6, 1))).id == [6, 1]
    @test (@dplyr view(df, 2:4, :) slice(2)).id == [3]
    @test isequal(@dplyr(df, slice()), df[1:0, :])
    @test_throws ArgumentError @dplyr df slice(1, -99)
    @test_throws ArgumentError @dplyr df slice(1.5)
    @test_throws ArgumentError @dplyr df slice(true)

    @test (@dplyr df slice_head()).id == [1]
    @test (@dplyr df slice_tail()).id == [6]
    @test (@dplyr df slice_head(2)).id == [1, 2]
    @test (@dplyr df slice_tail(n=2)).id == [5, 6]
    @test (@dplyr df slice_head(n=-1)).id == 1:5
    @test (@dplyr df slice_tail(prop=-0.3)).id == 2:6
    @test (@dplyr df slice_head(prop=0.49)).id == [1, 2]
    @test (@dplyr df slice_tail(prop=1)).id == 1:6
    @test (@dplyr df slice_head(n=20)).id == 1:6
    @test isempty(@dplyr df slice_tail(n=-20))
    @test isequal(@dplyr(df[1:0, :], slice_head()), df[1:0, :])

    grouped = @dplyr df group_by(g; drop=false)
    out = @dplyr grouped slice([2, 1, 2])
    @test groupcols(out) == [:g]
    @test !TableAlgebra.drop_policy(out)
    @test parent(out).id == [4, 2, 4, 3, 1, 3, 6]
    @test parent(@dplyr grouped slice_tail()).id == [4, 5, 6]
    @test parent(@dplyr grouped slice_head(prop=0.5)).id == [2, 1]
    @test (@dplyr grouped[[2, 1]] |> slice(-1) |> ungroup()).id == [4, 3, 5]
    @test (@dplyr df slice(1; by=g)).id == [1, 2, 6]
    @test (@dplyr df slice_tail(1; by=g)).id == [5, 4, 6]
    @test_throws ArgumentError @dplyr grouped slice_head(; by=g)
    @test_throws ArgumentError @dplyr df slice_tail(n=1.5)
    @test_throws ArgumentError @dplyr df slice_head(prop=NaN)
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr df slice_head(n=1, prop=0.5)))
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr df slice_tail(2; n=1)))
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr df slice_tail(replace=true)))
end

@testset "random slices" begin
    df = DataFrame(g=["b", "a", "b", "a", "b", "c"], id=1:6)
    @test nrow(@dplyr df slice_sample()) == 1
    seed!(31)
    sampled = @dplyr df slice_sample(n=4)
    seed!(31)
    @test isequal(@dplyr(df, slice_sample(4)), sampled)
    @test length(unique(sampled.id)) == 4
    @test sort((@dplyr df slice_sample(n=10)).id) == 1:6
    @test nrow(@dplyr df slice_sample(n=-2)) == 4
    @test nrow(@dplyr df slice_sample(prop=-0.3)) == 5
    replacement = @dplyr df slice_sample(prop=1.5; replace=true)
    @test nrow(replacement) == 9
    @test all(in(df.id), replacement.id)
    @test isempty(@dplyr df slice_sample(n=0))
    @test isequal(@dplyr(df[1:0, :], slice_sample(n=3; replace=true)), df[1:0, :])

    grouped = @dplyr df group_by(g)
    seed!(54)
    out = @dplyr grouped slice_sample()
    seed!(54)
    @test isequal(parent(@dplyr(grouped, slice_sample(n=1))), parent(out))
    @test groupcols(out) == [:g]
    @test parent(out).g == ["a", "b", "c"]
    @test (@dplyr df slice_sample(2; by=g, replace=true)).g == ["b", "b", "a", "a", "c", "c"]
    @test_throws ArgumentError @dplyr df slice_sample(replace=1)
    @test_throws ArgumentError @dplyr df slice_sample(prop=typemax(Int), replace=true)
end
