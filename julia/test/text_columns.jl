@testset "separate text columns" begin
    df = DataFrame(id=1:4, code=["a-b-c", "d", missing, "-"])
    out = @dplyr df separate(code, [left, right], "-")
    @test names(out) == ["id", "left", "right"]
    @test out.id == df.id
    @test isequal(out.left, ["a", "d", missing, ""])
    @test isequal(out.right, ["b-c", missing, missing, ""])

    delimiter, policy = '-', "drop"
    kept = @dplyr df separate(code, ("left", :right); sep=delimiter, extra=policy, remove=false)
    @test isequal(kept.code, df.code)
    @test isequal(kept.right, ["b", missing, missing, ""])
    warned = @test_logs (:warn, r"Dropping extra split parts") @dplyr(df, separate(code, (left, right), '-'; extra="warn"))
    @test isequal(warned.right, kept.right)
    wide = @dplyr df separate(code, [left, right, third, fourth], '-')
    @test all(ismissing, wide.fourth)
    @test (@dplyr DataFrame(text=["a--b---c"]) separate(text, (text, rest), r"-+")).rest == ["b---c"]
    @test names(@dplyr df[1:0, :] separate(code, (left, right), '-')) == names(out)
    @test isequal(df.code, ["a-b-c", "d", missing, "-"])

    @test_throws ArgumentError @dplyr df separate(id, (left, right), '-')
    @test_throws ArgumentError @dplyr df separate(code, (id, right), '-')
    @test_throws ArgumentError @dplyr df separate(code, (left, right), '-'; extra="bad")
    @test_throws ArgumentError @dplyr df separate(everything(), (left, right), '-')
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr df separate(code, (x, x), '-')))
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr df separate(code, (x, y), '-'; fill="left")))
end

@testset "unite text columns" begin
    df = DataFrame(id=1:4, a=["x", missing, missing, ""], b=[1, 2, missing, missing])
    out = @dplyr df unite(code, a:b)
    @test names(out) == ["id", "code"]
    @test isequal(out.code, ["x_1", "2", missing, ""])
    out = @dplyr df unite("code", (b, a), '/'; remove=false)
    @test names(out) == ["id", "a", "b", "code"]
    @test isequal(out.code, ["1/x", "2", missing, ""])
    @test (@dplyr DataFrame(a=["x"], b=[1]) unite(a, (a, b); sep="-")).a == ["x-1"]
    @test size(@dplyr df[1:0, :] unite(code, (a, b))) == (0, 2)
    roundtrip = @dplyr df |> unite(code, (a, b)) |> separate(code, (a, b), '_')
    @test isequal(roundtrip.a, ["x", "2", missing, ""])
    @test isequal(roundtrip.b, ["1", missing, missing, missing])
    @test names(df) == ["id", "a", "b"]

    @test_throws ArgumentError @dplyr df unite(id, (a, b), '-')
    @test_throws ArgumentError @dplyr df unite(code, starts_with("none"), '-')
    @test_throws ArgumentError @dplyr df unite(code, (a, b), r"-")
    @test_throws ArgumentError @dplyr df unite(code, (a, b), '-'; remove=1)
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr df unite(code, (a, b); remove=false, remove=true)))
end

@testset "separate text rows" begin
    df = DataFrame(g=["b", "a", "b"], id=1:3, x=["u,v", missing, ""], y=["1;2", missing, "3"])
    out = @dplyr df separate_rows(x:y; sep=r"[,;]")
    @test names(out) == names(df)
    @test out.id == [1, 1, 2, 3]
    @test isequal(out.x, ["u", "v", missing, ""])
    @test isequal(out.y, ["1", "2", missing, "3"])
    @test (@dplyr df separate_rows(3, ',')).id == out.id
    @test isequal((@dplyr df separate_rows(id, ',')).id, df.id)
    @test size(@dplyr df[1:0, :] separate_rows(x, y, ',')) == (0, 4)
    @test isequal(df.x, ["u,v", missing, ""])
    @test_throws ArgumentError @dplyr df separate_rows(x, y, ',')
    @test_throws ArgumentError @dplyr df separate_rows(x, id, ',')
    @test_throws ArgumentError @dplyr df separate_rows(starts_with("none"), ',')
    @test_throws ArgumentError @dplyr df separate_rows(x, 42)
end

@testset "text verbs preserve groups" begin
    df = DataFrame(g=["b,bb", "a,aa", "b,bb"], id=1:3, code=["x,y", "z,w", "r,s"])
    g = @dplyr df group_by(g; drop=false)
    parts = @dplyr g separate(g, (first, last), ',')
    @test groupcols(parts) == [:g] && !TableAlgebra.drop_policy(parts)
    @test parent(parts).g == df.g && parent(parts).first == ["b", "a", "b"]
    joined = @dplyr g unite(code, (g, code), '/')
    @test groupcols(joined) == [:g] && !TableAlgebra.drop_policy(joined)
    @test parent(joined).code == ["b,bb/x,y", "a,aa/z,w", "b,bb/r,s"]
    @test_throws ArgumentError @dplyr g unite(g, (g, code))
    rows = @dplyr g[[2]] separate_rows(g, code, ',')
    @test groupcols(rows) == [:g] && !TableAlgebra.drop_policy(rows)
    @test parent(rows).id == [1, 1, 3, 3]
    @test parent(rows).g == ["b", "bb", "b", "bb"]
    @test parent(rows).code == ["x", "y", "r", "s"]
end
