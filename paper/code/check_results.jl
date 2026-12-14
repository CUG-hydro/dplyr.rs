# From the repository root: julia --project=bench paper/code/check_results.jl
using Random, Test, TidyPolars
include("stations.jl")

@testset "Seven observations" begin
    @test isequal(result, DataFrame(site=["A", "B", "C"], rows=[3, 2, 2], used=[2, 2, 0],
                                    rate=[0.5, 0.0, missing]))
    @test (@dplyr result filter(rate >= 0.5)).site == ["A"]
    @test report(obs, 101.0).rate[1] == 0.0
end

@testset "A local maximum computes the range" begin
    data = DataFrame(site=[22, 22], year=[2016, 2016], flow=[5, 990])
    peaks = @dplyr data |> group_by(site, year) |> summarise(peak=maximum(flow))
    @test peaks.peak == [990]
    let maximum = x -> Base.maximum(x) - Base.minimum(x)
        ranges = @dplyr data |> group_by(site, year) |> summarise(peak=maximum(flow))
        @test ranges.peak == [985]
    end
end

# Export only numbers, missing values and single-letter site codes.
function export_table(dir, name, df)
    open(joinpath(dir, "$name.csv"), "w") do io
        println(io, join(names(df), ','))
        for row in eachrow(df)
            println(io, join(row, ','))
        end
    end
end

function sample_sites(rng, n)
    flows = [98.0, 99.0, 100.0, 101.0, 102.0, NaN, missing]
    # A has tied maxima, B has no usable values, and C is exactly at the limit.
    site = ["A", "A", "B", "B", "C", missing, rand(rng, ["D", "E", missing], n)...]
    flow = [101.0, 101.0, NaN, missing, 100.0, 99.0, rand(rng, flows, n)...]
    order = randperm(rng, length(site))
    DataFrame(id=eachindex(order), site=site[order], flow=flow[order])
end

@testset "Station workflows" begin
    rng = Xoshiro(7081)
    lookup = DataFrame(site=["A", "A", "B", "D", missing], zone=1:5)
    mktempdir() do root
        export_table(root, "lookup", lookup)
        for i in 1:100
            dir = mkdir(joinpath(root, string(i)))
            data = sample_sites(rng, i)
            original = copy(data)
            export_table(dir, "data", data)
            export_table(dir, "rates", report(data, 100.0))
            stats = @dplyr data |> filter(isfinite(flow)) |> group_by(site) |>
                summarise(rows=n(), peak=maximum(flow), total=sum(flow))
            export_table(dir, "stats", stats)
            peaks = @dplyr data |> filter(isfinite(flow)) |> group_by(site) |>
                slice_max(flow; n=1) |> ungroup() |> arrange(site, id)
            export_table(dir, "peaks", peaks)
            joined = @dplyr data left_join(lookup, by=site)
            export_table(dir, "joined", joined)
            @test isequal(data, original)
        end
        script = joinpath(@__DIR__, "check_results.R")
        run(`Rscript --vanilla $script $root`)
    end
end
