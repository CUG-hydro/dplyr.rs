function dense_bounds(keys::Vector{Int64}, capacity=length(keys))
    isempty(keys) && return Int64(1), 0
    lo, hi = extrema(keys)
    span = Int128(hi) - lo + 1
    span <= capacity ? (lo, Int(span)) : nothing
end

# A dense integer key is its own group index. Occupied slots are already in key order.
function dense_groups(keys::Vector{Int64}, x::Vector{Int64}, keep, op::UInt32)
    bounds = dense_bounds(keys)
    isnothing(bounds) && return nothing
    lo, span = bounds
    counts = zeros(UInt32, span)
    values = op == 13 ? Int128[] : zeros(Int128, span)
    rows = isnothing(keep) ? eachindex(keys, x) : findall(keep)
    for i in rows
        g = Int(keys[i] - lo) + 1
        counts[g] += 1
        op == 13 && continue
        v = x[i]
        if counts[g] == 1
            values[g] = v
        elseif op == 16
            values[g] = min(values[g], v)
        elseif op == 17
            values[g] = max(values[g], v)
        else
            values[g] += v
        end
    end
    lo, counts, values
end

# Both filter ranges use the same six comparisons, first with integer then real bounds.
function step_filter!(keep, col, s)
    code = Int(s.op) % 18
    op = getfield(Base, comparisons[code % 6 + 1])
    value = code < 6 ? step_int(s) : step_float(s)
    f = LiteralFilter(op, value)
    if col isa PrimitiveFilterColumn
        apply_column_filter!(keep, f, col)
    else
        apply_filter_result!(keep, f(col))
    end
end

function filter_steps(df, names, steps)
    keep = trues(nrow(df))
    for s in steps
        col = df[!, names[s.column + 1]]
        col isa PrimitiveFilterColumn || return nothing
        step_filter!(keep, col, s)
    end
    keep
end

# Stable counting sort: one row buffer instead of a growing vector per group.
function group_partition(ids, lo, span)
    offsets = zeros(Int, span + 1)
    @inbounds for id in ids
        offsets[id - lo + 1] += 1
    end
    cumsum!(offsets, offsets)
    rows = Vector{Int}(undef, length(ids))
    @inbounds for i in reverse(eachindex(ids))
        slot = ids[i] - lo + 1
        rows[offsets[slot]] = i
        offsets[slot] -= 1
    end
    rows, [offsets[i]+1:offsets[i+1] for i in 1:span]
end

# Dense integer keys (including packed strings) already encode sorted group ids.
function dense_partition(ids)
    ids isa Vector{Int64} || return nothing
    bounds = dense_bounds(ids)
    isnothing(bounds) && return nothing
    rows, ranges = group_partition(ids, bounds...)
    rows, filter!(!isempty, ranges)
end

function summary_partition(df, keys, sort)
    if length(keys) == 1
        partition = dense_partition(df[!, only(keys)])
        isnothing(partition) || return partition
    end
    groups = groupby(df, keys; sort)
    group_partition(groupindices(groups), 1, length(groups))
end

function reduce_groups(col, rows, ranges, s)
    f = AcrossReduction(reductions[s.op - 13], !iszero(s.value))
    [f(view(col, view(rows, r))) for r in ranges]
end

function grouped_summary(df, inputs, steps, outputs, keys, partition)
    rows, ranges = partition
    out = gather_rows(df, [rows[first(r)] for r in ranges], keys)
    for i in length(keys)+1:length(outputs)
        s = steps[i]
        out[!, outputs[i]] = s.op == 13 ? UInt32.(length.(ranges)) :
            reduce_groups(df[!, inputs[s.column + 1]], rows, ranges, s)
    end
    out
end

function dense_reduction(df, inputs, steps, outputs, keep)
    key = df[!, outputs[1]]
    key isa Vector{Int64} || return nothing
    # Every group has a count. Mean and sum share one exact accumulator.
    agg = Step(13)
    for s in @view steps[2:end]
        s.op == 12 && return nothing
        s.op == 13 && continue
        required = Step(s.op == 14 ? 15 : s.op, s.column)
        agg.op == 13 || agg == required || return nothing
        agg = required
    end
    x = agg.op == 13 ? key : df[!, inputs[agg.column + 1]]
    x isa Vector{Int64} || return nothing
    groups = dense_groups(key, x, keep, agg.op)
    isnothing(groups) && return nothing
    lo, counts, values = groups
    ids = findall(!iszero, counts)
    out = DataFrame()
    out[!, outputs[1]] = (ids .- 1) .+ lo
    for i in 2:length(outputs)
        op = steps[i].op
        out[!, outputs[i]] = if op == 13
            counts[ids]
        elseif op == 14
            [integer_mean(values[g], counts[g]) for g in ids]
        elseif op == 15
            [checked_sum(values[g]) for g in ids]
        else
            [Float64(values[g]) for g in ids]
        end
    end
    out
end

# Try direct addressing with one shared accumulator. Otherwise use
# the same partition for any number of keys, summaries and literal filters.
function run_grouped(df, inputs, steps, outputs)
    df isa DataFrame && nrow(df) <= typemax(UInt32) || return nothing
    k = findfirst(s -> s.op >= 12, steps)
    steps[k].op == 12 || return nothing
    i = k + length(outputs)
    for s in @view steps[1:i-1]
        s.op == 13 && continue
        name = inputs[s.column + 1]
        hasproperty(df, name) || return nothing
        col = df[!, name]
        col isa Vector || return nothing
        T = Base.nonmissingtype(eltype(col))
        T in (s.op == 12 ? (Int64, String) : (Int64, Float64)) || return nothing
    end
    keep = k == 1 ? nothing : filter_steps(df, inputs, @view steps[1:k-1])
    summary = @view steps[k:i-1]
    out = dense_reduction(df, inputs, summary, outputs, keep)
    keys = Symbol[]
    if isnothing(out)
        keys = outputs[1:count(s -> s.op == 12, summary)]
        data = isnothing(keep) ? df : gather_rows(df, findall(keep), inputs)
        isempty(data) && return nothing
        # A later arrange frees DataFrames to choose its cheapest grouping order.
        partition = summary_partition(data, keys, i > length(steps) ? true : nothing)
        out = grouped_summary(data, inputs, summary, outputs, keys, partition)
    end
    i > length(steps) && return out
    if steps[i].op < 30
        start = i
        i = findnext(s -> s.op >= 30, steps, i)
        mask = filter_steps(out, outputs, @view steps[start:i-1])
        isnothing(mask) && return nothing
        out = gather_rows(out, findall(mask))
    end
    specs = [(outputs[s.column + 1], !iszero(s.value)) for s in @view steps[i:end]]
    # Sort only surviving groups. Their keys break ties as in a stable arrange.
    for key in keys
        push!(specs, (key, false))
    end
    arrange_table(out, Tuple(specs))
end
