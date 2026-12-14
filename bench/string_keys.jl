# julia --project=julia bench/string_keys.jl ordered|shuffled|high [--once]
using DataFrames, TableAlgebra, Random, Statistics

stats(d) = @dplyr d |>
    group_by(site) |>
    summarise(rows = n(), total = sum(value))

function fixture(layout, n)
    groups = layout == "high" ? n ÷ 10 : 200
    ids = mod.(0:n-1, groups) .+ 1
    if layout == "ordered"
        sort!(ids)
    elseif layout in ("shuffled", "high")
        shuffle!(Xoshiro(19), ids)
    else
        error("unknown layout: $layout")
    end
    labels = ["site_" * lpad(i, 6, '0') for i in 1:groups]
    DataFrame(site=labels[ids], value=mod.(1:n, 13); copycols=false)
end

function measure(d)
    out = stats(d)
    ref = combine(groupby(d, :site; sort=true), nrow => :rows, :value => sum => :total)
    @assert isequal(out, ref)
    warm = median([(@elapsed stats(d)) * 1000 for _ in 1:9])
    bytes = @allocated stats(d) # Julia heap only; excludes native allocations.
    (; warm_ms=round(warm; digits=2), julia_mib=round(bytes / 2^20; digits=2))
end

let layout = first(ARGS)
    d = fixture(layout, 1_000_000)
    if ARGS == [layout, "--once"]
        t = time_ns()
        Base.invokelatest(stats, d)
        println((time_ns() - t) / 1e6)
    else
        only(ARGS)
        println(layout, " ", measure(d))
    end
end
