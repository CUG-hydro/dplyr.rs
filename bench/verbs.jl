using DataFrames

include("engine.jl")

# The synthetic fixture contains only unquoted site codes and integers.
function read_fixture(path)
    site = String[]
    batch, x, y, w = Int[], Int[], Int[], Int[]
    open(path) do io
        readline(io)
        for line in eachline(io)
            a, b, c, d, e = split(line, ',')
            push!(site, String(a))
            push!(batch, parse(Int, b))
            push!(x, parse(Int, c))
            push!(y, parse(Int, d))
            push!(w, parse(Int, e))
        end
    end
    DataFrame(; site, batch, x, y, w, copycols=false)
end

function verify(out)
    grouped = out isa GroupedDataFrame
    table = grouped ? parent(out) : out
    println(join(names(table), '\t'))
    for row in eachrow(table)
        println(join(row, '\t'))
    end
    if grouped
        println()
        println(join([string.(groupcols(out)); ".rows"], '\t'))
        for (key, group) in pairs(out)
            println(join(values(key), '\t'), '\t', join(parentindices(group)[1], ','))
        end
    end
end

queries = if engine == "TidyPolars"
    (
        across = """@dplyr d |>
            group_by(site) |>
            summarise(across(c(x, y), sum, names="{.col}_sum"))""",
        mutate = "@dplyr mutate(d, total=x + y)",
        mutate_nested = "@dplyr d |> mutate(score=(x - y) * (w + 1)) |> mutate(adjusted=abs(score) + x * x)",
        mutate_grouped = "@dplyr d |> group_by(site) |> mutate(centered=x - minimum(x)) |> mutate(score=centered * (w + 1)) |> ungroup()",
        mutate_mixed = """@dplyr d |> group_by(batch) |>
            mutate(span=(maximum(y) - minimum(x)) / 2) |> mutate(v=(span - w) * (x + y)) |> ungroup()""",
        count = "@dplyr d count(site, batch; wt=w)",
        select = "@dplyr d select(y, site, x)",
        summarize = "@dplyr summarize(d, total=sum(x))",
        rename = "@dplyr d rename(station=site, score=y)",
        arrange = "@dplyr arrange(d, x, y)",
        relocate = "@dplyr relocate(d, w)",
        summarize_multi = "@dplyr d summarise(low=minimum(y), total=sum(w), high=maximum(x))",
        arrange_mixed = "@dplyr d arrange(batch, desc(w), site)",
        relocate_after = "@dplyr d relocate(w, batch; after=y)",
        group_by = "@dplyr d group_by(site, batch)",
        left_join = "@dplyr d left_join(sites, by=site)",
        bind_rows = "@dplyr d bind_rows(extra)",
        bind_union = "@dplyr d bind_rows(extra)",
    )
elseif engine == "DataFramesMeta.jl"
    (
        mutate = "@transform(d, :total = :x + :y)",
        across = "@combine(groupby(d, :site; sort=true), :x_sum = sum(:x), :y_sum = sum(:y))",
        select = "@select(d, :y, :site, :x)",
        summarize = "@combine(d, :total = sum(:x))",
        rename = "@rename(d, :station = :site, :score = :y)",
        arrange = "@orderby(d, :x, :y)",
        relocate = "@select(d, :w, Not(:w))",
        count = "@combine(groupby(d, [:site, :batch]; sort=true), :n = sum(:w))",
        group_by = "groupby(d, [:site, :batch]; sort=true)",
        left_join = "leftjoin(d, sites; on=:site, order=:left)",
        bind_rows = "vcat(d, extra; cols=:union)",
    )
else
    # TidierData groups in encounter order. Match R's key order in the timed queries.
    (
        across = "sort!(@chain(d, @group_by(site), @summarize(across((x, y), sum))), :site)",
        mutate = "@mutate(d, total=x + y)",
        mutate_nested = "@chain(d, @mutate(score=(x - y) * (w + 1)), @mutate(adjusted=abs(score) + x * x))",
        mutate_grouped = "@chain(d, @group_by(site), @mutate(centered=x - minimum(x)), @mutate(score=centered * (w + 1)), @ungroup())",
        mutate_mixed = """@chain(d, @group_by(batch), @mutate(span=(maximum(y) - minimum(x)) / 2),
            @mutate(v=(span - w) * (x + y)), @ungroup())""",
        count = "sort!(@count(d, site, batch, wt=w), [:site, :batch])",
        select = "@select(d, y, site, x)",
        summarize = "@summarize(d, total=sum(x))",
        rename = "@rename(d, station=site, score=y)",
        arrange = "@arrange(d, x, y)",
        relocate = "@relocate(d, w)",
        summarize_multi = "@summarize(d, low=minimum(y), total=sum(w), high=maximum(x))",
        arrange_mixed = "@arrange(d, batch, desc(w), site)",
        relocate_after = "@relocate(d, w, batch, after=y)",
        # Permute groups, not parent rows or rows within each group.
        group_by = """let g = @group_by(d, site, batch)
            g[sortperm(Tuple.(keys(g)))]
        end""",
        left_join = "sort!(@left_join(d, sites, site), :row_id)",
        bind_rows = "@bind_rows(d, extra)",
        bind_union = "@bind_rows(d, extra)",
    )
end

function warm(f, d, reps)
    f(d)
    for _ in 1:reps
        t = time_ns()
        out = f(d)
        elapsed = GC.@preserve out time_ns() - t
        println(elapsed / 1e9)
    end
end

d = read_fixture(path)
if workload == "left_join"
    d.row_id = 1:nrow(d)
    sites = DataFrame(site=["s" * lpad(i, 2, '0') for i in 0:36], region=mod.(0:36, 5))
elseif workload == "bind_union"
    extra = d[1:min(1000, nrow(d)), [:site, :x, :w]]
    extra.w = extra.w .+ 0.5
    extra.flag = ones(Int, nrow(extra))
elseif workload == "bind_rows"
    extra = d[1:min(1000, nrow(d)), :]
end
code = query_source(queries[Symbol(workload)])
if mode == "warm"
    @eval query(d) = $(Meta.parse(code))
    warm(query, d, parse(Int, reps))
elseif mode == "cold"
    t = time_ns()
    out = Core.eval(Main, Meta.parse(code))
    println((time_ns() - t) / 1e9)
else
    @assert mode == "verify"
    verify(Core.eval(Main, Meta.parse(code)))
end
