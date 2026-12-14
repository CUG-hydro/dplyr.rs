module NativeSegmentTests

using Test, DataFrames, Dates, TableAlgebra

# Count actual ABI crossings, not syntax matches in a macro expansion.
const native = Ref{Ptr{Cvoid}}(C_NULL)
const segments = Vector{UInt32}[]
function counted(inputs, width, rows, steps, count, ctx, emit)::Ptr{Cchar}
    push!(segments, [unsafe_load(steps, i).op for i in 1:Int(count)])
    ccall(native[], Ptr{Cchar}, (Ptr{TableAlgebra.Input}, Csize_t, Csize_t, Ptr{TableAlgebra.Step}, Csize_t, Ptr{Cvoid}, Ptr{Cvoid}),
          inputs, width, rows, steps, count, ctx, emit)
end

@testset "native segments and Julia boundaries" begin
    df = DataFrame(k=[2, 1, 2, 3], x=[4, 3, 8, 2])
    original = copy(df)
    query(d) = @dplyr d |> group_by(k) |> summarise(total=sum(x)) |> filter(total > 1) |> arrange(desc(total))
    above(d, level) = @dplyr d |> group_by(k) |> summarise(total=sum(x)) |>
        filter(total > !!level) |> arrange(desc(total))
    from_key(d, level) = @dplyr d |> group_by(k) |> summarise(rows=n()) |>
        filter(k >= !!level) |> arrange(k)
    native[] = TableAlgebra.postptr[]
    countedptr = @cfunction(counted, Ptr{Cchar}, (Ptr{TableAlgebra.Input}, Csize_t, Csize_t, Ptr{TableAlgebra.Step}, Csize_t, Ptr{Cvoid}, Ptr{Cvoid}))
    try
        for entry in (native[] == C_NULL ? (C_NULL,) : (C_NULL, countedptr))
            TableAlgebra.postptr[] = entry
            fused = entry != C_NULL
            empty!(segments)
            @test query(df) == DataFrame(k=[2, 1, 3], total=[12, 3, 2])
            @test segments == (fused ? [[12, 15, 18, 30]] : [])
            empty!(segments)

            # Reuse one expansion with different values and numeric representations.
            @test above(df, 2).k == [2, 1]
            @test above(df, 3.5).k == [2]
            @test above(df, 12).k == Int[]
            # Floating thresholds on integer totals use Julia's mixed-type comparison.
            expected = [[12, 15, 18, 30], [12, 15, 18, 30]]
            @test segments == (fused ? expected : [])
            empty!(segments)

            let data = DataFrame(k=[1, 1, 2, 2, 3, 3], x=[-3., -1.5, -1.5, 2., 2., 3.],
                                 y=[8., -1.5, -1.5, missing, 2., NaN])
                select_groups(d, bound) = @dplyr d |> filter(x > -2.25) |> group_by(k) |>
                    summarise(total=sum(y, na_rm=true)) |> filter(total >= !!bound) |>
                    arrange(desc(total), k)
                @test select_groups(data, -1.5).k == [3, 1, 2]
                @test select_groups(data, -1).k == [3]
                @test segments == (fused ? [[6, 12, 15, 25, 30, 31], [6, 12, 15, 19, 30, 31]] : [])
            end
            empty!(segments)

            let lo = 2, hi = 12.0
                out = @dplyr df |> group_by(k) |> summarise(total=sum(x)) |>
                    filter(total > !!lo) |> filter(total < !!hi) |> arrange(k)
                @test out.k == [1]
                @test isempty(segments)
            end
            empty!(segments)
            for (keys, level, expected) in (
                (["南", "东", "南"], "北", ["南"]),
                (Date.([2021, 2023, 2021]), Date(2022), [Date(2023)]),
                (DateTime.([2023, 2021, 2021]), DateTime(2023), [DateTime(2023)]),
                (BitVector([true, false, true]), true, [true]),
                ([1, 2, 3], Int32(2), [2, 3]),
                ([1., 2., 3.], 1.5f0, [2., 3.]))
                data = DataFrame(k=keys)
                got = from_key(data, level)
                @test got.k == expected && eltype(got.k) === eltype(keys)
                @test got.rows == [count(==(x), keys) for x in expected]
                @test data.k == keys
                op = level isa Float32 ? 25 : 19
                @test segments == (fused ? [[12, 13, op, 30]] : [])
                empty!(segments)
            end

            let site = "北", day = Date(2020), flag = true, level = 5
                data = DataFrame(site=["北", "南", "北", "北"], day=Date.([2020, 2020, 2020, 2021]),
                                 flag=[true, false, true, true], x=[4, 5, 6, 7])
                got = @dplyr data |> group_by(site, day, flag) |> summarise(total=sum(x)) |>
                    filter(site == !!site) |> filter(day >= !!day) |> filter(flag == !!flag) |>
                    filter(total > !!level) |> arrange(desc(total))
                @test got.total == [10, 7] && got.day == [Date(2020), Date(2021)]
                @test segments == (fused ? [[12, 12, 12, 15, 22, 19, 22, 18, 30]] : [])
            end
            empty!(segments)
            let data = DataFrame(k=group_key(["c", "a", "a"])), level = "b"
                got = @dplyr data |> group_by(k) |> summarise(rows=n()) |>
                    filter(k == !!level) |> arrange(k)
                @test isempty(got.k) && eltype(got.k) === String
                @test segments == (fused ? [[12, 13, 22, 30]] : [])
            end
            empty!(segments)
            let data = DataFrame(k=[missing, "a", "c", "d"]), lo = "b", hi = "d"
                got = @dplyr data |> group_by(k) |> summarise(rows=n()) |>
                    filter(k > !!lo) |> filter(k != !!hi) |> arrange(k)
                @test got.k == ["c"]
                @test segments == (fused ? [[12, 13, 20, 18, 20, 23, 30]] : [])
            end
            empty!(segments)
            @test above(df, [3, 11, 1]).k == [2, 3]
            @test above(df, missing).k == Int[]
            @test isempty(segments)
            @test above(df, 2^53 + 1).k == Int[]
            @test segments == (fused ? [[12, 15, 18, 30]] : [])
            empty!(segments)
            let level = 3, (>) = (a, b) -> a < b
                out = @dplyr df |> group_by(k) |> summarise(total=sum(x)) |>
                    filter(total > !!level) |> arrange(k)
                @test out.k == [3]
            end
            @test isempty(segments)

            # A partial second sort must not leak its first key into the native plan.
            partial = @dplyr df |> group_by(k) |> summarise(total=sum(x)) |>
                arrange(desc(total)) |> arrange(k, by_group=false)
            @test partial.k == [1, 2, 3]
            @test segments == (fused ? [[12, 15, 30]] : [])
            empty!(segments)

            # Returned filters retain their unfiltered parent. Views (including
            # repeated, non-contiguous rows) must be interpreted in view order.
            v = @dplyr df |> group_by(k) |> summarise(total=sum(x)) |> filter(total > 2)
            @test v isa SubDataFrame && parent(v).total == [3., 12., 2.]
            @test query(view(df, [3, 1, 3, 2], :)).total == [20., 3.]
            @test isempty(segments)

            # Mixed comparisons outside the ABI's exact range stay in Julia.
            big = DataFrame(k=[1, 2], x=[2.0^53, 2.0^53 + 2])
            precise = @dplyr big |> group_by(k) |> summarise(v=minimum(x)) |>
                filter(v < 9007199254740993) |> arrange(k)
            @test precise.k == [1] && isempty(segments)
            counts = @dplyr df |> group_by(k) |> summarise(rows=n()) |> filter(rows > 1.5) |> arrange(k)
            @test counts.k == [2] && isempty(segments)
            nullable = DataFrame(k=[missing, "a", "b"], x=1:3)
            ordered = @dplyr nullable |> group_by(k) |> summarise(n=n()) |> arrange(desc(k))
            @test isequal(ordered.k, ["b", "a", missing]) && isempty(segments)

            zeros = DataFrame(k=[1, 2, 3, 4], x=[0., -0., -0., 0.])
            ties = @dplyr zeros |> group_by(k) |> summarise(v=minimum(x)) |> arrange(desc(k)) |> arrange(v)
            @test ties.k == [4, 3, 2, 1] && signbit.(ties.v) == signbit.(reverse(zeros.x))
            empty!(segments)

            let seen = Int[]
                (>) = (a, b) -> (push!(seen, a); a < b)
                out = @dplyr df |> filter(x > 5) |> group_by(k) |> summarise(total=sum(x)) |> arrange(total)
                @test seen == df.x && out.total == [2., 3., 4.]
                @test length(segments) == Int(fused)
            end
            empty!(segments)
            let seen = Int[], (>) = (a, b) -> a < b
                sum = x -> (push!(seen, length(x)); -Base.sum(x))
                out = @dplyr df |> group_by(k) |> summarise(total=sum(x)) |> filter(total > -2) |> arrange(total)
                @test seen == [1, 2, 1]
                @test out.total == [-12, -3]
            end
            let seen = Bool[]
                sum = (x; na_rm=false) -> (push!(seen, na_rm); -Base.sum(x))
                got = @dplyr df |> group_by(k) |> summarise(v=sum(x, na_rm=true)) |> arrange(k)
                @test got.v == [-3, -12, -2] && seen == [true, true, true]
            end
            let seen = Int[]
                # A Julia stage can even change the binding used by the next summary.
                sum = Base.sum
                swap(x) = (sum = ys -> (push!(seen, length(ys)); -Base.sum(ys)); x)
                got = @dplyr df |> mutate(v=swap(x)) |> summarise(s=sum(v))
                @test got.s == [-17] && seen == [4]
            end
            @test isempty(segments)

            seen = Float64[]
            held = Ref{Any}()
            offset = 2
            callback(x) = (held[] = x; append!(seen, x); x .+ offset)
            out = @dplyr df |> group_by(k) |> summarise(total=sum(x)) |> arrange(desc(total)) |>
                mutate(score=callback(total)) |> group_by(k) |> summarise(high=maximum(score)) |> arrange(high)
            @test seen == held[] == [12., 3., 2.]
            @test out.high == [4., 5., 14.]
            out.high[1] = 0
            @test held[] == [12., 3., 2.] && df == original
            @test length(segments) == 2 * Int(fused)

            empty!(segments)
            empty!(seen)
            fail(x) = (push!(seen, x); x == 3 && error("stop"); x)
            @test_throws ErrorException (@dplyr df |> group_by(k) |> summarise(total=sum(x)) |> arrange(desc(total)) |>
                mutate(score=fail.(total)) |> group_by(k) |> summarise(high=maximum(score)) |> arrange(high))
            @test seen == [12., 3.] && length(segments) == Int(fused)
        end
    finally
        TableAlgebra.postptr[] = native[]
    end
end

@testset "julia_only is local to one query" begin
    df = DataFrame(k=[2, 1, 2], x=[2^53, 3, 1])
    limit = 3
    run, post = TableAlgebra.runptr[], TableAlgebra.postptr[]
    native[] = run
    countedptr = @cfunction(counted, Ptr{Cchar}, (Ptr{TableAlgebra.Input}, Csize_t, Csize_t, Ptr{TableAlgebra.Step}, Csize_t, Ptr{Cvoid}, Ptr{Cvoid}))
    empty!(segments)
    try
        TableAlgebra.runptr[] = TableAlgebra.postptr[] = countedptr
        out = @dplyr julia_only=true df |> group_by(k) |> summarise(total=sum(x)) |>
            filter(total > !!limit) |> arrange(desc(total))
        @test out == DataFrame(k=[2], total=[2^53 + 1])
        @test eltype(out.total) === Int64
        grouped = @dplyr julia_only=true df begin
            mutate(y = identity(x))
            group_by(k)
            summarise(across(y, sum), rows = n())
        end
        @test grouped == DataFrame(k=[1, 2], y=[3, 2^53 + 1], rows=UInt32[1, 2])
        @test (@dplyr julia_only=true summarise(df; s=sum(x), by=nothing)).s == [2^53 + 4]
        @test isempty(segments)
        @test (@dplyr julia_only=false df |> group_by(k) |> summarise(s=sum(x))).s == [3, 2^53 + 1]
        @test segments == [[12, 15]]
    finally
        TableAlgebra.runptr[], TableAlgebra.postptr[] = run, post
    end
    @test_throws ArgumentError macroexpand(@__MODULE__, :(@dplyr julia_only=1 df summarise(s=sum(x))))
end

end
