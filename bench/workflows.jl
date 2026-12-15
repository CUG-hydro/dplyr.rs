using DataFrames, Statistics

include("engine.jl")

# The fixture writer emits only unquoted codes, numbers and NA.
function read_fixture(path)
    open(path) do io
        names = split(readline(io), ',')
        column(name) = name == "species" ? Union{Missing,String}[] :
                       name in ("height", "stage") ? Union{Missing,Int}[] :
                       name in ("chol", "platelet") ? Union{Missing,Float64}[] :
                       name in ("year", "wind", "pressure", "id", "day", "store") ? Int[] :
                       name in ("name", "carrier", "origin", "sex") ? String[] : Float64[]
        columns = AbstractVector[column(name) for name in names]
        for line in eachline(io)
            for (v, s) in zip(columns, split(line, ','))
                T = Base.nonmissingtype(eltype(v))
                value = s == "NA" ? (Missing <: eltype(v) ? missing : NaN) :
                        T === String ? String(s) : parse(T, s)
                push!(v, value)
            end
        end
        DataFrame(columns, Symbol.(names); copycols=false)
    end
end

workload == "inventory" && include("inventory.jl")
if workload == "inventory"
    d = read_inventory(path)
    mode == "verify" && check_inventory()
elseif workload == "pbc"
    d = read_fixture(joinpath(path, "pbcseq.csv"))
    const patients = read_fixture(joinpath(path, "pbc.csv"))
else
    d = read_fixture(path)
end
workload == "flight_peaks" && (d.flight_row = axes(d, 1))
center(x) = x .- mean(x)
square(x) = x^2

# Huber IRLS with a fixed cutoff in sales units and an initial least-squares fit.
function huber_slope(temperature::AbstractVector{Float64}, y::AbstractVector{Float64})
    indices = eachindex(temperature, y)
    mean_temperature = mean(temperature)
    intercept = slope = 0.0
    for iter in 1:100
        cutoff = iter == 1 ? Inf : 7.0
        sw = sx = sy = sxx = sxy = 0.0
        @inbounds for i in indices
            x = temperature[i] - mean_temperature
            sales = y[i]
            residual = abs(sales - (intercept + slope * x))
            w = residual <= cutoff ? 1.0 : cutoff / residual
            sw += w
            sx += w * x
            sy += w * sales
            sxx += w * (x * x)
            sxy += w * (x * sales)
        end
        det = sw * sxx - sx * sx
        det > 0 || error("singular fit")
        a = (sy * sxx - sx * sxy) / det
        b = (sw * sxy - sx * sy) / det
        iter > 1 && max(abs(a - intercept), abs(b - slope)) <= 1e-8 && return b
        intercept, slope = a, b
    end
    error("Huber fit did not converge")
end

code = if engine == "DataFramesMeta.jl"
    queries = (
        species = """@chain d begin
            groupby(:species; sort=true)
            @combine(:rows = length(:height), :height = mean(skipmissing(:height)))
            @subset(:rows .> 1)
            sort!([order(:rows; rev=true), :species])
        end""",
        hurricanes = """@chain d begin
            groupby([:year, :name]; sort=true)
            @combine(:peak = maximum(:wind), :low = minimum(:pressure))
            @subset(:peak .>= 96)
            sort!([:year, order(:peak; rev=true), :name])
        end""",
        annual_peaks = """let peaks = @combine(groupby(d, :year; sort=true), :peak = maximum(:wind))
            @chain d begin
                innerjoin(peaks; on=:year)
                @subset(:wind .== :peak)
                @select(:year, :name, :peak)
                unique!
                sort!([order(:peak; rev=true), :year, :name])
            end
        end""",
        strong_winds = """@chain d begin
            @rename(:wind_kt = :wind)
            @subset(:wind_kt .>= 64)
            @select(:year, :name, :wind_kt)
        end""",
        huber = """@combine(groupby(d, :store; sort=true), :slope = huber_slope(:temperature, :sales))""",
    )
    queries[Symbol(workload)]
elseif workload == "inventory"
    engine == "TidyPolars" ? """inventory_table(@dplyr d |> group_by(sku) |>
        summarise(policy = inventory_policy(demand)))""" :
        """inventory_table(sort!(@chain(d, @group_by(sku),
                        @summarize(policy = ~inventory_policy(demand))), :sku))"""
elseif workload == "huber"
    engine == "TidyPolars" ? """@dplyr d |> group_by(store) |>
        summarise(slope = huber_slope(temperature, sales))""" :
        """sort!(@chain(d, @group_by(store),
                        @summarize(slope = ~huber_slope(temperature, sales))), :store)"""
elseif workload == "pbc"
    engine == "TidyPolars" ? """@dplyr d |> filter(day > 0, !ismissing(chol), !ismissing(platelet)) |>
        inner_join(patients, by=id) |> group_by(stage, sex) |>
        summarise(visits = n(), average = mean(chol)) |> arrange(stage, sex)""" :
        """@chain d begin
            @filter(day > 0, !ismissing(chol), !ismissing(platelet))
            @inner_join(patients, id)
            @group_by(stage, sex)
            @summarize(visits = n(), average = mean(chol))
            @ungroup()
            @arrange(stage, sex)
        end"""
elseif workload == "species"
    engine == "TidyPolars" ? """@dplyr d |> group_by(species) |>
        summarise(rows = n(), height = mean(height, na_rm = true)) |>
        filter(rows > 1) |> arrange(desc(rows), species)""" :
        """@chain d begin
            @group_by(species)
            @summarize(rows = n(), height = mean(skipmissing(height)))
            @filter(rows > 1)
            @arrange(desc(rows), species)
        end"""
elseif workload == "hurricanes"
    engine == "TidyPolars" ? """@dplyr d |> group_by(year, name) |>
        summarise(peak = maximum(wind), low = minimum(pressure)) |>
        filter(peak >= 96) |> arrange(year, desc(peak), name)""" :
        """@chain d begin
            @group_by(year, name)
            @summarize(peak = maximum(wind), low = minimum(pressure))
            @ungroup()
            @filter(peak >= 96)
            @arrange(year, desc(peak), name)
        end"""
elseif workload == "annual_peaks"
    engine == "TidyPolars" ? """let peaks = @dplyr d |> group_by(year) |> summarise(peak = maximum(wind))
        @dplyr d |> inner_join(peaks, by=year) |> filter(wind == peak) |>
            distinct(year, name, peak) |> arrange(desc(peak), year, name)
    end""" : """let peaks = @chain(d, @group_by(year), @summarize(peak = maximum(wind)))
        @chain d begin
            @inner_join(peaks, year)
            @filter(wind == peak)
            @select(year, name, peak)
            @distinct(year, name, peak)
            @arrange(desc(peak), year, name)
        end
    end"""
elseif workload == "strong_winds"
    engine == "TidyPolars" ? """@dplyr d |> rename(wind_kt=wind) |>
        filter(wind_kt >= 64) |> select(year, name, wind_kt)""" :
        """@chain d begin
            @rename(wind_kt = wind)
            @filter(wind_kt >= 64)
            @select(year, name, wind_kt)
        end"""
elseif workload == "flight_delays"
    engine == "TidyPolars" ? """@dplyr d |> filter(!isnan(dep_delay)) |> group_by(origin, carrier) |>
        summarise(rows = n(), average = mean(dep_delay)) |>
        filter(rows >= 2, average > 10) |> arrange(desc(average), origin, carrier)""" :
        """@chain d begin
            @filter(!isnan(dep_delay))
            @group_by(origin, carrier)
            @summarize(rows = n(), average = mean(dep_delay))
            @ungroup()
            @filter(rows >= 2, average > 10)
            @arrange(desc(average), origin, carrier)
        end"""
elseif workload == "flight_peaks"
    # TidierData joins do not guarantee the left input order.
    engine == "TidyPolars" ? """let peaks = @dplyr d |> filter(!isnan(dep_delay)) |> group_by(origin) |>
            summarise(peak = maximum(dep_delay))
        @dplyr d |> inner_join(peaks, by=origin) |> filter(dep_delay == peak)
    end""" : """let peaks = @chain(d, @filter(!isnan(dep_delay)), @group_by(origin),
                                   @summarize(peak = maximum(dep_delay)))
        @chain d begin
            @inner_join(peaks, origin)
            @filter(dep_delay == peak)
            @arrange(flight_row)
        end
    end"""
elseif engine == "TidyPolars" && workload == "airquality"
    """@dplyr d |>
        filter(Temp >= 80) |>
        filter(Ozone > 15) |>
        group_by(Month) |>
        summarise(rows = n(), average = mean(Ozone), peak = maximum(Ozone))"""
elseif engine == "TidyPolars" && workload == "mutate"
    """@dplyr d |>
        filter(dep_delay > 15) |>
        group_by(carrier, origin) |>
        mutate(anomaly = center(dep_delay), squared = square.(anomaly)) |>
        summarise(rows = n(), variance = mean(squared))"""
elseif engine == "TidyPolars"
    """@dplyr d |>
        filter(dep_delay > 15) |>
        group_by(carrier, origin) |>
        summarise(rows = n(), average = mean(dep_delay), total = sum(dep_delay))"""
elseif workload == "airquality"
    """sort!(@chain(d, @filter(Temp >= 80 && Ozone > 15), @group_by(Month),
                    @summarize(rows = n(), average = mean(Ozone), peak = maximum(Ozone))), :Month)"""
elseif workload == "mutate"
    """sort!(@chain(d, @filter(dep_delay > 15), @group_by(carrier, origin),
                    @mutate(anomaly = ~center(dep_delay)), @mutate(squared = square(anomaly)),
                    @summarize(rows = n(), variance = mean(squared)),
                    @ungroup()), [:carrier, :origin])"""
else
    """sort!(@chain(d, @filter(dep_delay > 15), @group_by(carrier, origin),
                    @summarize(rows = n(), average = mean(dep_delay), total = sum(dep_delay)),
                    @ungroup()), [:carrier, :origin])"""
end

code = query_source(code)
t = time_ns()
out = Core.eval(Main, Meta.parse(code))
first = (time_ns() - t) / 1e9
if mode == "verify"
    @assert !(out isa GroupedDataFrame)
    println(join(names(out), '\t'))
    for row in eachrow(out)
        println(join(row, '\t'))
    end
elseif mode == "cold"
    println(first)
else
    @eval query(d) = $(Meta.parse(code))
    function warm(f, d, reps)
        f(d)
        for _ in 1:reps
            println(@elapsed f(d))
        end
    end
    warm(query, d, parse(Int, reps))
end
