# Called by session.py. A new Julia process evaluates four edits in one session.
using DataFrames
if ARGS[1] == "tidier"
    using TidierData
else
    using TableAlgebra, TidyPolars
    workload = joinpath(dirname(pathof(TableAlgebra)), "precompile.jl")
    @assert iszero(filesize(workload)) == (ARGS[1] == "no_workload")
end

function fixture(path)
    site, year, flow = Int[], Int[], Int[]
    for row in eachline(path)
        a, b, c = split(row, ',')
        push!(site, parse(Int, a))
        push!(year, parse(Int, b))
        push!(flow, parse(Int, c))
    end
    DataFrame(; site, year, flow)
end

function query(keys, cutoff)
    if ARGS[1] == "tidier"
        ungroup = keys == "site" ? "" : "@ungroup()"
        return """@chain d begin
            @group_by($keys)
            @summarize(peak = maximum(flow), low = minimum(flow))
            $ungroup
            @filter(peak >= $cutoff)
            @arrange($keys)
        end"""
    end
    """@dplyr d |> group_by($keys) |>
        summarise(peak = maximum(flow), low = minimum(flow)) |>
        filter(peak >= $cutoff) |> arrange($keys)"""
end

# Construct the source before timing, but parse and evaluate it inside the timer.
d = fixture(ARGS[2])
function measure(source)
    start = time_ns()
    result = Core.eval(Main, Meta.parse(source))
    (time_ns() - start, result)
end

edits = (("site", 950), ("site", 990), ("site, year", 990), ("site, year", 950))
results = [measure(query(keys, cutoff)) for (keys, cutoff) in edits]
for (i, (ns, out)) in enumerate(results)
    println(ns / 1e6)
    open(joinpath(ARGS[3], "$i.csv"), "w") do io
        println(io, join(names(out), ','))
        for row in eachrow(out)
            println(io, join(row, ','))
        end
    end
end
