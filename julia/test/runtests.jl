using Test, DataFrames, TableAlgebra

mean_ref(x) = sum(x) / length(x)

@testset "Step ABI and payload bits" begin
    (; Step, step_int, step_float) = TableAlgebra
    @test isbitstype(Step) && sizeof(Step) == 16
    @test fieldtypes(Step) == (UInt32, UInt32, UInt64)
    @test ntuple(i -> fieldoffset(Step, i), 3) == (0, 4, 8)
    @test Step(13) === Step(13, 0, 0)
    @test Step(12, 1) === Step(12, 1, 0)
    @test step_int(Step(0, 0, Int32(-1))) === Int64(-1)
    @test Step(14, 0, false).value === UInt64(0)
    @test Step(14, 0, true).value === UInt64(1)
    for value in (typemin(Int64), -1, typemax(Int64))
        @test step_int(Step(0, 0, value)) === value
    end
    for value in (-0.0, -0.5, Inf, reinterpret(Float64, 0x7ff8000000000042))
        step = Step(6, 0, value)
        @test reinterpret(UInt64, step_float(step)) === reinterpret(UInt64, value)
        @test Step(step.op, 1, step.value).value === step.value
    end
end

@testset "DataFrame → Rust → DataFrame" begin
    df = DataFrame(site=["B", "A", "A", "B", "A", "C"], Q=[20., 16., 30., 19., NaN, 15.], unused=fill(:unused, 6))
    got = @dplyr df begin
        filter(Q > 15)
        group_by(site)
        summarise(Q_mean = mean(Q), count = n())
    end
    ref = combine(groupby(df[(df.Q .> 15) .& .!isnan.(df.Q), :], :site; sort=true), :Q => mean_ref => :Q_mean, nrow => :count)
    @test isequal(got, ref)
    piped = @dplyr df |>
        filter(Q > 15) |>
        group_by(site) |>
        summarise(Q_mean = mean(Q), count = n())
    @test isequal(piped, ref)
    @test (@dplyr view(df, 2:3, :) |> summarise(total = sum(Q))).total == [46.]
    @test (@dplyr df |> select(flow = Q) |> summarise(total = sum(flow, na_rm = true))).total == [100.]
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr df))
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr summarise()))
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr summarise(; rows=n())))
    @test (@dplyr summarise(view(df, 2:3, :), total=sum(Q))).total == [46.]
    @test isequal(df.Q, [20., 16., 30., 19., NaN, 15.])
    rows = (@dplyr df summarise(rows = n())).rows
    @test rows isa Vector{UInt32} && rows == [6]
    @test Tuple(only(@dplyr view(df, 2:3, :) summarise(rows = n(), again = n()))) == (2, 2)
    @test Tuple(only(@dplyr df begin
        filter(Q > 15)
        summarise(rows = n())
    end)) == (4,)
    @test (@dplyr view(df, 2:3, :) summarise(total = sum(Q))).total == [46.]

    src = DataFrame(k=Union{Missing,String}[missing,"B","A","A"], v=Union{Missing,Int64}[2,missing,1,missing])
    res = @dplyr src begin
        group_by(k)
        summarise(lo = minimum(v), total = sum(v, na_rm = true), rows = n())
    end
    @test isequal(res.k, ["A", "B", missing])
    @test isequal(res.lo, [missing, missing, 2])
    @test res.total == [1, 0, 2]
    @test res.rows == [2, 1, 1]
    empty = @dplyr src begin
        filter(v > 99)
        group_by(k)
        summarise(rows = n())
    end
    @test size(empty) == (0, 2)
    @test (@dplyr df[1:0, :] summarise(rows = n())).rows == [0]
    @test isnan(only((@dplyr df summarise(m = mean(Q))).m))
    @test only((@dplyr df summarise(m = mean(Q, na_rm = true))).m) == 20.
    @test_throws ArgumentError (@dplyr df summarise(bad = sum(site)))
    @test_throws ArgumentError TableAlgebra.plan(:(summarise(x = median(Q))))
    roots = Any[]
    input, _ = TableAlgebra.prepare(df.Q, false, roots)
    @test only(roots) === df.Q && input.data == pointer(df.Q)
    @test TableAlgebra.plan(:(summarise(x = sum(Q))))[1] == [:Q]
end

@testset "Julia functions in mutate" begin
    df = DataFrame(k=[2, 1, 2], x=[4, 3, 8], tag=["a", "b", "c"])
    offset = 5
    score(x, y) = x^2 + y + offset
    center(x) = x .- minimum(x)
    got = @dplyr df begin
        group_by(k)
        mutate(k = zero.(k), delta = center(x), s = score.(delta, x))
    end
    @test got == DataFrame(k=[0, 0, 0], x=df.x, tag=df.tag, delta=[0, 0, 4], s=[9, 8, 29])
    @test df.k == [2, 1, 2] && !hasproperty(df, :s)
    res = @dplyr df begin
        filter(x > 3)
        group_by(k)
        mutate(m = maximum(x), delta = center(x))
        summarise(total = sum(delta), high = maximum(m))
    end
    @test Tuple(only(res)) == (2, 4, 8)
    nullable = DataFrame(k=["b", missing, "b", missing], x=[4., 3., missing, NaN])
    center_valid(x) = x .- minimum(v for v in skipmissing(x) if !isnan(v))
    reset(_) = 0
    res = @dplyr nullable begin
        group_by(k)
        mutate(k = reset.(k), delta = center_valid(x))
        filter(delta >= 0)
        summarise(rows = n(), total = sum(delta))
    end
    @test Tuple(only(res)) == (0, 2, 0)
    @test isequal(nullable.k, ["b", missing, "b", missing])
    @test (@dplyr df mutate(s = uppercase.(tag))).s == ["A", "B", "C"]
    @test isempty(@dplyr df[1:0, :] mutate(y = abs.(x)))
    bad(x) = [1, 2]
    @test_throws ArgumentError (@dplyr df mutate(y = bad(x)))
end

@testset "reuse string groups after mutate" begin
    d = DataFrame(k=["b", missing, "a", "a", "b", "a"], j=["q", "p", "q", "p", "q", "p"], x=[1, 2, 3, 4, 5, 6])
    reuse(d) = @dplyr d begin
        group_by(k, j)
        mutate(total = sum(x))
        filter(total > 2)
        summarise(n = n(), lo = minimum(x), hi = maximum(total))
    end
    reference(d) = @dplyr d begin
        filter(total > 2)
        group_by(k, j)
        summarise(n = n(), lo = minimum(x), hi = maximum(total))
    end
    for rows in (1:6, 1:0, 2:2)
        df = d[rows, :]
        mutated = @dplyr df begin
            group_by(k, j)
            mutate(total = sum(x))
        end
        @test isequal(reuse(df), reference(mutated))
    end
    d.x[2] = 3
    @test isequal(reuse(d).k, ["a", "a", "b", missing])
    @test_throws ArgumentError (@dplyr d begin
        group_by(k)
        mutate(total = sum(x))
        summarise(bad = mean(k))
    end)
end

@testset "short string partitions and grouped broadcasts" begin
    for (a, b) in ((["界", "海", "界"], ["\0x", "x\0", "\0x"]),
                   (["", "", ""], ["", "", ""]),
                   (["a", "ab", "a"], ["bc", "c", "bc"]),
                   (fill("long-key", 3), ["b", "a", "b"]))
        d = DataFrame(; a, b, x=[2., 3., 5.])
        seen = Float64[]
        record(x) = (push!(seen, x); x^2)
        result = @dplyr d begin
            group_by(a, b)
            mutate(y = record.(x))
            summarise(total = sum(y))
        end
        reference = @dplyr DataFrame(; a, b, y=d.x.^2) begin
            group_by(a, b)
            summarise(total = sum(y))
        end
        @test result == reference
        @test seen == reduce(vcat, [g.x for g in groupby(d, [:a, :b]; sort=false)])
    end
    d = DataFrame(k=["b", "a", "b"], x=[2., 3., 5.])
    calls = Vector{Float64}[]
    reverse_group(x) = (push!(calls, collect(x)); reverse(x))
    result = @dplyr d begin
        group_by(k)
        mutate(y = reverse_group(x))
        filter(y >= 5)
        summarise(first_x = minimum(x))
    end
    @test calls == [[2., 5.], [3.]]
    @test result == DataFrame(k=["b"], first_x=[2.])
    wrong(x) = [1.]
    @test_throws ArgumentError (@dplyr d begin
        group_by(k)
        mutate(y = wrong(x))
        summarise(total = sum(y))
    end)
    x = [NaN, -Inf, 1., Float64(2^53), Inf]
    d = DataFrame(; x)
    for op in (>, >=, <, <=, ==, !=), cutoff in (1, 2^53+1)
        got = TableAlgebra._before_mutate(d, op, :x, cutoff)
        @test got.x == [v for v in x if !isnan(v) && op(v, cutoff)]
    end
end

@testset "string group ranks" begin
    for keys in (String[], Union{Missing,String}[missing, missing], ["a", "a", "界"],
                 ["界", missing, "", "a", missing, "界"], ["a", "b", "c", "a"])
        for v in (keys, view(keys, length(keys):-1:1))
            codes, levels = TableAlgebra.string_ranks(v)
            @test isequal(levels, sort!(unique(v)))
            @test isequal(levels[codes], v)
            @test isequal(collect(group_key(v)), v)
        end
    end
    df = DataFrame(k=["界", missing, "a", "界", missing], j=["x", "b", "z", "a", "b"])
    grouped(d) = @dplyr d begin
        group_by(k, j)
        summarise(rows = n())
    end
    ref = combine(groupby(df, [:k, :j]; sort=true), nrow => :rows)
    @test isequal(grouped(df), ref)
    keys = df.k
    df[!, :k] = group_key(keys)
    df[!, :j] = group_key(df.j)
    keys[1] = "changed"
    @test isequal(grouped(df), ref)
    df.value = [0, 1, 2, 3, 4]
    filtered = @dplyr df begin
        filter(value > 2)
        group_by(k, j)
        summarise(rows = n())
    end
    @test isequal(filtered, combine(groupby(df[4:5, :], [:k, :j]; sort=true), nrow => :rows))
    @test isequal(grouped(view(df, [4, 1, 2], :)), grouped(df[[4, 1, 2], :]))
    @test isempty(grouped(view(df, 1:0, :)))

    # Whole-column packing preserves byte order; even a late long key must fall back.
    short = DataFrame(k=repeat(["a\0", "", "界", "a", "1234567"], 1000), j=repeat([1, 2], 2500))
    for last_key in ("α", "12345678")
        short.k[end] = last_key
        @test isequal(grouped(short), combine(groupby(short, [:k, :j]; sort=true), nrow => :rows))
    end
    roots = Any[]
    input, levels = TableAlgebra.prepare(df.k, true, roots)
    @test only(roots) === df.k.codes && input.data == pointer(df.k.codes)
    @test levels === df.k.levels
    @test_throws ArgumentError (@dplyr df summarise(total = sum(k)))
end

@testset "encode only candidate string keys" begin
    df = DataFrame(x=zeros(5000), k=fill!(Vector{Union{String,Missing}}(undef, 5000), "unused"),
                   j=fill("unused", 5000))
    df.x[1:6] = [NaN, -Inf, 15.0, nextfloat(15.0), Inf, 80.0]
    df.k[4:6] = ["界", missing, "a"]
    df.j[4:6] = ["b", "a", "a"]
    code = quote
        filter(x > 15)
        group_by(k, j)
        summarise(rows = n())
    end
    names, steps, _ = TableAlgebra.plan(code)
    @test TableAlgebra.key_candidates(df, names, steps) == [4, 5, 6]
    grouped(d) = @dplyr d begin
        filter(x > 15)
        filter(x < 100.0)
        group_by(k, j)
        summarise(rows = n())
    end
    encoded = DataFrame(x=df.x, k=group_key(df.k), j=group_key(df.j); copycols=false)
    @test isequal(grouped(df), grouped(encoded))
    @test isequal(grouped(df).k, ["a", "界"])
    @test isnothing(TableAlgebra.key_candidates(encoded, names, steps))
    empty = @dplyr df begin
        filter(x > 15.5)
        filter(x < 0)
        group_by(k, j)
        summarise(rows = n())
    end
    @test isempty(empty)
    df.x .= 15.0
    @test isempty(grouped(df))
    df.x .= 80.0
    @test isnothing(TableAlgebra.key_candidates(df, names, steps))
end

@testset "numeric reduction contracts" begin
    all_stats(d) = @dplyr d summarise(rows = n(), s = sum(x), m = mean(x), lo = minimum(x), hi = maximum(x))
    omit_na(d) = @dplyr d summarise(s = sum(x, na_rm = true), m = mean(x, na_rm = true),
                                     lo = minimum(x, na_rm = true), hi = maximum(x, na_rm = true))
    for x in ([3, -2, 5], [3., -2., 5.])
        d = DataFrame(; x)
        @test Tuple(only(all_stats(d))) == (3, 6., 2., -2., 5.)
        @test Tuple(only(omit_na(d))) == (6., 2., -2., 5.)
    end
    for x in (Float64[], [NaN], Union{Missing,Int64}[missing])
        @test isequal(Tuple(only(omit_na(DataFrame(; x)))), (0., NaN, Inf, -Inf))
    end
    for x in ([NaN, missing], [missing, NaN])
        d = DataFrame(; x)
        @test isequal(Tuple(only(all_stats(d))), (2, first(x), missing, missing, missing))
    end
    @test isequal(Tuple(only(all_stats(DataFrame(x=[1., NaN])))), (2, NaN, NaN, NaN, NaN))
    @test isequal(Tuple(only(all_stats(DataFrame(x=[Inf, -Inf])))), (2, NaN, NaN, -Inf, Inf))
end

include("sparse_string_keys.jl")
include("count.jl")
include("summary.jl")
include("native_segments.jl")
include("select.jl")
include("across.jl")
include("table.jl")
include("by.jl")
include("order.jl")
include("distinct.jl")
include("combine.jl")
include("slice.jl")
include("pivot.jl")
include("rows_columns.jl")
include("expressions.jl")
include("text_columns.jl")
include("inspect.jl")
include("nest.jl")
include("testthat.jl")
