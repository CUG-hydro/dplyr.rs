# Even the longest Julia vector of Int64 fits in an Int128 accumulator.
function integer_total(x, na_rm)
    total = Int128(0)
    count = length(x)
    for v in x
        if ismissing(v)
            na_rm || return nothing
            count -= 1
        else
            total += v
        end
    end
    total, count
end

function integer_sum(x, na_rm)
    result = integer_total(x, na_rm)
    isnothing(result) ? missing : checked_sum(first(result))
end

integer_mean(total::Int128, count::Integer) = Float64(total) / count

function integer_mean(x::AbstractVector, na_rm::Bool)
    result = integer_total(x, na_rm)
    isnothing(result) ? missing : integer_mean(result...)
end

function checked_sum(total::Int128)
    typemin(Int64) <= total <= typemax(Int64) || throw(OverflowError("Int64 sum overflow"))
    Int64(total)
end

function integer_reduction(x::StridedVector{Int64}, op::UInt32, bound::Int64)
    op == 16 && return isempty(x) ? Inf : Float64(minimum(x))
    op == 17 && return isempty(x) ? -Inf : Float64(maximum(x))
    # Only the mean must also be exact after promotion to Float64.
    op == 15 && (bound = typemax(Int64) ÷ max(1, length(x)))
    # Bitwise OR bounds every magnitude, including abs(typemin(Int64)) as unsigned.
    bits = UInt64(0)
    acc = Int64(0)
    @inbounds @simd for i in eachindex(x)
        v = x[i]
        bits |= unsigned(abs(v))
        acc += v
    end
    if bits > bound
        # The bound can be loose. Check before using the possibly wrapped sum.
        lo, hi = extrema(x)
        if lo < -bound || hi > bound
            return op == 15 ? integer_sum(x, false) : nothing
        end
    end
    op == 15 ? acc : Float64(acc) / length(x)
end

function dense_summary(df, inputs, steps, outputs)
    # Keep the native accumulation order for floats and the existing NA handling.
    for name in inputs
        df[!, name] isa StridedVector{Int64} || return nothing
    end
    rows = nrow(df)
    rows <= typemax(UInt32) || return nothing
    bound = (Int64(1) << 53) ÷ max(1, rows)
    columns = Vector{AbstractVector}(undef, length(outputs))
    for (i, s) in enumerate(steps)
        columns[i] = if s.op == 13
            UInt32[rows]
        else
            x = df[!, inputs[s.column + 1]]::StridedVector{Int64}
            value = integer_reduction(x, s.op, bound)
            isnothing(value) && return nothing
            [value]
        end
    end
    DataFrame(columns, outputs; copycols=false)
end

# Validate column storage and comparison promotion without reading any row or
# invoking user code. Other tables (including views) keep their original path.
const RankedKey = Union{String,Date,DateTime,Bool}

function post_supported(df::DataFrame, p, ranked)
    first_output = findfirst(s -> s.op >= 12, p.steps)
    for (idx, s) in enumerate(p.steps)
        if s.op <= 17
            s.op == 13 && continue
            name = p.inputs[s.column+1]
            hasproperty(df, name) || return false
            col = df[!, name]
            col isa Union{Vector,BitVector,GroupKey} || return false
            T = Base.nonmissingtype(eltype(col))
            if T !== Int64 && T !== Float64
                s.op == 12 && T <: RankedKey && isconcretetype(T) || return false
                # Pre-filter fusion may encode rows that Julia would never inspect.
                first_output > 1 && !all(i -> isassigned(col, i), eachindex(col)) && return false
            end
            s.op < 12 && !exact_filter(T, s.op < 6, s.integer) && return false
        else
            i = Int(s.column) + 1
            output = p.steps[first_output + i - 1]
            op = output.op
            if op == 12
                T = eltype(df[!, p.outputs[i]])
                # A rank for missing sorts last only in ascending order.
                if s.op >= 30 && !iszero(s.integer) && Missing <: T && Base.nonmissingtype(T) <: RankedKey
                    return false
                end
                T = Base.nonmissingtype(T)
            elseif op == 15
                T = Base.nonmissingtype(eltype(df[!, p.inputs[output.column+1]]))
            else
                T = op == 13 ? UInt32 : Float64
            end
            s.op >= 30 && continue
            value = isnothing(ranked) ? nothing : get(ranked, idx, nothing)
            if isnothing(value)
                exact_filter(T, s.op < 24, s.integer) || return false
            else
                T === typeof(value) || return false
            end
        end
    end
    true
end

@inline function exact_filter(T, integer, value)
    T === Float64 && return !integer || Float64(value) == value
    integer && (T === Int64 || T === UInt32)
end

# A threshold need not occur in the dictionary. For an empty insertion range,
# last(r) is the preceding rank; zero is never assigned to a group.
function rank_filter(s, levels, value)
    r = searchsorted(levels, value)
    rank = if s.op in (18, 21)  # >, <=
        last(r)
    elseif s.op in (19, 20)     # >=, <
        first(r)
    else                        # ==, !=
        isempty(r) ? 0 : first(r)
    end
    Step(s.op, s.column, rank, 0)
end

function bind_ranks(df, p, ranked)
    data = df[!, p.inputs]  # Share input columns; replace only filtered keys.
    for i in sort!(collect(keys(ranked)); rev=true)
        s = p.steps[i]
        name = p.outputs[s.column+1]
        col = data[!, name]
        if !(col isa GroupKey)
            col = GroupKey(string_ranks(col)...)
            data[!, name] = col
        end
        levels = col.levels
        p.steps[i] = rank_filter(s, levels, ranked[i])
        # Unlike a numeric null, a missing key has a rank. Exclude it even for !=.
        if !isempty(levels) && ismissing(last(levels))
            insert!(p.steps, i, Step(20, s.column, length(levels), 0))
        end
    end
    data
end

# Never mutate the macro's shared template or evaluate user expressions here.
function bind_post(p, bounds)
    steps = isempty(bounds) ? p.steps : copy(p.steps)
    ranked = nothing
    for (i, value) in bounds
        s = steps[i]
        if value isa Union{RankedKey,SubString{String}}
            isnothing(ranked) && (ranked = Dict{Int,Any}())
            ranked[i] = value isa SubString ? String(value) : value
        elseif value isa Base.BitInteger && typemin(Int64) <= value <= typemax(Int64)
            steps[i] = post_filter(s.op, s.column, Int64(value))
        elseif value isa Base.IEEEFloat
            steps[i] = post_filter(s.op, s.column, Float64(value))
        else
            return nothing
        end
    end
    (; p.inputs, steps, p.outputs), ranked
end

is_integer_sum(df, inputs, s) = s.op == 15 &&
    Base.nonmissingtype(eltype(df[!, inputs[s.column + 1]])) === Int64

needs_julia_sum(df, inputs, steps) = !native_integer_sum[] &&
    any(s -> is_integer_sum(df, inputs, s), steps)

function julia_summary(df, inputs, steps, outputs)
    keys = Symbol[]
    mutations = Mutation[]
    for (i, s) in enumerate(steps)
        if s.op == 12
            push!(keys, outputs[i])
        elseif s.op == 13
            push!(mutations, Mutation(outputs[i], Symbol[], nothing, false))
        else
            f = AcrossReduction(reductions[s.op - 13], !iszero(s.integer))
            push!(mutations, Mutation(outputs[i], [inputs[s.column + 1]], f, false))
        end
    end
    summarise_mutations(df, keys, mutations, false, false)
end

# Old artifacts round Int64 sums to Float64. Keep their other reductions intact.
function legacy_summary(df, inputs, steps, outputs)
    first_output = findfirst(s -> s.op >= 12, steps)
    if first_output > 1
        keep = trues(nrow(df))
        for s in @view steps[1:first_output-1]
            step_filter!(keep, df[!, inputs[s.column + 1]], s)
        end
        df = view(df, keep, :)
    end
    summary = @view steps[first_output:end]
    sums = [is_integer_sum(df, inputs, s) for s in summary]
    any(i -> summary[i].op > 13 && !sums[i], eachindex(sums)) ||
        return julia_summary(df, inputs, summary, outputs)

    # Keep output positions with counts in the sum slots. Do not send unused inputs.
    columns = unique(s.column for (i, s) in enumerate(summary) if !sums[i] && s.op != 13)
    native = [sums[i] || s.op == 13 ? Step(13, 0, 0, 0) :
              Step(s.op, findfirst(==(s.column), columns) - 1, s.integer, s.real)
              for (i, s) in enumerate(summary)]
    out = run_native(df, inputs[columns .+ 1], native, outputs)
    keys = outputs[1:count(s -> s.op == 12, summary)]
    checked = copy(sums)
    checked[1:length(keys)] .= true
    exact = julia_summary(df, inputs, summary[checked], outputs[checked])
    rows = if isempty(keys)
        Colon()
    else
        key(row) = map(x -> distinct_negative_zero(x) ? zero(x) : x, Tuple(row))
        index = Dict(key(row) => i for (i, row) in enumerate(eachrow(exact[!, keys])))
        [index[key(row)] for row in eachrow(out[!, keys])]
    end
    for name in outputs[sums]
        out[!, name] = exact[rows, name]
    end
    out
end

function run_bound_post(df, p, bounds...)
    df isa DataFrame || return nothing
    needs_julia_sum(df, p.inputs, p.steps) && return nothing
    bound = bind_post(p, bounds)
    isnothing(bound) && return nothing
    plan, ranked = bound
    post_supported(df, plan, ranked) || return nothing
    data = isnothing(ranked) ? df : bind_ranks(df, plan, ranked)
    run_native(data, p.inputs, plan.steps, p.outputs, postptr[])
end

function _run(df::AbstractDataFrame, inputs, steps, outputs)
    if all(s -> 13 <= s.op <= 17, steps)
        out = dense_summary(df, inputs, steps, outputs)
        isnothing(out) || return out
    end
    run_native(df, inputs, steps, outputs)
end
