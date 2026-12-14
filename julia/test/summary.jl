using Test, DataFrames, TableAlgebra
using Statistics: quantile

@testset "Single-table summaries" begin
    plan = TableAlgebra.plan(:(summarise(rows = n(), total = sum(x), average = mean(x),
        low = minimum(x), high = maximum(x), clean = sum(x, na_rm = true),
        avg = mean(x, na_rm = true), lo = minimum(x, na_rm = true), hi = maximum(x, na_rm = true))))
    for x in (Int64[], Float64[], Int64[2^52, 2^52], Int64[2^53 + 1, -2^53],
              Int64[typemin(Int64), typemax(Int64), -1], [2.5, 3.0, -5.5],
              Float64[1e16, 1, -1e16, zeros(125)...], Int64[2^53, 1, -2^53, zeros(Int64, 125)...],
              [-0.0], [-0.0, 0.0], [NaN], [NaN, 1.0], [Inf, -Inf],
              [i % 17 == 0 ? NaN : i / 8 for i in -1024:1024],
              [NaN, missing, 2.0], [missing, NaN, 2.0], Union{Missing,Int64}[1, 2],
              Union{Missing,Int64}[missing, missing])
        df = DataFrame(; x)
        got = @dplyr df summarise(rows = n(), total = sum(x), average = mean(x),
            low = minimum(x), high = maximum(x), clean = sum(x, na_rm = true),
            avg = mean(x, na_rm = true), lo = minimum(x, na_rm = true), hi = maximum(x, na_rm = true))
        ref = @dplyr julia_only=true df summarise(rows = n(), total = sum(x), average = mean(x),
            low = minimum(x), high = maximum(x), clean = sum(x, na_rm = true),
            avg = mean(x, na_rm = true), lo = minimum(x, na_rm = true), hi = maximum(x, na_rm = true))
        @test isequal(got, ref)
        @test map(eltype, eachcol(got)) == map(eltype, eachcol(ref))
    end

    df = DataFrame(key=[2, 1, 2], volume=[2, 3, 4], rate=[1.5, NaN, 0.5])
    got = @dplyr summarize(df; peak = maximum(rate, na_rm = true), total = sum(volume),
                           count = n(), lo = minimum(volume), rows = n())
    @test propertynames(got) == [:peak, :total, :count, :lo, :rows]
    @test Tuple(only(got)) === (1.5, Int64(9), UInt32(3), 2.0, UInt32(3))
    @test (@dplyr view(df, [3, 1], :) |> summarize(total = sum(volume))).total == [6.0]
    @test (@dplyr groupby(df, :key) summarize(total = sum(volume))).total == [3.0, 6.0]
    @test (@dplyr df summarize(total = sum(volume), by = key)).total == [6.0, 3.0]
    counts = @dplyr df |> group_by(key) |> summarise(rows = n()) |> filter(rows > 1)
    @test counts == DataFrame(key=[2], rows=UInt32[2])

    # The same plan runs after a schema change, on strided views, and after mutation.
    sub = view(df, 1:2:3, :)
    ref = @dplyr julia_only=true sub |> summarise(total = sum(volume))
    @test isequal((@dplyr sub |> summarise(total = sum(volume))), ref)
    @test isequal((@dplyr sub |> select(volume) |> summarise(total = sum(volume))), ref)
    @test isequal((@dplyr sub |> mutate(v = identity(volume)) |> summarise(total = sum(v))), ref)
    @test_throws ArgumentError (@dplyr df summarize(total = sum(absent)))
end

@testset "Integer reduction exactness guard" begin
    # 4 | 3 exceeds 5 even though both inputs are valid.
    @test TableAlgebra.integer_reduction(Int64[4, -3], UInt32(14), Int64(5)) === 0.5
    for n in (1, 31, 256, 1001)
        bound = (Int64(1) << 53) ÷ n
        x = fill(-bound, n)
        total(v) = TableAlgebra.integer_reduction(v, UInt32(14), bound)
        @test total(x) === Float64(-bound * n) / n
        @test total(view(x, n:-1:1)) === total(x)
        for outside in (bound + 1, -bound - 1, typemin(Int64), typemax(Int64))
            x[end] = outside
            @test isnothing(total(x))
        end
    end
end

@testset "Exact Int64 sums" begin
    total(d) = @dplyr d summarise(s=sum(x))
    grouped(d) = @dplyr d |> group_by(k) |> summarise(s=sum(x))
    omit(d) = @dplyr d |> group_by(k) |> summarise(s=sum(x, na_rm=true))
    lo, hi = typemin(Int64), typemax(Int64)
    for (x, expected) in (([2^53, 1], 2^53 + 1), ([hi, 1, -1], hi), ([lo, -1, 1], lo))
        d = DataFrame(k=ones(Int, length(x)), x=x)
        @test only(total(d).s) === expected
        @test only(grouped(d).s) === expected
        @test only(omit(d).s) === expected
    end
    for x in ([hi, 1], [lo, -1])
        d = DataFrame(k=[1, 1], x=x)
        @test_throws OverflowError total(d)
        @test_throws OverflowError grouped(d)
        push!(d, (1, missing); promote=true)
        @test ismissing(only(grouped(d).s))
        @test_throws OverflowError omit(d)
    end
    d = DataFrame(k=[2, 1, 1, 3], x=Union{Missing,Int64}[missing, 4, missing, 0])
    @test isequal(grouped(d).s, [missing, missing, 0])
    @test omit(d).s == [4, 0, 0]
    @test eltype(omit(d).s) === Int64
    @test only(total(d[1:0, :]).s) === Int64(0)
    @test isempty(grouped(d[1:0, :]).s)
    big = DataFrame(k=[1, 2, 3], x=[2^53 + 1, 2^53, 2^53 - 1])
    got = @dplyr big |> group_by(k) |> summarise(s=sum(x)) |>
        filter(s >= 9007199254740992) |> arrange(s)
    @test got.k == [2, 1] && got.s == Int64[2^53, 2^53 + 1]
    mixed = DataFrame(k=[1, 1, 2, 2], j=[1, 1, 0, 0], y=[1., 2., 3., 4.],
                      x=Union{Missing,Int64}[hi, missing, lo, 1])
    result = @dplyr mixed |> group_by(k, j) |>
        summarise(raw=sum(x), clean=sum(x, na_rm=true), f=sum(y), avg=mean(y), rows=n())
    @test isequal(result.raw, [missing, lo + 1])
    @test result.clean == [hi, lo + 1]
    @test eltype(result.clean) === Int64 && eltype(result.f) === Float64
    @test result.f == [3., 7.] && result.avg == [1.5, 3.5] && result.rows == [2, 2]
    filtered = @dplyr mixed |> filter(y > 4) |> summarise(s=sum(x))
    @test only(filtered.s) === Int64(0)
end

@testset "Exact sums in filtered and mixed summaries" begin
    d = DataFrame(k=["b", "a", "b", "b"], x=[2^53, 3, 1, missing], keep=[1, 1, 1, 0])
    kept = @dplyr view(d, :, :) |> filter(keep > 0) |> group_by(k) |>
        summarise(s=sum(x), rows=n())
    @test kept == DataFrame(k=["a", "b"], s=[3, 2^53 + 1], rows=UInt32[1, 2])
    ranked = @dplyr d |> group_by(k) |> summarise(s=sum(x, na_rm=true)) |>
        filter(s > 2) |> arrange(desc(s))
    @test ranked == DataFrame(k=["b", "a"], s=[2^53 + 1, 3])
    @test ismissing(only((@dplyr d |> summarise(s=sum(x))).s))
    @test_throws OverflowError @dplyr DataFrame(k=[1, 1], x=[typemax(Int64), 1]) |>
        group_by(k) |> summarise(s=sum(x))

    # Adding an integer sum must not change native float accumulation.
    mixed = DataFrame(x=ones(Int, 128), y=[1e16, 1.0, -1e16, zeros(125)...])
    ref = @dplyr summarise(mixed, f=sum(y))
    @test (@dplyr summarise(mixed, f=sum(y), s=sum(x))) == DataFrame(f=ref.f, s=[128])
    mixed.keep = ones(Int, 128)
    filtered = @dplyr mixed |> filter(keep > 0) |> summarise(f=sum(y), s=sum(x))
    @test filtered == DataFrame(f=ref.f, s=[128])
    mixed.k = [fill(-0.0, 127); 0.0]
    ref = @dplyr mixed |> group_by(k) |> summarise(f=sum(y))
    @test isequal((@dplyr mixed |> group_by(k) |> summarise(f=sum(y), s=sum(x))),
                  DataFrame(k=ref.k, f=ref.f, s=[128]))
end

@testset "Julia-only whole-column reductions" begin
    d = DataFrame(x=[2^53, 1])
    p = TableAlgebra.plan(:(summarise(total=sum(x), high=maximum(x), rows=n())))
    out = @dplyr julia_only=true d summarise(total=sum(x), high=maximum(x), rows=n())
    @test TableAlgebra.run_julia(d, p...) == out
    @test TableAlgebra.run_plan(d, p...; native=false) == out
    @test out == DataFrame(total=[2^53 + 1], high=[Float64(2^53)], rows=UInt32[2])
    @test eltype(out.total) === Int64
    @test_throws OverflowError @dplyr julia_only=true DataFrame(x=[typemax(Int64), 1]) summarise(s=sum(x))
    nullable = DataFrame(x=[1, missing, 2])
    @test (@dplyr julia_only=true nullable summarise(s=sum(x, na_rm=true))).s == [3]
    @test (@dplyr julia_only=true groupby(d, :x) summarise(s=sum(x))).s == sort(d.x)
    let sum = length
        @test (@dplyr julia_only=true d summarise(s=sum(x))).s == [2]
    end
end

@testset "Julia-only dense integer groups" begin
    hi = typemax(Int64)
    d = DataFrame(k=[-1, 0, 1, -1, -1], x=[hi, 2, 4, 1, -1])
    p = TableAlgebra.plan(:(group_by(k); summarise(s=sum(x))))
    # Exercise the executor directly so a silent fallback cannot pass this test.
    @test TableAlgebra.run_julia(d, p...) == DataFrame(k=[-1, 0, 1], s=[hi, 2, 4])
    @test_throws OverflowError TableAlgebra.run_julia(d[1:4, :], p...)
    @test (@dplyr julia_only=true d |> group_by(k) |> summarise(rows=n())).rows == UInt32[3, 1, 1]
    cutoff = 2^53 + 1
    out = @dplyr julia_only=true d |> filter(x >= 1) |> filter(k >= 0) |>
        group_by(k) |> summarise(s=sum(x)) |> filter(s < !!cutoff) |> arrange(desc(s), k)
    @test out == DataFrame(k=[1, 0], s=[4, 2])
    empty = @dplyr julia_only=true d |> filter(k > 3) |> group_by(k) |> summarise(s=sum(x))
    @test isempty(empty.s) && eltype(empty.s) === Int64
    @test TableAlgebra.run_julia(d[1:0, :], p...) == empty

    # The span itself may exceed Int64. Neither sparse nor nullable data use dense slots.
    sparse = DataFrame(k=[hi, typemin(Int64)], x=[3, 2])
    @test isnothing(TableAlgebra.dense_reduction(sparse, p..., nothing))
    @test isnothing(TableAlgebra.dense_bounds([hi, typemin(Int64), hi]))
    @test TableAlgebra.run_julia(sparse, p...) == DataFrame(k=sort(sparse.k), s=[2, 3])
    @test (@dplyr julia_only=true sparse |> group_by(k) |> summarise(s=sum(x))).s == [2, 3]
    missing_x = DataFrame(k=[1, 1], x=[3, missing])
    @test ismissing(only(TableAlgebra.run_julia(missing_x, p...).s))
    @test (@dplyr julia_only=true missing_x |> group_by(k) |> summarise(s=sum(x, na_rm=true))).s == [3]
end

@testset "Shared dense integer accumulator" begin
    hi = typemax(Int64)
    d = DataFrame(k=[2, 0, 2, 2], x=[hi, 4, 1, -1])
    p = TableAlgebra.plan(:(group_by(k); summarise(rows=n(), m=mean(x), s=sum(x))))
    out = TableAlgebra.dense_reduction(d, p..., nothing)
    @test out == DataFrame(k=[0, 2], rows=UInt32[1, 3], m=[4., Float64(hi) / 3], s=[4, hi])
    @test eltype.(eachcol(out)) == [Int64, UInt32, Float64, Int64]
    @test_throws OverflowError TableAlgebra.dense_reduction(d, p..., d.x .> 0)
    @test TableAlgebra.dense_reduction(d, p..., falses(4)) == out[1:0, :]

    extrema = TableAlgebra.plan(:(group_by(k); summarise(low=minimum(x), rows=n())))
    @test TableAlgebra.dense_reduction(d, extrema..., nothing) ==
        DataFrame(k=[0, 2], low=[4., -1.], rows=UInt32[1, 3])

    # The sum may exceed Int64 when only the mean and count are requested.
    got = @dplyr julia_only=true d |> filter(x > 0) |> group_by(k) |>
        summarise(m=mean(x), rows=n()) |> filter(rows > 1) |> arrange(m)
    @test got == DataFrame(k=[2], m=[2.0^62], rows=UInt32[2])
    for query in (:(group_by(k); summarise(m=mean(x), s=sum(k))),
                  :(group_by(k); summarise(m=mean(x), s=maximum(x))),
                  :(group_by(k, x); summarise(rows=n())))
        @test isnothing(TableAlgebra.dense_reduction(d, TableAlgebra.plan(query)..., nothing))
    end
end

@testset "Julia-only grouped reduction semantics" begin
    d = DataFrame(k=[1, 1, 1], x=[2^53, 1, -2^53])
    single = @dplyr julia_only=true d |> group_by(k) |> summarise(m=mean(x))
    shared = @dplyr julia_only=true d |> group_by(k) |> summarise(m=mean(x), rows=n())
    @test only(single.m) === 1/3
    @test single.m == shared.m
    d[!, :x] = [2^53, 1, missing]
    @test ismissing(only((@dplyr julia_only=true d |> group_by(k) |> summarise(m=mean(x))).m))
    @test only((@dplyr julia_only=true d |> group_by(k) |> summarise(m=mean(x, na_rm=true))).m) === 2.0^52

    zero_keys = DataFrame(k=[-0.0, 0.0], x=[1, 2])
    native = @dplyr zero_keys |> group_by(k) |> summarise(rows=n(), total=sum(x))
    pure = @dplyr julia_only=true zero_keys |> group_by(k) |> summarise(rows=n(), total=sum(x))
    @test isequal(native, pure)
    @test isequal(pure, DataFrame(k=[-0.0], rows=UInt32[2], total=[3]))
end

@testset "Julia-only shared group partition" begin
    hi = typemax(Int64)
    d = DataFrame(k=[2, 1, 1, 1, 1, 1], label=[missing, "b", "a", "b", "a", "b"],
                  x=[missing, hi, 2^53, 1, 1, -1])
    p = TableAlgebra.plan(:(group_by(k, label); summarise(total=sum(x), rows=n())))
    out = TableAlgebra.run_julia(d, p...)
    @test isequal(out, DataFrame(k=[1, 1, 2], label=["a", "b", missing],
                                 total=[2^53 + 1, hi, missing], rows=UInt32[2, 3, 1]))
    @test eltype(out.total) === Union{Missing,Int64}
    @test eltype(out.rows) === UInt32
    @test_throws OverflowError TableAlgebra.run_julia(d[1:5, :], p...)

    got = @dplyr julia_only=true d |> group_by(label) |>
        summarise(s=sum(x, na_rm=true), m=mean(x, na_rm=true), rows=n()) |>
        filter(rows >= 2) |> arrange(desc(s))
    @test got.label == ["b", "a"]
    @test got.s == [hi, 2^53 + 1]
    @test got.m == [Float64(hi) / 3, 2.0^52]

    # The final sort must retain key order on ties, not first appearance.
    tied = DataFrame(k=["b", missing, "a", "c"], x=[2^53 + 1, 2^53 + 1, 2^53 + 1, 2^53])
    kept = @dplyr julia_only=true tied |> group_by(k) |> summarise(s=sum(x), rows=n()) |>
        filter(s >= 9007199254740993) |> arrange(rows)
    @test isequal(kept.k, ["a", "b", missing])

    # Filters can introduce inputs before the keys. Sum each group in input order.
    values = DataFrame(x=[1e16, 2., -1e16, 1., 3., NaN], k=[2, 1, 2, 2, 1, 1],
                       valid=[1, 1, 1, 1, missing, 1])
    p = TableAlgebra.plan(:(filter(valid > 0); filter(x < 1e17); group_by(k); summarise(s=sum(x))))
    @test TableAlgebra.run_julia(values, p...) == DataFrame(k=[1, 2], s=[2., 1.])
    @test (@dplyr julia_only=true values |> filter(k > 2) |> group_by(k) |>
        summarise(s=sum(x), rows=n())) == DataFrame(k=Int[], s=Float64[], rows=UInt32[])
end

@testset "Grouped extrema with scalar callbacks" begin
    expected = DataFrame(k=[1, 2], lo=[20., 50.], hi=[40., 50.], p90=[38., 50.], rows=UInt32[2, 1])
    for x in ([50, 20, 40], [50., 20., 40.])
        d = DataFrame(k=[2, 1, 1], x=x)
        got = @dplyr d |> group_by(k) |>
            summarise(lo=minimum(x), hi=maximum(x), p90=quantile(x, 0.9), rows=n())
        pure = @dplyr julia_only=true d |> group_by(k) |>
            summarise(lo=minimum(x), hi=maximum(x), p90=quantile(x, 0.9), rows=n())
        for out in (got, pure)
            @test isequal(out, expected)
            @test eltype.(eachcol(out)) == eltype.(eachcol(expected))
        end
    end

    # Callbacks run in output order, then key order, without probing a group twice.
    calls = Tuple{Int,Int}[]
    record(x, id) = (push!(calls, (id, first(x))); first(x))
    d = DataFrame(k=[2, 1, 1], x=[50, 20, 40])
    out = @dplyr d |> group_by(k) |>
        summarise(a=record(x, 1), hi=maximum(x), lo=minimum(x), b=record(x, 2), rows=n())
    @test calls == [(1, 20), (1, 50), (2, 20), (2, 50)]
    @test out == DataFrame(k=[1, 2], a=[20, 50], hi=[40., 50.], lo=[20., 50.], b=[20, 50], rows=UInt32[2, 1])

    zeros = DataFrame(k=[-0., 0.], x=[-0., 0.])
    signed = @dplyr zeros |> group_by(k) |>
        summarise(lo=minimum(x), hi=maximum(x), p90=quantile(x, 0.9), rows=n())
    @test isequal(signed, DataFrame(k=[-0.], lo=[-0.], hi=[0.], p90=[0.], rows=UInt32[2]))

    exact = DataFrame(k=[1, 1, 1], x=[2^53, 1, -2^53])
    stats(d) = @dplyr d |> group_by(k) |> summarise(m=mean(x), s=sum(x), head=first(x))
    @test stats(exact) == DataFrame(k=[1], m=[1/3], s=[1], head=[2^53])
    @test_throws OverflowError stats(DataFrame(k=[1, 1], x=[typemax(Int64), 1]))
    @test ismissing(only(stats(DataFrame(k=[1, 1], x=[1, missing])).m))

    d = DataFrame(k=[1, 1], x=[1, 2])
    replace_x(k) = (d[!, :x] = [1, missing]; first(k))
    changed = @dplyr d |> group_by(k) |> summarise(t=replace_x(k), lo=minimum(x), hi=maximum(x))
    @test ismissing(only(changed.lo)) && ismissing(only(changed.hi))

    labeled = DataFrame(k=[1, 1], x=[1, 2])
    colmetadata!(labeled, :x, "label", "value"; style=:note)
    result = @dplyr labeled |> group_by(k) |> summarise(x=minimum(x), hi=maximum(x), t=first(k))
    @test colmetadata(result, :x, "label") == "value"
end

@testset "Scalar summaries over fresh and external groups" begin
    df = DataFrame(k=[2, 1, 2, 1], x=[10, 20, 30, 40])
    calls = Int[]
    f(x) = (push!(calls, first(x)); sum(x))
    got = @dplyr df |> group_by(k) |> summarise(s=f(x), rows=n())
    @test got == DataFrame(k=[1, 2], s=[60, 40], rows=UInt32[2, 2])
    @test calls == [20, 10]
    subset = groupby(df, :k; sort=true)[[2]]
    @test (@dplyr subset summarise(s=f(x))) == DataFrame(k=[2], s=[40])
    @test (@dplyr subset |> group_by(k) |> summarise(s=f(x))) == DataFrame(k=[2], s=[40])
    # Resolving the callable can mutate the keys before the second grouping.
    resolve() = (df.k .= 1; f)
    @test (@dplyr df |> group_by(k) |> summarise(s=resolve()(x))) == DataFrame(k=[1], s=[100])
    @test calls == [20, 10, 10, 10, 10]
end

@testset "Grouped summary prefix" begin
    df = DataFrame(species=["droid", missing, "droid", missing, "human"],
                   fleet=[2, 1, 2, 1, 1], mass=[missing, 3, 4, 2, 100])
    got = @dplyr df |> group_by(species, fleet) |>
        summarize(rows = n(), total = sum(mass, na_rm = true), raw = sum(mass)) |>
        filter(rows > 1) |> arrange(desc(total))
    @test isequal(got, DataFrame(species=[missing, "droid"], fleet=[1, 2], rows=UInt32[2, 2],
                                total=[5.0, 4.0], raw=[5.0, missing]))

    expanded = macroexpand(@__MODULE__, :(@dplyr df |> group_by(fleet) |> summarise(rows = n()) |> arrange(rows)))
    has_ref(x, ref) = x === ref
    has_ref(x::Expr, ref) = any(a -> has_ref(a, ref), x.args)
    @test has_ref(expanded, GlobalRef(TableAlgebra, :run_plan))

    # A Julia callback can appear on either side of the native summary.
    function with_callbacks(df, shift, visit)
        @dplyr df |> mutate(x = shift.(fleet)) |> group_by(species) |>
            summarise(total = sum(x)) |> mutate(score = visit.(total)) |> arrange(score)
    end
    calls = Float64[]
    offset = 2
    out = with_callbacks(df, x -> x + offset, x -> (push!(calls, x); -x))
    @test calls == [8, 3, 6]
    @test isequal(out.species, ["droid", missing, "human"])
    @test_throws ErrorException with_callbacks(df, identity, x -> error("callback failed"))

    grouped = groupby(df, :species; skipmissing=true)
    @test (@dplyr grouped |> group_by(fleet) |> summarise(rows = n()) |> arrange(fleet)) ==
        DataFrame(fleet=[1, 2], rows=UInt32[1, 2])
    @test (@dplyr grouped |> group_by(fleet; add=true) |> summarise(rows = n()) |> arrange(fleet)) ==
        DataFrame(species=["human", "droid"], fleet=[1, 2], rows=UInt32[1, 2])
    @test (@dplyr df |> group_by(fleet) |> summarise(species_n = n_distinct(species)) |> arrange(fleet)) ==
        DataFrame(fleet=[1, 2], species_n=[2, 1])
end
