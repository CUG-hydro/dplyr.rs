@testset "intermediate projections" begin
    df = DataFrame(g=[2, 1, 2, 1], x=Union{Missing,Float64}[3, missing, NaN, 2], y=[4, 5, 6, 7])
    original = copy(df)
    out = @dplyr df |> rename(v=x) |> filter(v > 0) |> select(g, a=v, b=v)
    @test out == DataFrame(g=[2, 1], a=[3., 2.], b=[3., 2.])
    out.a[1] = out.g[1] = 0
    @test out.b[1] == 3 && isequal(df, original)

    dup = @dplyr df |> select(a=y, b=y) |> rename(b=a, a=b) |> select(a, b)
    dup.a[1] = 0
    @test dup.b == df.y == original.y
    rows = @dplyr df |> select(g, y) |> filter(g == 1) |> filter(y > 5) |> select(result=y)
    @test rows == DataFrame(result=[7])
    rows.result[1] = 0
    @test isequal(df, original)
    @test nrow(@dplyr df |> rename(z=y) |> filter(z > 10) |> select(z)) == 0

    # A terminal filter can return a view, and a dynamic selector can retain a column.
    last = @dplyr df |> rename(z=y) |> filter(z > 4)
    last.z[1] = 0
    held = Any[]
    remember(x) = (push!(held, x); true)
    @dplyr df |> rename(z=y) |> select(where(remember))
    held[1][1] = 0
    @test isequal(df, original)

    # A shadowed comparison can change the input while the filter is running.
    let source = copy(df), seen = Int[], (>) = (a, b) -> (push!(seen, a); source.y .= 0; a < b)
        kept = @dplyr source |> rename(z=y) |> filter(z > 6) |> select(z)
        @test seen == original.y && kept.z == [4, 5]
    end

    grouped = groupby(df, :g; sort=true)[[2]]
    sub = @dplyr grouped |> rename(k=g) |> select(y)
    @test groupcols(sub) == [:k] && parent(sub) == DataFrame(k=[2, 2], y=[4, 6])
    tagged = colmetadata!(copy(df), :g, "id", "group"; style=:note)
    res = @dplyr tagged |> rename(k=g) |> select(k)
    @test colmetadata(res, :k, "id") == "group"
end

@testset "select and rename" begin
    df = DataFrame(g=["b", "a", "b"], h=[2, 1, 3], x=[30, 10, 20], y=[7, 8, 9])
    original = copy(df)
    @test (@dplyr df select(y, z=x)) == DataFrame(y=df.y, z=df.x)
    @test (@dplyr df select(y; z=x)) == DataFrame(y=df.y, z=df.x)
    @test (@dplyr df select(:y, "x")) == df[:, [:y, :x]]
    @test (@dplyr df select(x:y)) == df[:, [:x, :y]]
    @test (@dplyr df select(Between(3, 4))) == df[:, [:x, :y]]
    @test (@dplyr df select(Cols(starts_with("g"), matches("[xy]")))) == df[:, [:g, :x, :y]]
    @test (@dplyr df select(!c(g, h))) == df[:, [:x, :y]]
    @test (@dplyr df select(contains("y"), ends_with("x"))) == df[:, [:y, :x]]
    cols = [:y, :x]
    @test (@dplyr df select(!!cols)) == df[:, cols]
    @test (@dplyr df select(where(col -> col === df.x))) == df[:, [:x]]
    @test (@dplyr df rename_with(uppercase, r"^[xy]$")) == DataFrame(g=df.g, h=df.h, X=df.x, Y=df.y)
    @test propertynames(@dplyr df rename_with(uppercase)) == [:G, :H, :X, :Y]
    @test (@dplyr df select(y, everything())) == df[:, [:y, :g, :h, :x]]
    @test (@dplyr df select(z=x, everything())) == DataFrame(z=df.x, g=df.g, h=df.h, y=df.y)
    @test (@dplyr df select(everything(), z=x)) == DataFrame(g=df.g, h=df.h, z=df.x, y=df.y)
    @test (@dplyr df select(z=x, w=x)) == DataFrame(z=df.x, w=df.x)
    @test (@dplyr df select(-h, -g)) == df[:, [:x, :y]]
    @test (@dplyr df select(y, x, -y)) == df[:, [:x]]
    @test (@dplyr df select(-everything(), y)) == df[:, [:y]]
    @test_throws ArgumentError (@dplyr df select())
    @test size(@dplyr df[1:0, :] select()) == (0, 0)
    swapped = @dplyr df rename(y=x, x=y)
    @test swapped == DataFrame(g=df.g, h=df.h, y=df.x, x=df.y)
    swapped.y[1] = 0
    swapped.h[1] = 0
    unchanged = @dplyr df rename()
    @test unchanged == df == original
    @test unchanged.x !== df.x

    cycle = @dplyr df rename(y=x, g=y, x=g, h=h)
    @test cycle == DataFrame(x=df.g, h=df.h, y=df.x, g=df.y)
    @test_throws ArgumentError("duplicate output column name in rename") (@dplyr df rename(z=x, z=y))
    @test_throws ArgumentError("duplicate output column name in rename") (@dplyr df rename(z=x, x=y, h=g))
    @test_throws ArgumentError("duplicate output column name in rename") (@dplyr df rename_with(_ -> "z", x, y))

    projected = @dplyr view(df, [3, 1, 3], [:x, :g]) select(g, x)
    @test projected == df[[3, 1, 3], [:g, :x]]
    projected.x[1] = 0
    @test df == original

    renamed_view = @dplyr view(df, 2:3, :) rename(z=x)
    @test renamed_view.z == [10, 20]
    renamed_view.z[1] = 0
    @test df == original

    calls = Ref(0)
    input() = (calls[] += 1; df)
    out = @dplyr input() select(x)
    @test calls[] == 1
    out.x[1] = 0
    @test df == original

    @test_throws ArgumentError (@dplyr df select(unknown))
    @test_throws ArgumentError (@dplyr df select(x, -unknown))
    @test_throws ArgumentError("unknown column: unknown") (@dplyr df rename(z=unknown))
    @test_throws ArgumentError (@dplyr df select(z=x, z=y))
    @test_throws ArgumentError("duplicate output column name in rename") (@dplyr df rename(y=x))
    @test_throws ArgumentError("column renamed more than once: x") (@dplyr df rename(x=x, w=x))
    @test_throws ArgumentError("unknown column: unknown") (@dplyr df rename(z=x, w=x, q=unknown))
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr df rename(x)))

    grouped = @dplyr df group_by(g, h; drop=false)
    picked = @dplyr grouped select(z=x, site=g, -h)
    @test groupcols(picked) == [:site, :h]
    @test parent(picked) == DataFrame(h=df.h, z=df.x, site=df.g)
    @test !TableAlgebra.drop_policy(picked)
    @test parent(@dplyr grouped select(-everything())) == df[:, [:g, :h]]
    @test_throws ArgumentError (@dplyr grouped select(g=x))

    renamed = @dplyr grouped rename(site=g, run=h)
    @test groupcols(renamed) == [:site, :run]
    @test parent(renamed) == DataFrame(site=df.g, run=df.h, x=df.x, y=df.y)
    @test !TableAlgebra.drop_policy(renamed)
    subset = grouped[[2]]
    rows = subset[1]
    swapped_group = @dplyr subset rename(x=g, g=x)
    @test groupcols(swapped_group) == [:x, :h]
    @test parent(swapped_group) == DataFrame(x=rows.g, h=rows.h, g=rows.x, y=rows.y)
    @test !TableAlgebra.drop_policy(swapped_group)
    parent(renamed).x[1] = 0
    @test groupcols(grouped) == [:g, :h]

    tagged = metadata!(copy(df), "source", "select"; style=:note)
    colmetadata!(tagged, :x, "unit", "m"; style=:note)
    projected = @dplyr tagged select(x, g)
    @test projected == tagged[:, [:x, :g]]
    @test projected.x !== tagged.x
    @test metadata(projected, "source") == "select"
    @test colmetadata(projected, :x, "unit") == "m"
    moved = @dplyr tagged rename(y=x, x=y)
    @test metadata(moved, "source") == "select"
    @test colmetadata(moved, :y, "unit") == "m"
    @test propertynames(tagged) == propertynames(df)
    @test df == original
end
