# Fixed-width UTF-8 fields totaling at most seven bytes fit losslessly in a nonnegative Int64.
function append_bytes!(codes, col, ::Val{W}) where W
    @inbounds for i in eachindex(codes, col)
        s = col[i]
        ncodeunits(s) == W || return false
        h = codes[i]
        for j in 1:W
            h = (h << 8) | Int64(codeunit(s, j))
        end
        codes[i] = h
    end
    true
end

function packed_codes(out, keys)
    (isempty(keys) || nrow(out) == 0) && return nothing
    width = 0
    for key in keys
        col = out[!, key]
        col isa Vector{String} || return nothing
        width += ncodeunits(first(col))
        width <= 7 || return nothing
    end
    codes = zeros(Int64, nrow(out))
    for key in keys
        col = out[!, key]::Vector{String}
        append_bytes!(codes, col, Val(ncodeunits(first(col)))) || return nothing
    end
    codes
end

function partition_keys(out, keys, id)
    codes = packed_codes(out, keys)
    isnothing(codes) && return keys
    out[!, id] = codes
    [id]
end

group_rows(group) = parentindices(group)[1]

# Specialize this small inference query, not the grouped transform, on the caller's function.
inferred_result(f::F, ::Type{T}) where {F,T} = Base.promote_op(f, T)

function result_element(m, x, groups)
    m.rowwise && return inferred_result(m.f, eltype(x))
    V = inferred_result(m.f, typeof(view(x, group_rows(first(groups)))))
    isconcretetype(V) && V <: Vector ? eltype(V) : Any
end

# Only this scalar loop specializes on the caller's function, not a broadcast over two views.
function map_rows!(dest, f::F, x, rows) where F
    for i in rows
        dest[i] = f(x[i])
    end
end

# Never probe a UDF by running it; stateful calls retain their normal group and row order.
function write_column!(out, groups, m, x::Vector{T}) where T<:Union{Int64,Float64}
    isempty(x) && return transform_column!(groups, m)
    R = result_element(m, x, groups)
    isconcretetype(R) && isbitstype(R) && R <: Real || return transform_column!(groups, m)
    dest = Vector{R}(undef, length(x))
    for group in groups
        rows = group_rows(group)
        if m.rowwise
            map_rows!(dest, m.f, x, rows)
        else
            values = m.f(view(x, rows))
            length(values) == length(rows) || throw(ArgumentError("$(m.name) must return one value per row"))
            copyto!(view(dest, rows), values)
        end
    end
    out[!, m.name] = dest
end
write_column!(out, groups, m, x) = transform_column!(groups, m)

function grouped_summary!(out, keys, mutations, plan)
    id = first(plan.outputs)
    groups = groupby(out, partition_keys(out, keys, id); sort=false)
    for m in mutations
        if length(m.inputs) == 1
            write_column!(out, groups, m, out[!, only(m.inputs)])
        else
            transform_column!(groups, m)
        end
    end
    # Hand Rust one representative row per group, then recover keys on the small result table.
    ids = Vector{Int}(undef, nrow(out))
    for group in groups
        rows = group_rows(group)
        ids[rows] .= first(rows)
    end
    out[!, id] = ids
    restore_group_keys(out, keys, run_plan(out, plan...), id)
end

function restore_group_keys(out, keys, result, id)
    rows = result[!, id]
    labels = DataFrame(AbstractVector[out[!, k][rows] for k in keys], keys; copycols=false)
    sort!(hcat(labels, result[!, Not(id)]; copycols=false), keys)
end
