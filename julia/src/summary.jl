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

function run_ungrouped(df, inputs, steps, outputs)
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
            s.op < 12 && !exact_filter(T, s.op < 6, s) && return false
        else
            i = Int(s.column) + 1
            output = p.steps[first_output + i - 1]
            op = output.op
            if op == 12
                T = eltype(df[!, p.outputs[i]])
                # A rank for missing sorts last only in ascending order.
                if s.op >= 30 && !iszero(s.value) && Missing <: T && Base.nonmissingtype(T) <: RankedKey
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
                exact_filter(T, s.op < 24, s) || return false
            else
                T === typeof(value) || return false
            end
        end
    end
    true
end

@inline function exact_filter(T, integer, s)
    if T === Float64
        value = step_int(s)
        return !integer || Float64(value) == value
    end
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
    Step(s.op, s.column, rank)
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
            insert!(p.steps, i, Step(20, s.column, length(levels)))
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

function run_bound_post(df, p, native, bounds...)
    df isa DataFrame || return nothing
    bound = bind_post(p, bounds)
    isnothing(bound) && return nothing
    plan, ranked = bound
    if native
        post_supported(df, plan, ranked) || return nothing
        isnothing(ranked) || (df = bind_ranks(df, plan, ranked))
    elseif !isnothing(ranked)
        return nothing
    end
    run_plan(df, plan, native)
end

# Keep the plan intact in the macro; grouped inputs need the verb fallback.
function run_plan(df, plan, native::Bool)
    df isa AbstractDataFrame || return nothing
    run_plan(df, plan...; native)
end

# A Julia-only miss returns to the verb fallback, never to Rust.
function run_plan(df::AbstractDataFrame, inputs, steps, outputs; native=true)
    native = native && native_ready()
    if !native || all(s -> 13 <= s.op <= 17, steps)
        out = run_julia(df, inputs, steps, outputs)
        (!native || !isnothing(out)) && return out
    end
    backend = BACKEND[]
    backend === nothing && error("native execution disabled; load TidyPolars or use @dplyr julia_only=true")
    getfield(backend, :run)(df, inputs, steps, outputs)
end

function run_julia(df, inputs, steps, outputs)
    if first(steps).op >= 13
        last(steps).op <= 17 || return nothing
        return run_ungrouped(df, inputs, steps, outputs)
    end
    run_grouped(df, inputs, steps, outputs)
end
