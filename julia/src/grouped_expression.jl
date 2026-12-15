# Pointwise numeric operations do not depend on group boundaries. Only reductions
# need group views; expand each group's scalar back to its original row positions.
const PlainNumber = Union{Missing,Bool,Int8,Int16,Int32,Int64,UInt8,UInt16,UInt32,UInt64,Float16,Float32,Float64}

# Moving operations across groups is safe only for total kernels with fixed result
# types. In particular, keep domain errors and DataFrames' per-group widening in order.
const LiftNumber = Union{Int8,Int16,Int32,Int64,Float16,Float32,Float64}
lift_column(x) = x isa Vector{<:LiftNumber} && isconcretetype(eltype(x))
can_lift(::ColumnInput) = true
can_lift(x::ColumnLiteral) = x.value isa LiftNumber
function can_lift(x::ColumnCall)
    x.rowwise && return x.f in (+, -, *, /, abs, abs2) && all(can_lift, x.args)
    length(x.args) == 1 && only(x.args) isa ColumnInput &&
        x.f in (minimum, maximum, sum, prod, length, statistics_mean)
end

grouped_value(x::ColumnInput, cols, groups) = cols[x.index]
grouped_value(x::ColumnLiteral, cols, groups) = x.value
function grouped_value(x::ColumnCall, cols, groups)
    if x.rowwise
        args = Any[grouped_value(a, cols, groups) for a in x.args]
        return broadcast(x.f, args...)
    end
    group_scalars(x.f, cols[(only(x.args)::ColumnInput).index], groups)
end

function group_scalars(f::F, col, groups) where F
    values = [f(view(col, group_rows(g))) for g in groups]
    out = similar(values, length(col))
    for (i, g) in enumerate(groups)
        out[group_rows(g)] .= values[i]
    end
    out
end

function transform_program!(table, m)
    grouped = table isa GroupedDataFrame
    df = grouped ? parent(table) : table
    if df isa DataFrame && nrow(df) > 0 && !uses_row_context(m) && isempty(colmetadatakeys(df))
        cols = mutation_columns(df, m.inputs)
        if grouped
            can_lift(m.f.root) && all(lift_column, cols) || return false
            value = grouped_value(m.f.root, cols, table)
        else
            # General reductions can return iterators or custom objects; leave normalization to DataFrames.
            can_lift(m.f.root) && all(c -> c isa Vector{<:PlainNumber}, cols) || return false
            value = evaluate_column(m.f.root, cols)
        end
        df[!, m.name] = value isa AbstractVector ? value : fill(value, nrow(df))
        return true
    end
    false
end
