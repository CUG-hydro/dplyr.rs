using Tables: allocatecolumn
using DataFrames: antijoin, innerjoin, leftjoin, outerjoin, rightjoin, semijoin, metadatakeys, colmetadatakeys, ncol

const table_joins = (
    inner_join=innerjoin, left_join=leftjoin, right_join=rightjoin,
    full_join=outerjoin, semi_join=semijoin, anti_join=antijoin,
)

function join_key(arg)
    if Meta.isexpr(arg, :(=), 2) || Meta.isexpr(arg, :kw, 2)
        x, y = arg.args
    elseif (is_call(arg, :(=>)) || is_call(arg, :(==))) && length(arg.args) == 3
        _, x, y = arg.args
    else
        return selection_name(arg)
    end
    selection_name(x) => selection_name(y)
end

function join_keys(arg)
    keys = if is_call(arg, :join_by)
        arg.args[2:end]
    elseif Meta.isexpr(arg, :tuple) || Meta.isexpr(arg, :vect)
        arg.args
    else
        (arg,)
    end
    isempty(keys) && throw(ArgumentError("supply at least one join key"))
    Union{Symbol,Pair{Symbol,Symbol}}[join_key(k) for k in keys]
end

function join_expr(table, verb, args)
    inputs, options = Any[], Expr[]
    seen = Set{Symbol}()
    for arg in args
        if Meta.isexpr(arg, :kw, 2)
            key, value = arg.args
            key in (:by, :na_matches, :makeunique) || throw(ArgumentError("unknown $verb option: $key"))
            key in seen && throw(ArgumentError("repeated $verb option: $key"))
            push!(seen, key)
            push!(options, Expr(:kw, key, key === :by ? QuoteNode(join_keys(value)) : esc(value)))
        else
            push!(inputs, arg)
        end
    end
    1 <= length(inputs) <= 2 || throw(ArgumentError("expected $verb(table, [by])"))
    if length(inputs) == 2
        :by in seen && throw(ArgumentError("supply the join keys only once"))
        push!(options, Expr(:kw, :by, QuoteNode(join_keys(last(inputs)))))
    end
    Expr(:call, :join_table, Expr(:parameters, options...), table, esc(first(inputs)), QuoteNode(verb))
end

function join_table(table, other, verb; by=nothing, na_matches=:na, makeunique::Bool=true)
    lhs, rhs = plain_table(table), plain_table(other)
    if verb in (:inner_join, :left_join) && na_matches === :na && makeunique &&
       table isa DataFrame && other isa DataFrame &&
       by isa Vector{Union{Symbol,Pair{Symbol,Symbol}}} && length(by) == 1
        key = only(by)
        if key isa Symbol || first(key) === last(key)
            out = unique_right_join(lhs, rhs, key isa Symbol ? key : first(key), verb)
            isnothing(out) || return out
        end
    end
    isnothing(by) && (by = intersect(propertynames(lhs), propertynames(rhs)))
    isempty(by) && throw(ArgumentError("no common columns; supply join keys with by"))
    matchmissing = na_matches === :na ? :equal : na_matches === :never ? :notequal : na_matches
    join = getproperty(table_joins, verb)
    out = if verb in (:semi_join, :anti_join)
        join(lhs, rhs; on=by, matchmissing)
    elseif verb === :full_join && matchmissing === :notequal
        # DataFrames cannot keep unmatched missing keys on both sides with :notequal.
        flag = gensym(:missing_key)
        lhs, rhs = DataFrame(lhs; copycols=false), DataFrame(rhs; copycols=false)
        lhs[!, flag] = falses(nrow(lhs))
        keys = [k isa Symbol ? k : last(k) for k in by]
        rhs[!, flag] = [any(k -> ismissing(rhs[i, k]), keys) for i in 1:nrow(rhs)]
        joined = join(lhs, rhs; on=[by; flag], matchmissing=:equal, makeunique, order=:left)
        select!(joined, Not(flag))
    else
        order = verb === :right_join ? :right : :left
        join(lhs, rhs; on=by, matchmissing, makeunique, order)
    end
    regroup_like(out, table)
end

@noinline function unique_right_join(lhs::DataFrame, rhs::DataFrame, key::Symbol, verb=:inner_join)
    hasproperty(lhs, key) && hasproperty(rhs, key) || return nothing
    left = verb === :left_join
    lkey, rkey = lhs[!, key], rhs[!, key]
    typeof(lkey) === typeof(rkey) || return nothing
    lkey isa Vector{Int} || (left && lkey isa Vector{String}) || return nothing
    names, rnames = propertynames(lhs), propertynames(rhs)
    for name in rnames
        name === key || !hasproperty(lhs, name) || return nothing
    end
    for (df, n) in ((lhs, length(lkey)), (rhs, length(rkey)))
        isempty(metadatakeys(df)) && isempty(colmetadatakeys(df)) || return nothing
        for col in eachcol(df)
            length(col) == n && gatherable(col) || return nothing
        end
    end
    rows = left ? left_join_rows(lkey, rkey, length(rnames) - 1) : unique_right_rows(lkey, rkey)
    isnothing(rows) && return nothing
    lrows, rrows = rows
    columns = AbstractVector[]
    for col in eachcol(lhs)
        push!(columns, gather_column(col, lrows))
    end
    for name in rnames
        name === key && continue
        push!(names, name)
        col = rhs[!, name]
        push!(columns, left ? left_join_column(col, rrows) : gather_column(col, rrows))
    end
    DataFrame(columns, names; copycols=false)
end

function left_join_rows(lkey::Vector{K}, rkey::Vector{K}, nvalues) where K
    lookup = hash_right_lookup(rkey)
    isnothing(lookup) && return nothing
    # Materialize indices only when multiple right columns share them.
    rows = (lookup(k) for k in lkey)
    (:, nvalues > 1 ? collect(rows) : rows)
end

# DataFrames widens right columns even when every left key matches.
function left_join_column(col::Vector{T}, rows) where T
    out = Vector{Union{Missing,T}}(undef, length(rows))
    for (i, j) in enumerate(rows)
        out[i] = iszero(j) ? missing : col[j]
    end
    out
end

function dense_right_lookup(rkey::Vector{Int})
    isempty(rkey) && return nothing
    lo, hi = extrema(rkey)
    # The unsigned difference is exact even when the signed difference would overflow.
    span = (hi % UInt) - (lo % UInt)
    span < (1 << 20) && span ÷ 4 < length(rkey) || return nothing
    index = zeros(Int, Int(span) + 1)
    @inbounds for j in eachindex(rkey)
        i = rkey[j] - lo + 1
        iszero(index[i]) || return nothing
        index[i] = j
    end
    k -> lo <= k <= hi ? index[k - lo + 1] : 0
end

function unique_right_rows(lkey::Vector{Int}, rkey::Vector{Int})
    lrows, rrows = Int[], Int[]
    isempty(rkey) && return lrows, rrows
    lookup = dense_right_lookup(rkey)
    isnothing(lookup) && return nothing
    for i in eachindex(lkey)
        j = lookup(lkey[i])
        if !iszero(j)
            push!(lrows, i)
            push!(rrows, j)
        end
    end
    lrows, rrows
end

gatherable(col) = col isa Vector && col isa PrimitiveFilterColumn
function gatherable(col::Union{Vector{String},Vector{Union{Missing,String}}})
    for i in eachindex(col)
        isassigned(col, i) || return false
    end
    true
end

# Keep checked indexing behind a package-owned specialization for each storage type.
@noinline gather_column(col::Vector, rows::Vector{Int}) = col[rows]
@noinline gather_column(col::Vector, ::Colon) = copy(col)

# Let DataFrames handle custom storage, metadata and parallel column copies.
function gather_rows(df, rows, cols=:)
    df isa DataFrame && isempty(metadatakeys(df)) && isempty(colmetadatakeys(df)) ||
        return df[rows, cols]
    # DataFrames can copy columns in parallel starting at 100,000 selected rows.
    Threads.nthreads() > 1 && length(rows) >= 100_000 && return df[rows, cols]
    names = cols isa Colon ? propertynames(df) : cols
    columns = AbstractVector[df[!, name] for name in names]
    for col in columns
        col isa Vector{<:Union{Missing,Bool,Base.BitInteger,Base.IEEEFloat,String}} ||
            return df[rows, cols]
    end
    indices = rows isa AbstractVector{Bool} ? findall(rows) : rows
    for i in eachindex(columns)
        columns[i] = gather_column(columns[i], indices)
    end
    DataFrame(columns, names; copycols=false)
end

function join_filter_expr(table, args, filter_call)
    is_call(filter_call, :filter) && length(filter_call.args) == 2 || return nothing
    cond = filter_call.args[2]
    is_call(cond, :(==)) && length(cond.args) == 3 || return nothing
    op, x, y = cond.args
    x isa Symbol && y isa Symbol && x ∉ column_constants && y ∉ column_constants || return nothing

    # Only explicit, single-name keys and default join options.
    length(args) == 2 || return nothing
    other, key = args
    (other isa Symbol || Meta.isexpr(other, :call) || Meta.isexpr(other, :ref)) || return nothing
    if Meta.isexpr(key, :kw, 2) && key.args[1] === :by
        key = key.args[2]
    end
    key isa Symbol || return nothing

    rhs, joined, result = gensym.((:rhs, :joined, :result))
    by = QuoteNode(join_keys(key))
    fallback = table_filter_expr(joined, filter_call, ordered_args(filter_call))
    quote
        let $rhs = $(esc(other))
            $result = if $(base_filter_binding(op))
                join_filter($table, $rhs, $by, $(QuoteNode(x)), $(QuoteNode(y)))
            end
            if $result === nothing
                $joined = join_table($table, $rhs, :inner_join; by=$by)
                $fallback
            else
                $result
            end
        end
    end
end

join_filter_column(col) = col isa PrimitiveFilterColumn
join_filter_column(col::Vector{String}) = all(i -> isassigned(col, i), eachindex(col))

function join_filter(lhs, rhs, by, x, y)
    lhs isa DataFrame && rhs isa DataFrame || return nothing
    key = only(by)
    hasproperty(lhs, key) && hasproperty(rhs, key) || return nothing
    any(name -> name !== key && hasproperty(lhs, name), propertynames(rhs)) && return nothing
    hasproperty(lhs, x) || ((x, y) = (y, x))  # Builtin numeric equality is symmetric.
    y !== key && hasproperty(lhs, x) && hasproperty(rhs, y) || return nothing
    a, b = lhs[!, x], rhs[!, y]
    a isa PrimitiveFilterColumn && b isa PrimitiveFilterColumn || return nothing
    lkey, rkey = lhs[!, key], rhs[!, key]
    # These keys need no missing, NaN, signed-zero or promotion checks.
    lkey isa Union{Vector{Int},Vector{String}} && typeof(lkey) === typeof(rkey) || return nothing
    # Matching metadata can invoke user-defined equality during the original join.
    isempty(metadatakeys(lhs)) || isempty(metadatakeys(rhs)) || return nothing
    isempty(colmetadatakeys(lhs, key)) || isempty(colmetadatakeys(rhs, key)) || return nothing
    for (df, keys) in ((lhs, lkey), (rhs, rkey))
        n = length(keys)
        n > 0 || return nothing
        for col in eachcol(df)
            join_filter_column(col) && length(col) == n || return nothing
        end
    end
    rows = join_filter_rows(lkey, rkey, a, b)
    isnothing(rows) && return nothing
    join_table(gather_rows(lhs, rows), rhs, :inner_join; by)
end

function join_filter_rows(lkey::Vector{K}, rkey::Vector{K}, a, b) where K
    if K === Int
        lookup = dense_right_lookup(rkey)
        isnothing(lookup) || return matching_rows(lookup, lkey, a, b)
    end
    lookup = hash_right_lookup(rkey)
    isnothing(lookup) ? nothing : matching_rows(lookup, lkey, a, b)
end

function hash_right_lookup(rkey::Vector{K}) where K
    index = Dict{K,Int}()
    for j in eachindex(rkey)
        get!(index, rkey[j], j) == j || return nothing
    end
    k -> get(index, k, 0)
end

function matching_rows(lookup::F, lkey, a, b) where F
    rows = Int[]
    # Stop early if the selected side is getting too large to justify a second join.
    limit = max(64, length(lkey) ÷ 8)
    @inbounds for i in eachindex(lkey)
        j = lookup(lkey[i])
        if j != 0 && (a[i] == b[j]) === true
            length(rows) == limit && return nothing
            push!(rows, i)
        end
    end
    rows
end

precompile(join_filter, (DataFrame, DataFrame, Vector{Union{Symbol,Pair{Symbol,Symbol}}}, Symbol, Symbol))

function bind_expr(table, verb, args)
    inputs, options = Any[], Expr[]
    for arg in args
        if Meta.isexpr(arg, :kw, 2)
            verb === :bind_rows && arg.args[1] === :id && isempty(options) ||
                throw(ArgumentError("unexpected $verb option: $arg"))
            push!(options, Expr(:kw, :source, esc(arg.args[2])))
        elseif Meta.isexpr(arg, :..., 1)
            push!(inputs, Expr(:..., esc(only(arg.args))))
        else
            push!(inputs, esc(arg))
        end
    end
    Expr(:call, :bind_tables, Expr(:parameters, options...), QuoteNode(verb), table, inputs...)
end

bind_rows(df, others...; source) = vcat(df, others...; cols=:union, source)

function bind_rows(df::DataFrame, other::DataFrame, rest::DataFrame...; source)
    if isnothing(source)
        out = bind_dense_rows(DataFrame[df, other, rest...])
        isnothing(out) || return out
    end
    vcat(df, other, rest...; cols=:union, source)
end

bind_eltype(col::Vector) = eltype(col)
bind_eltype(::Nothing) = Missing

function bind_dense_column(::Type{T}, offsets, cols) where T
    out = allocatecolumn(T, last(offsets))
    for (j, src) in enumerate(cols)
        values = isnothing(src) ? Iterators.repeated(missing, offsets[j+1] - offsets[j]) : src
        copyto!(out, offsets[j] + 1, values)
    end
    out
end

function bind_dense_rows(dfs::Vector{DataFrame})
    # Let DataFrames handle metadata and non-dense columns. Only drop zero-column frames:
    # a typed, zero-row frame still contributes its schema and missingness.
    for df in dfs
        isempty(metadatakeys(df)) && isempty(colmetadatakeys(df)) || return nothing
        all(col -> col isa Vector, eachcol(df)) || return nothing
    end
    filter!(df -> ncol(df) != 0, dfs)
    names = Symbol[]
    for df in dfs
        union!(names, propertynames(df))
    end

    offsets = cumsum([0; nrow.(dfs)])
    cols = Vector{Union{Nothing,Vector}}(undef, length(dfs))
    out = Vector{AbstractVector}(undef, length(names))
    for (i, name) in enumerate(names)
        for (j, df) in enumerate(dfs)
            cols[j] = hasproperty(df, name) ? df[!, name] : nothing
        end
        T = mapreduce(bind_eltype, promote_type, cols)
        out[i] = bind_dense_column(T, offsets, cols)
    end
    DataFrame(out, names; copycols=false)
end

function bind_tables(verb, table, inputs...; source=nothing)
    df = plain_table(table)
    others = map(plain_table, inputs)
    out = verb === :bind_rows ? bind_rows(df, others...; source) :
                               hcat(df, others...; makeunique=true)
    regroup_like(out, table)
end
