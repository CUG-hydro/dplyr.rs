# From the repository root: julia --project=bench paper/code/packed_keys.jl OLD_LIB NEW_LIB
# OLD_LIB and NEW_LIB are release builds of the native library at 558ddb2 and f6db250.
using DataFrames, Serialization

function compare(old, new)
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=bench --threads=1 $(@__FILE__)`
    function runlib(path)
        child = addenv(cmd, "DPLYR_JL_LIBRARY" => abspath(path), "POLARS_MAX_THREADS" => "1",
                       "OPENBLAS_NUM_THREADS" => "1", "OMP_NUM_THREADS" => "1")
        open(deserialize, child, "r")
    end

    println("pair,first,case,rows,control_us,packed_us")
    for i in 1:6
        order = isodd(i) ? (old, new) : (new, old)
        pair = map(runlib, order)
        a, b = isodd(i) ? pair : reverse(pair)
        first = isodd(i) ? "control" : "packed"
        for ((name, x, tx), (other, y, ty)) in zip(a, b)
            @assert name == other && isequal(x, y)
            @assert map(eltype, eachcol(x)) == map(eltype, eachcol(y))
            println("$i,$first,$name,$(size(x, 1)),$tx,$ty")
        end
    end
end

if !isempty(ARGS)
    compare(ARGS...)
    exit()
end

using Random, Statistics, TableAlgebra, TidyPolars

function trial(name, query, df)
    result = query(df)
    GC.gc()
    times = map(1:13) do _
        start = time_ns()
        for _ in 1:3
            out = query(df)
            GC.@preserve out time_ns()
        end
        (time_ns() - start) / 3000  # microseconds per call
    end
    (name, result, median(times))
end

function three_keys(df)
    @dplyr df |> group_by(area, code, stage) |>
        summarise(total=sum(value), n=n(), m=mean(value)) |>
        filter(n >= 2) |> arrange(desc(total), stage)
end

function two_keys(df)
    @dplyr df |> group_by(stage, area) |>
        summarise(minstage=minimum(stage), n=n(), high=maximum(value))
end

function prefilter(df)
    @dplyr df |> filter(value > 2) |> group_by(area, stage) |> summarise(n=n())
end

function cases(n)
    Random.seed!(84023)
    df = DataFrame(area=rand(["华东/分区-$i" for i in 1:75], n), code=rand(-4:10, n),
                   stage=rand(-8:12, n), value=rand(-35:70, n))
    results = [trial("region", three_keys, df), trial("prefilter", prefilter, df),
               trial("sorted", three_keys, sort(df, [:area, :code, :stage]))]
    df.area = rand(typemax(Int)-330:typemax(Int), n)
    push!(results, trial("repeatkey", two_keys, df))
    df.stage = rand(0:40, n)
    allowmissing!(df, :stage)
    push!(results, trial("nullable_type", two_keys, df))
    df.stage[1:37:end] .= missing
    push!(results, trial("incomplete", two_keys, df))
    df.stage = rand(-1000:1000, n)
    df.area = rand(Int, n)
    push!(results, trial("large_span", two_keys, df))
    df.area = rand(["a", "", "a\0", "Δ", "b", "aa"], n)
    df.stage = rand(-1:1, n)
    push!(results, trial("shortkeys", three_keys, df))
end

serialize(stdout, cases(32_768))
