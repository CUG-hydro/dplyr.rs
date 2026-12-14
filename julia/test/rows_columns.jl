@testset "drop and fill missing rows" begin
    df = DataFrame(g=["b", "a", "b", "a", "b", "a", "c"],
                   x=[missing, 10, 20, missing, missing, 30, missing],
                   y=[1., missing, NaN, missing, 5., 6., 7.], id=1:7)
    @test (@dplyr df drop_missing()).id == [3, 6]
    @test (@dplyr df drop_missing(x)).id == [2, 3, 6]
    @test (@dplyr df drop_missing(starts_with("x"))).id == [2, 3, 6]
    @test (@dplyr df drop_missing(x:y)).id == [3, 6]
    @test (@dplyr df drop_missing(matches(raw"^y$"))).id == [1, 3, 5, 6, 7]
    @test isnan(first(@dplyr df |> drop_missing() |> pull(y)))

    down = "down"
    filled = @dplyr df fill_missing(x, down)
    @test isequal(filled.x, [missing, 10, 20, 20, 20, 30, 30])
    @test isequal(filled.y, df.y)
    filled.x[1] = 0
    @test ismissing(df.x[1])
    up = @dplyr df fill_missing("up")
    @test isequal(up.x, [10, 10, 20, 30, 30, 30, missing])
    @test isequal(up.y, [1., NaN, NaN, 5., 5., 6., 7.])
    @test isequal(@dplyr(df[1:0, :], fill_missing("down")), df[1:0, :])
    @test_throws ArgumentError @dplyr df fill_missing("sideways")

    g = @dplyr df group_by(g; drop=false)
    kept = @dplyr g drop_missing(x)
    @test groupcols(kept) == [:g] && !TableAlgebra.drop_policy(kept)
    @test parent(kept).id == [2, 3, 6]
    filled = @dplyr g fill_missing("down")
    @test groupcols(filled) == [:g] && !TableAlgebra.drop_policy(filled)
    @test parent(filled).id == df.id
    @test isequal(parent(filled).x, [missing, 10, 20, 10, 20, 30, missing])
    @test isequal(parent(@dplyr g fill_missing(x, "up")).x, [20, 10, 20, 30, missing, 30, missing])
    @test parent(@dplyr g[[2]] fill_missing("down")).id == [1, 3, 5]
    @test isempty(parent(@dplyr g[1:0] fill_missing("down")))
end

@testset "pull, relocate, and head" begin
    df = DataFrame(g=["b", "a", "b", "a", "b", "a", "c"], x=1:7, y=1.:7., id=1:7)
    pulled = @dplyr df pull(2)
    @test pulled == df.x
    pulled[1] = 0
    @test df.x[1] == 1
    @test (@dplyr df pull("id")) == df.id
    front = @dplyr df relocate(id)
    @test front == df[:, [:id, :g, :x, :y]]
    @test all(c -> front[!, c] !== df[!, c], propertynames(df))
    @test (@dplyr df relocate(id, g; after=y)) == df[:, [:x, :y, :id, :g]]
    @test (@dplyr df relocate(starts_with("absent"); after=y)) == df
    @test names(@dplyr df relocate(x:y)) == ["x", "y", "g", "id"]
    @test names(@dplyr df relocate(g; after=y)) == ["x", "y", "g", "id"]
    @test names(@dplyr df relocate(y; before=where(is_integer))) == ["g", "y", "x", "id"]
    @test names(@dplyr df relocate(y, after=(x, id))) == ["g", "x", "id", "y"]
    move(t) = @dplyr t relocate(y, "y", x; after=y)
    @test names(move(df)) == ["g", "y", "x", "id"]
    @test names(move(df[:, [:id, :y, :g, :x]])) == ["id", "y", "x", "g"]
    @test names(@dplyr df relocate(id; before=starts_with("absent"))) == ["id", "g", "x", "y"]
    @test_throws ArgumentError @dplyr df relocate(absent)
    @test_throws ArgumentError @dplyr df relocate(id; after=absent)
    @test names(df) == ["g", "x", "y", "id"]
    tagged = colmetadata!(copy(df), :x, "units", "m"; style=:note)
    shifted = @dplyr tagged relocate(id, x; before=(x, g))
    @test names(shifted) == ["id", "x", "g", "y"]
    @test colmetadata(shifted, :x, "units") == "m"
    @test all(c -> shifted[!, c] !== tagged[!, c], propertynames(tagged))
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr df relocate(y; before=x, after=id)))

    @test (@dplyr df head()) == df[1:6, :]
    n = 2
    @test (@dplyr df |> head(n) |> pull(id)) == [1, 2]
    @test (@dplyr df head(20)) == df
    @test_throws ArgumentError @dplyr df head(-1)

    g = @dplyr df group_by(g; drop=false)
    moved = @dplyr g relocate(g; after=id)
    @test groupcols(moved) == [:g] && !TableAlgebra.drop_policy(moved)
    @test names(moved) == ["x", "y", "id", "g"]
    @test (@dplyr g[[2]] pull(id)) == [1, 3, 5]
    firsts = @dplyr g head(1)
    @test groupcols(firsts) == [:g] && !TableAlgebra.drop_policy(firsts)
    @test parent(firsts).id == [2, 1, 7]
    @test isempty(parent(@dplyr g head(0)))
end
