using DataAPI: levels
using DataFrames: allowmissing, combine

function count_zero(v)
    T = Base.nonmissingtype(eltype(v))
    isconcretetype(T) ? sum(T[]) : 0
end

count_weight(v, z) = sum(x -> ismissing(x) || isnan(x) ? z : x, v; init=z)
count_sort_key(x) = isnan(x) ? (false, zero(x)) : (true, x)

# The generic levels method only reports observed values, not a declared domain.
count_domain(col) = which(levels, (typeof(col),)) === which(levels, (Any,)) ? nothing : levels(col)

function expand_count_rows(observed, by, target, domains, z)
    cols = AbstractVector[observed[!, k] for k in by]
    labels = AbstractVector[col[Int[]] for col in cols]
    counts = observed[!, target]
    totals = similar(counts, 0)
    path = Vector{Any}(undef, length(by))
    empty_rows = Int[]

    function visit(depth, rows)
        if depth > length(by)
            for (i, value) in enumerate(path)
                if ismissing(value) && !(Missing <: eltype(labels[i]))
                    labels[i] = allowmissing(labels[i])
                end
                push!(labels[i], value)
            end
            push!(totals, isempty(rows) ? z : counts[only(rows)])
            return
        end

        col, domain = cols[depth], domains[depth]
        buckets = Dict{eltype(col),Vector{Int}}()
        for row in rows
            push!(get!(Vector{Int}, buckets, col[row]), row)
        end
        values = if isnothing(domain)
            # Within an empty parent, a non-factor key is missing, not globally crossed.
            isempty(rows) ? (missing,) : sort!(collect(keys(buckets)))
        elseif haskey(buckets, missing)
            Iterators.flatten((domain, (missing,)))
        else
            domain
        end
        for value in values
            path[depth] = value
            visit(depth + 1, get(buckets, value, empty_rows))
        end
    end

    visit(1, eachindex(counts))
    out = DataFrame(labels, by; copycols=false)
    out[!, target] = totals
    out
end

count_key(x::Int64, ::Val{0}) = x

function count_key(x::String, ::Val{W}) where W
    code = Int64(0)
    @inbounds for i in 1:W
        code = (code << 8) | codeunit(x, i)
    end
    code
end

count_key_width(col::Vector{Int64}) = Val(0)
count_key_width(col::Vector{String}) = Val(ncodeunits(first(col)))

count_bounds(col::Vector{Int64}, capacity) = dense_bounds(col, capacity)
count_bounds(col, capacity) = nothing

function count_bounds(col::Vector{String}, capacity)
    width = ncodeunits(first(col))
    width <= 7 ? count_bounds(col, capacity, Val(width)) : nothing
end

function count_bounds(col::Vector{String}, capacity, width::Val{W}) where W
    lo = hi = count_key(first(col), width)
    # Reject sparse or variable-width keys before allocating row codes.
    for s in col
        ncodeunits(s) == W || return nothing
        code = count_key(s, width)
        lo, hi = min(lo, code), max(hi, code)
        hi - lo < capacity || return nothing
    end
    lo, Int(hi - lo + 1)
end

# Encode compact keys as mixed-radix indices in lexicographic order.
function count_codes(df, by)
    n = nrow(df)
    n > 0 || return nothing
    parts = Tuple{Union{Vector{Int64},Vector{String}},Int64,Int}[]
    span = 1
    for k in by
        col = df[!, k]
        bounds = count_bounds(col, n ÷ span)
        isnothing(bounds) && return nothing
        lo, width = bounds
        push!(parts, (col, lo, width))
        span *= width
    end
    codes = zeros(Int64, n)
    for (col, lo, width) in parts
        append_count_codes!(codes, col, lo, width, count_key_width(col))
    end
    codes, span
end

function append_count_codes!(codes, col, lo, width, bytes)
    @inbounds for i in eachindex(codes, col)
        codes[i] = codes[i] * width + (count_key(col[i], bytes) - lo)
    end
end

# Integer sums are order-independent. Accumulate without building group views.
function count_by_id(ids, lo, span, weight)
    rows = zeros(Int, span)
    totals = zeros(Int, span)
    @inbounds for row in eachindex(ids, weight)
        id = ids[row] - lo + 1
        iszero(rows[id]) && (rows[id] = row)
        totals[id] += weight[row]
    end
    rows, totals
end

function integer_counts(df, by, target, weight::Vector{Int}, expand)
    dense = !expand && df isa DataFrame ? count_codes(df, by) : nothing
    rows, totals = if isnothing(dense)
        groups = groupby(df, by; sort=!expand)
        count_by_id(groupindices(groups), 1, length(groups), weight)
    else
        ids, span = dense
        rows, totals = count_by_id(ids, 0, span, weight)
        used = findall(!iszero, rows)
        rows[used], totals[used]
    end
    out = gather_rows(df, rows, by)
    out[!, target] = totals
    out
end

function count_rows(df::AbstractDataFrame, keys::Vector{Symbol}, added::Vector{Symbol};
                    wt::Union{Nothing,Symbol}=nothing, sort::Bool=false,
                    name::Union{Nothing,Symbol,AbstractString}=nothing, drop::Bool=true)
    by = union(keys, added)
    if isnothing(name)
        name = :n
        while name in by
            name = Symbol(name, :n)
        end
    else
        name = Symbol(name)
    end
    weight = isnothing(wt) ? nothing : df[!, wt]
    z = isnothing(weight) ? 0 : count_zero(weight)
    isempty(by) && return DataFrame(name => [isnothing(weight) ? nrow(df) : count_weight(weight, z)])

    domains = drop ? nothing : [count_domain(df[!, k]) for k in by]
    expand = !isnothing(domains) && any(!isnothing, domains)
    target = name in by ? gensym(name) : name
    out = if weight isa Vector{Int}
        integer_counts(df, by, target, weight, expand)
    else
        groups = groupby(df, by; sort=!expand)
        tally = isnothing(wt) ? nrow => target : wt => (v -> count_weight(v, z)) => target
        combine(groups, tally)
    end
    expand && (out = expand_count_rows(out, by, target, domains, z))
    if target !== name
        # An explicit output name may replace a grouping column, as in summarise.
        out[!, name] = out[!, target]
        select!(out, Not(target))
    end
    sort ? out[sortperm(out[!, name]; by=count_sort_key, rev=true), :] : out
end
