using DataFrames: combine

struct AcrossColumns{S}
    selector::S
    f::Any
    template::Union{Nothing,String}
    fname::String
end

function across_numeric(x)
    T = Base.nonmissingtype(eltype(x))
    T <: Real && T !== Union{} && T !== Bool
end

function across_mutations(df, keys, a::AcrossColumns)
    selector = a.selector
    selection = selection_sources(df, selector)
    if selector isa Union{Symbol,Tuple{Vararg{Symbol}}}
        isdisjoint(keys, selection) || throw(ArgumentError("across cannot select a grouping column"))
    else
        filter!(!in(keys), selection)
    end
    outputs = if isnothing(a.template)
        selection
    else
        [Symbol(replace(a.template, "{col}" => String(c), "{.col}" => String(c),
                        "{fn}" => a.fname, "{.fn}" => a.fname)) for c in selection]
    end
    allunique(outputs) || throw(ArgumentError("duplicate across output names"))
    isdisjoint(keys, outputs) || throw(ArgumentError("across output conflicts with a grouping column"))
    [Mutation(out, [col], a.f, false) for (col, out) in zip(selection, outputs)]
end

function transform_across!(out, groups, keys, op::AcrossColumns)
    mutations = across_mutations(out, keys, op)
    # One transform reads the pre-across table even when outputs shadow inputs.
    isempty(mutations) || transform!(groups, [m.inputs => m => m.name for m in mutations]; threads=false)
    mutations
end

struct AcrossReduction <: Function
    op::Symbol
    na_rm::Bool
end

function (r::AcrossReduction)(x)
    T = Base.nonmissingtype(eltype(x))
    T <: Real || throw(ArgumentError("expected a numeric column for $(r.op)"))
    op = r.op
    if T === Int64
        op === :sum && return integer_sum(x, r.na_rm)
        op === :mean && return integer_mean(x, r.na_rm)
    end
    value = op === :minimum ? Inf : op === :maximum ? -Inf : 0.0
    count = 0
    for v in x
        if ismissing(v) || isnan(v)
            r.na_rm && continue
            # Sum returns the first NA/NaN; the other reductions give missing precedence.
            ismissing(v) && return missing
            op === :sum && return NaN
        end
        y = Float64(v)
        value = op === :minimum ? min(value, y) : op === :maximum ? max(value, y) : value + y
        count += 1
    end
    op === :mean ? value / count : value
end

# A summary produces one cell per group. Ref opts in to storing a collection in that cell.
struct AcrossScalar <: Function
    mutation::Mutation
end

function (s::AcrossScalar)(xs...)
    value = s.mutation(xs...)
    value isa Union{AbstractArray,AbstractDataFrame} &&
        throw(ArgumentError("summary $(s.mutation.name) must return one value per group; use Ref to store a collection"))
    value isa Ref ? value : Ref(value)
end

function grouped_reductions(df, keys, mutations, outputs, native)
    isempty(keys) && return nothing
    type_of(col) = Base.nonmissingtype(eltype(df[!, col]))
    all(k -> type_of(k) in (String, Int64), keys) || return nothing
    inputs = copy(keys)
    steps = [Step(12, i - 1) for i in eachindex(keys)]
    for m in mutations
        if isnothing(m.f)
            push!(steps, Step(13))
        elseif m.f isa AcrossReduction && type_of(only(m.inputs)) in (Int64, Float64)
            col = only(m.inputs)
            idx = findfirst(==(col), inputs)
            if isnothing(idx)
                push!(inputs, col)
                idx = length(inputs)
            end
            op = findfirst(==(m.f.op), reductions)
            push!(steps, Step(13 + op, idx - 1, m.f.na_rm))
        else
            return nothing
        end
    end
    names = vcat(keys, outputs)
    # Dense packed keys need neither a temporary table nor a second grouping pass.
    partition = dense_partition(packed_codes(df, keys))
    isnothing(partition) || return grouped_summary(df, inputs, steps, names, keys, partition)
    # Package precompilation exercises the planner without opening the library.
    native && runptr[] == C_NULL && return nothing
    run_plan(df, inputs, steps, names; native)
end

function across_summarise(df, keys, operations; temporary=false, native=true)
    mutations = Mutation[]
    for op in operations
        op isa Mutation ? push!(mutations, op) : append!(mutations, across_mutations(df, keys, op))
    end
    summarise_mutations(df, keys, mutations, temporary, native)
end

# DataFrames expands the two named fields into the requested output columns.
struct PairedReduction <: Function
    first::Symbol
end

function (r::PairedReduction)(x)
    if r.first in (:minimum, :maximum)
        lo, hi = extrema(x)
        a, b = Float64(lo), Float64(hi)
    else
        a = AcrossReduction(:sum, false)(x)
        b = Float64(a) / length(x)
    end
    r.first in (:minimum, :sum) ? (a=a, b=b) : (a=b, b=a)
end

function paired_reduction(df, a, b)
    a.f isa AcrossReduction && b.f isa AcrossReduction || return nothing
    a.inputs == b.inputs && !a.f.na_rm && !b.f.na_rm || return nothing
    ops = (a.f.op, b.f.op)
    ops in ((:minimum, :maximum), (:maximum, :minimum), (:sum, :mean), (:mean, :sum)) || return nothing
    df[!, only(a.inputs)] isa Union{Vector{Int64},Vector{Float64}} || return nothing
    a.inputs => PairedReduction(a.f.op) => [a.name, b.name]
end

function summary_specs(df, mutations, grouped)
    # Single-output transforms can carry column metadata through a same-name result.
    can_pair = grouped && isempty(colmetadatakeys(df))
    specs = Pair[]
    i = 1
    while i <= length(mutations)
        m = mutations[i]
        # A callback can replace a later input column, invalidating its storage type.
        can_pair &= isnothing(m.f) || m.f isa AcrossReduction
        pair = can_pair && i < length(mutations) ? paired_reduction(df, m, mutations[i+1]) : nothing
        if isnothing(pair)
            push!(specs, isnothing(m.f) ? nrow => m.name : mutation_source(df, m, AcrossScalar(m)))
            i += 1
        else
            push!(specs, pair)
            i += 2
        end
    end
    specs
end

function summarise_mutations(source, keys, mutations::Vector{Mutation}, temporary, native=true)
    df = source isa GroupedDataFrame ? parent(source) : source
    outputs = [m.name for m in mutations]
    allunique(outputs) || throw(ArgumentError("duplicate summary output names"))
    temporary || isdisjoint(keys, outputs) || throw(ArgumentError("summary output conflicts with a grouping column"))
    if isempty(mutations)
        isempty(keys) && return DataFrame()
        temporary && return distinct_table(df, keys)
        return sort!(unique(df[:, keys]), keys)
    end
    if !isempty(keys) && nrow(df) == 0
        # There are no groups: do not probe a caller's UDF on a synthetic row set.
        out = df[:, keys]
        for m in mutations
            T = isnothing(m.f) ? UInt32 : m.f isa AcrossReduction ? typeof(m(df[!, only(m.inputs)])) :
                m.f isa DistinctCount ? Int : Any
            out[!, m.name] = T[]
        end
        return out
    end
    # Rust emits sorted keys; per-operation grouping uses first appearance instead.
    if !temporary
        result = grouped_reductions(df, keys, mutations, outputs, native)
        isnothing(result) || return result
    end
    # Match Polars' numeric key equality, keeping the first original key as the label.
    table, by = comparison_keys(df, keys)
    groups = if source isa GroupedDataFrame && by === keys
        source
    else
        isempty(by) ? df : groupby(table, by; sort=!temporary)
    end
    specs = summary_specs(df, mutations, !isempty(keys))
    out = if by === keys && isdisjoint(keys, outputs)
        combine(groups, specs; threads=false)
    else
        # Take original key values from each group's first row, even for a view.
        rows = zeros(Int, length(groups))
        for (row, id) in enumerate(groupindices(groups))
            iszero(rows[id]) && (rows[id] = row)
        end
        result = df[rows, keys]
        values = combine(groups, specs; keepkeys=false, threads=false)
        for name in outputs
            result[!, name] = values[!, name]
        end
        result
    end
    for m in mutations
        isnothing(m.f) && (out[!, m.name] = UInt32.(out[!, m.name]))
    end
    out
end

function across_options(options)
    result = Dict{Symbol,Any}()
    for opt in options
        Meta.isexpr(opt, :kw, 2) || throw(ArgumentError("expected an across keyword: $opt"))
        key, value = opt.args
        valid = key === :names && value isa String || key === :na_rm && value isa Bool
        valid && key isa Symbol && !haskey(result, key) ||
            throw(ArgumentError("invalid or repeated across option: $opt"))
        result[key] = value
    end
    result
end

function across_function(f, options, verb)
    # A reduction can also be written as sum(na_rm=true), without a column argument.
    name = Meta.isexpr(f, :call) ? first(f.args) : f
    if name in reductions && (verb === :summarise || haskey(options, :na_rm) || name !== f)
        if name !== f
            nested = across_options(ordered_args(f))
            all(==(:na_rm), keys(nested)) && isdisjoint(keys(options), keys(nested)) ||
                throw(ArgumentError("expected one na_rm option for $name"))
            merge!(options, nested)
        end
        reduction = :(AcrossReduction($(QuoteNode(name)), $(get(options, :na_rm, false))))
        f = esc(name)
        fallback = haskey(options, :na_rm) ? :(x -> $f(x; na_rm=$(options[:na_rm]))) : f
        return :($(builtin_binding(name)) ? $reduction : $fallback)
    end
    haskey(options, :na_rm) && throw(ArgumentError("na_rm requires a built-in reduction"))
    verb === :summarise && (f === :n || is_call(f, :n) && length(f.args) == 1) ? nothing : esc(f)
end

function across_call(arg, verb)
    args = ordered_args(arg)
    pos = filter(a -> !Meta.isexpr(a, :kw), args)
    length(pos) == 2 || throw(ArgumentError("expected across(selector, function)"))
    selector, f = pos
    options = across_options(filter(a -> Meta.isexpr(a, :kw), args))
    callable = across_function(f, options, verb)
    name = Meta.isexpr(f, :call) ? first(f.args) : f
    :(AcrossColumns($(selector_expr(selector)), $callable,
                    $(get(options, :names, nothing)), $(name isa Symbol ? String(name) : "")))
end

function across_summary_assignment(arg)
    Meta.isexpr(arg, :kw, 2) && first(arg.args) isa Symbol || throw(ArgumentError("expected name = f(column, ...)"))
    name, rhs = arg.args
    if is_call(rhs, :n_distinct)
        return distinct_summary_assignment(arg)
    elseif is_call(rhs, :n) && length(rhs.args) == 1
        return :(Mutation($(QuoteNode(name)), Symbol[], nothing, false))
    elseif Meta.isexpr(rhs, :call) && first(rhs.args) in reductions
        op = first(rhs.args)
        args = ordered_args(rhs)
        cols = filter(x -> !Meta.isexpr(x, :kw), args)
        length(cols) == 1 && only(cols) isa Symbol || return mutation(arg)
        na_rm = nothing
        for opt in args
            Meta.isexpr(opt, :kw) || continue
            key, value = opt.args
            key === :names && throw(ArgumentError("names is only supported inside across"))
            key === :na_rm || return mutation(arg)
            isnothing(na_rm) && value isa Bool || throw(ArgumentError("invalid or repeated across option: $opt"))
            na_rm = value
        end
        builtin = :(Mutation($(QuoteNode(name)), $(QuoteNode(Symbol[only(cols)])),
                             AcrossReduction($(QuoteNode(op)), $(something(na_rm, false))), false))
        return :($(builtin_binding(op)) ? $builtin : $(mutation(arg)))
    end
    mutation(arg)
end

function across_expr(df_expr, keys_expr, verb::Symbol, args; temporary=false, native=true)
    ordinary = verb === :summarise ? across_summary_assignment : mutation
    operations = [is_call(arg, :across) ? across_call(arg, verb) : ordinary(arg) for arg in args]
    if verb === :summarise && !any(arg -> is_call(arg, :across), args)
        ops = Expr(:ref, :Mutation, operations...)
        return :(summarise_mutations($df_expr, $keys_expr, $ops, $temporary, $native))
    end
    ops = Expr(:tuple, operations...)
    if verb === :summarise
        return :(across_summarise($df_expr, $keys_expr, $ops; temporary=$temporary, native=$native))
    end
    outputs = verb === :transmute ? :(Symbol[]) : nothing
    :(mutate_columns!(DataFrame($df_expr), $keys_expr, $ops, $outputs; temporary=$temporary))
end
