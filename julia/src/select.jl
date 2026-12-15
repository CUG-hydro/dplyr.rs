import DataFrames: Between, Cols, SubDataFrame, rename!, select

struct WhereColumns{F}
    predicate::F
end

column_type(x, T) = Base.nonmissingtype(eltype(x)) <: T && Base.nonmissingtype(eltype(x)) !== Union{}
as_regex(pattern, flags...) = Regex(pattern, flags...)
as_regex(pattern::Regex) = pattern

function selector_expr(arg)
    arg isa Integer && return arg
    arg === :(:) && return Colon()
    if Meta.isexpr(arg, :vect) || Meta.isexpr(arg, :tuple)
        return Expr(:tuple, map(selector_expr, arg.args)...)
    elseif Meta.isexpr(arg, :call)
        f, xs = first(arg.args), arg.args[2:end]
        isempty(xs) && f === :everything && return Colon()
        if f in (:Cols, :c)
            return Expr(:tuple, map(selector_expr, xs)...)
        elseif f in (:Between, :(:)) && length(xs) == 2
            return Expr(:call, :Between, map(selector_expr, xs)...)
        elseif f in (:starts_with, :startswith, :ends_with, :endswith, :contains) && length(xs) == 1
            pred = f in (:starts_with, :startswith) ? startswith : f in (:ends_with, :endswith) ? endswith : contains
            return :(Cols(Base.Fix2($pred, $(esc(only(xs))))))
        elseif f === :matches && length(xs) in (1, 2)
            return Expr(:call, :as_regex, map(esc, xs)...)
        elseif f === :where && length(xs) == 1
            predicate = only(xs)
            predicate === :is_numeric && return :(WhereColumns(across_numeric))
            types = (is_number=Number, is_float=AbstractFloat, is_integer=Integer, is_string=AbstractString)
            if predicate isa Symbol && haskey(types, predicate)
                return :(WhereColumns(Base.Fix2(column_type, $(getproperty(types, predicate)))))
            end
            return :(WhereColumns($(esc(predicate))))
        elseif f === :! && length(xs) == 1 && is_call(only(xs), :!) && length(only(xs).args) == 2
            return esc(only(xs).args[2])
        end
    elseif Meta.isexpr(arg, :macrocall) && first(arg.args) === Symbol("@r_str")
        return esc(arg)
    end
    QuoteNode(selection_name(arg))
end

selection_sources(df, selector) = Symbol.(names(df, selector))
selection_sources(df, ::Colon) = propertynames(df)
function selection_sources(df, selector::Symbol)
    hasproperty(df, selector) || throw(ArgumentError("unknown column: $selector"))
    [selector]
end
selection_sources(df, selector::Tuple) = unique!(reduce(vcat, (selection_sources(df, s) for s in selector); init=Symbol[]))
selection_sources(df, selector::WhereColumns) = filter(c -> selector.predicate(df[!, c]), propertynames(df))

function selection_name(x)
    x isa QuoteNode && (x = x.value)
    x isa Symbol && return x
    x isa String && return Symbol(x)
    throw(ArgumentError("expected a column name: $x"))
end

function selection_spec(arg, verb)
    if Meta.isexpr(arg, :kw, 2)
        verb === :select || throw(ArgumentError("unexpected selector option in $verb: $arg"))
        new, old = arg.args
        return :(false, $(QuoteNode(selection_name(old))), $(QuoteNode(selection_name(new))))
    end
    if arg isa Integer && arg < 0
        return :(true, $(-arg), nothing)
    end
    exclude = (is_call(arg, :-) || is_call(arg, :!) && !is_call(last(arg.args), :!) ||
               is_call(arg, :Not)) && length(arg.args) == 2
    selector = selector_expr(exclude ? arg.args[2] : arg)
    :(($exclude, $selector, nothing))
end

const SelectionSpec = Tuple{Bool,Any,Union{Nothing,Symbol}}
selection_specs(args, verb) = Expr(:ref, SelectionSpec, map(a -> selection_spec(a, verb), args)...)
selection_columns(df, specs) = first.(selected_columns(df, specs))

# A plain projection copies its output. Until then literal comparisons only read
# columns through views. Never lend columns to selectors that can call user code.
function plain_projection(call)
    is_call(call, :rename) && return true
    is_call(call, :select) || return false
    all(a -> a isa Union{Symbol,String,Int} || Meta.isexpr(a, :kw, 2), ordered_args(call))
end

function projection_borrow(table, calls, i)
    plain_projection(calls[i-1]) || return false
    j = after_literal_filters(calls, i)
    j <= length(calls) && plain_projection(calls[j]) || return false
    guard = plan_bindings(calls[i:j-1])
    :($guard && borrowable_columns($table))
end

function borrowable_columns(df)
    df isa DataFrame && isempty(metadatakeys(df)) && isempty(colmetadatakeys(df)) || return false
    all(col -> col isa Vector{<:Union{Missing,Bool,Base.BitInteger,Base.IEEEFloat,String}}, eachcol(df))
end

function select_expr(table, verb::Symbol, args, borrow)
    if verb === :rename_with
        isempty(args) && throw(ArgumentError("expected rename_with(function, [columns...])"))
        specs = selection_specs(args[2:end], verb)
        return :(rename_with_table($table, $(esc(first(args))), $specs))
    end
    if verb === :rename
        pairs = Pair{Symbol,Symbol}[]
        for arg in args
            Meta.isexpr(arg, :kw, 2) || throw(ArgumentError("expected new = old in rename: $arg"))
            new, old = arg.args
            push!(pairs, selection_name(old) => selection_name(new))
        end
        # Only targets outside the source set can collide with untouched columns.
        # Leave duplicate diagnostics to the runtime path, after checking sources.
        sources, targets = first.(pairs), last.(pairs)
        checks = allunique(sources) && allunique(targets) ? setdiff(targets, sources) : nothing
        return :(rename_table($table, $(QuoteNode(pairs)), $(QuoteNode(checks)), $borrow))
    end
    specs = selection_specs(args, verb)
    :(select_table($table, $specs, $borrow))
end

function selected_columns(df, specs)
    selected = Pair{Symbol,Union{Nothing,Symbol}}[]
    for (i, (exclude, selector, alias)) in enumerate(specs)
        sources = selection_sources(df, selector)
        if exclude
            i == 1 && append!(selected, (col => nothing for col in propertynames(df)))
            filter!(p -> first(p) ∉ sources, selected)
        else
            for source in sources
                if isnothing(alias)
                    any(p -> first(p) === source, selected) || push!(selected, source => nothing)
                else
                    (source => alias) in selected && continue
                    # An explicit alias replaces an implicit selection at its original position.
                    pos = findfirst(==(source => nothing), selected)
                    isnothing(pos) ? push!(selected, source => alias) : (selected[pos] = source => alias)
                end
            end
        end
    end
    [source => something(alias, source) for (source, alias) in selected]
end

function rename_table(table, pairs, checks=nothing, borrow=false)
    df = plain_table(table)
    for (source, _) in pairs
        hasproperty(df, source) || throw(ArgumentError("unknown column: $source"))
    end
    if !isnothing(checks) && !(table isa GroupedDataFrame)
        any(c -> hasproperty(df, c), checks) && throw(ArgumentError("duplicate output column name in rename"))
        out = borrow ? copy(df; copycols=false) : copy(df)
        return rename!(out, pairs)
    end

    aliases = Dict{Symbol,Symbol}()
    for (source, alias) in pairs
        haskey(aliases, source) && throw(ArgumentError("column renamed more than once: $source"))
        aliases[source] = alias
    end
    columns = [get(aliases, c, c) for c in propertynames(df)]
    allunique(columns) || throw(ArgumentError("duplicate output column name in rename"))
    keys = [get(aliases, k, k) for k in group_keys(table)]
    regroup(rename!(copy(df), columns), keys, drop_policy(table))
end

function rename_with_table(table, f, specs)
    df = plain_table(table)
    cols = isempty(specs) ? propertynames(df) : selection_columns(df, specs)
    pairs = Pair{Symbol,Symbol}[col => selection_name(f(String(col))) for col in cols]
    rename_table(table, pairs)
end

function select_table(table, specs, borrow)
    df, keys = plain_table(table), group_keys(table)
    projection = selected_columns(df, specs)
    required, outkeys = Pair{Symbol,Symbol}[], Symbol[]
    for key in keys
        pos = findfirst(p -> first(p) === key, projection)
        if isnothing(pos)
            push!(required, key => key)
            push!(outkeys, key)
        else
            push!(outkeys, (key => key) in projection ? key : last(projection[pos]))
        end
    end
    projection = vcat(required, projection)
    names = last.(projection)
    allunique(names) || throw(ArgumentError("duplicate output column name in select"))
    # An N×0 projection would silently become 0×0 and make a subsequent count() wrong.
    isempty(projection) && nrow(df) > 0 && throw(ArgumentError("DataFrames cannot retain rows without columns"))
    # Gather filtered rows from the parent without per-column transformations.
    plain = all(p -> first(p) === last(p), projection)
    rows = df isa SubDataFrame ? parentindices(df)[1] : nothing
    out = if plain && !borrow && rows isa Vector{Int}
        gather_rows(parent(df), rows, names)
    else
        cols = plain && df isa DataFrame ? names : projection
        select(df, cols; copycols=!borrow)
    end
    regroup(out, outkeys, drop_policy(table))
end
