using DataFrames: AsTable, colmetadatakeys, columnindex, metadatakeys, ncol

# A concrete callable keeps DataFrames from compiling its transform for each new UDF.
struct Mutation <: Function
    name::Symbol
    inputs::Vector{Symbol}
    f::Any
    rowwise::Bool
end

# A preceding mutation may rebind a captured local operator. Resolve it when the
# operation runs; only a noncapturing reference to a constant can be cached now.
function row_mutation(name, cols, @nospecialize(getop), scope, op)
    if fieldcount(typeof(getop)) == 0 && isdefined(scope, op) && isconst(scope, op)
        return Mutation(name, cols, getop(), true)
    end
    Mutation(name, cols, (xs...) -> broadcast(getop(), xs...), false)
end

(m::Mutation)(xs...) = m.rowwise ? broadcast(m.f, xs...) : m.f(xs...)
struct ContextColumn{F} <: Function
    f::F
end

(c::ContextColumn)(cols) = c.f(isempty(cols) ? Base.OneTo(0) : first(cols))

# expression_mutation keeps the synthetic row context only when no real column is read.
uses_row_context(m) = length(m.inputs) == 1 && only(m.inputs) === row_context

function mutation_source(table, m, f)
    uses_row_context(m) || return m.inputs => f => m.name
    # Any one column carries the row count; AsTable(:) would compile for every schema.
    df = table isa GroupedDataFrame ? parent(table) : table
    ncol(df) > 0 && isempty(colmetadatakeys(df)) && return 1 => f => m.name
    AsTable(:) => ContextColumn(f) => m.name
end

# Intermediate steps only need their own header. On the last step, copy all
# columns except the one the broadcast is about to replace.
function mutation_frame(table, safe, target)
    # For short columns the checks cost more than the copy.
    safe && table isa DataFrame && nrow(table) >= 4096 || return DataFrame(plain_table(table))
    isnothing(target) && return copy(table; copycols=!borrowable_columns(table))
    # Skipping one column rarely pays on wide frames. Keep DataFrames' parallel copy, too.
    ncol(table) > 16 && return copy(table)
    Threads.nthreads() > 1 && nrow(table) >= 100_000 && return copy(table)
    dest = columnindex(table, target)
    dest > 0 && borrowable_columns(table) || return copy(table)
    out = copy(table; copycols=false)
    for j in 1:ncol(table)
        j == dest || (out[!, j] = copy(table[!, j]))
    end
    out
end

mutation_columns(df, inputs) = AbstractVector[df[!, name] for name in inputs]

function transform_column!(table, m)
    m.f isa ColumnProgram && transform_program!(table, m) && return table
    # A rowwise broadcast already returns one value per row; no split/combine is needed.
    if table isa DataFrame && m.rowwise && allunique(m.inputs) &&
       isempty(metadatakeys(table)) && isempty(colmetadatakeys(table))
        cols = mutation_columns(table, m.inputs)
        if all(c -> c isa Vector, cols)
            table[!, m.name] = broadcast(m.f, cols...)
            return table
        end
    end
    transform!(table, mutation_source(table, m, m); threads=false)
end

function mutate_columns!(out, keys, operations, outputs=nothing; temporary=false)
    source, by = temporary ? comparison_keys(out, keys) : (out, keys)
    groups = isempty(by) ? out : groupby(source, by; sort=false)
    excluded = keys
    id = nothing
    if by !== keys || !isempty(keys) && any(op -> op isa Mutation && op.name in keys, operations)
        # Replacing a key must not change group membership midway through mutate.
        id = gensym(:group)
        out[!, id] = groupindices(groups)
        groups = groupby(out, id; sort=false)
        excluded = [keys; id]  # Hide the temporary key from across selections.
    end
    for op in operations
        if op isa Mutation
            transform_column!(groups, op)
            isnothing(outputs) || op.name in outputs || push!(outputs, op.name)
        else
            mutations = transform_across!(out, groups, excluded, op)
            isnothing(outputs) || union!(outputs, (m.name for m in mutations))
        end
    end
    if !isnothing(outputs)
        # Only untouched grouping keys precede the explicit transmute columns.
        isempty(keys) || prepend!(outputs, setdiff(keys, outputs))
        isempty(outputs) && nrow(out) > 0 && throw(ArgumentError("DataFrames cannot retain rows without columns"))
        return select!(out, outputs)
    end
    isnothing(id) ? out : select!(out, Not(id))
end

preserves_keys(m, keys) = !(m.name in keys) && !uses_row_context(m) && isdisjoint(m.inputs, keys)

function _mutate!(out, keys, mutations, summary)
    if !isnothing(summary) && !isnothing(summary.compact) &&
       all(m -> preserves_keys(m, keys), mutations) && all(k -> plain_string(out[!, k]), keys)
        return grouped_summary!(out, keys, mutations, summary.compact)
    end
    mutate_columns!(out, keys, mutations)
    isnothing(summary) ? out : run_plan(out, summary.full...)
end

function _before_mutate(df, op, col, value)
    x = df[!, col]
    Base.nonmissingtype(eltype(x)) <: Real || throw(ArgumentError("expected numeric filter column: $col"))
    # Ordered comparisons and equality already reject NaN. Keep exact mixed-type comparisons.
    if x isa Vector{Float64} && op !== (!=) && Float64(value) == value
        return view(df, findall(Base.Fix2(op, Float64(value)), x), :)
    end
    keep = map(v -> !ismissing(v) && !isnan(v) && op(v, value), x)
    view(df, keep, :)
end
