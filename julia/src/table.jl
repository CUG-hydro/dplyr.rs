using DataFrames: GroupedDataFrame, groupcols, metadata, metadata!

plain_table(df::AbstractDataFrame) = df
function plain_table(g::GroupedDataFrame)
    # A DataFrames group view may exclude rows (skipmissing or a subset of groups).
    ids = groupindices(g)
    any(ismissing, ids) ? view(parent(g), findall(!ismissing, ids), :) : parent(g)
end

group_keys(::AbstractDataFrame) = Symbol[]
group_keys(g::GroupedDataFrame) = groupcols(g)
drop_policy(::AbstractDataFrame) = true
drop_policy(g::GroupedDataFrame) = metadata(parent(g), "dplyr.drop", true)

function regroup(df, keys, drop)
    isempty(keys) && return df
    if metadata(df, "dplyr.drop", true) != drop
        df = DataFrame(df; copycols=false)  # Do not set metadata on the caller's table.
        metadata!(df, "dplyr.drop", drop; style=:note)
    end
    groupby(df, keys; sort=true)
end

regroup_like(df, ::AbstractDataFrame) = df
regroup_like(df, table::GroupedDataFrame) = regroup(df, group_keys(table), drop_policy(table))

function group_table(table, df, columns; add::Bool=false, drop::Bool=drop_policy(table))
    keys = add ? union(group_keys(table), columns) : columns
    regroup(df, keys, drop)
end

function counted_table(table, df, added; drop=drop_policy(table), tally=false, options...)
    keys = group_keys(table)
    out = count_rows(df, keys, added; drop, options...)
    # count restores the input groups; tally is a summary over the existing keys.
    regroup(out, tally ? keys[1:end-1] : keys, drop_policy(table))
end

function table_summary(table, plan)
    df, keys = plain_table(table), group_keys(table)
    isempty(keys) && return run_plan(df, plan...)
    isdisjoint(keys, plan.outputs) || throw(ArgumentError("summary name conflicts with a grouping column"))
    inputs = union(plan.inputs, keys)
    groups = [Step(12, findfirst(==(k), inputs) - 1) for k in keys]
    run_plan(df, inputs, vcat(groups, plan.steps), vcat(keys, plan.outputs))
end

is_by_arg(arg) = Meta.isexpr(arg, :kw, 2) && first(arg.args) === :by
has_local_by(call) = Meta.isexpr(call, :call) && first(call.args) in (:filter, :mutate, :transmute, :summarise) &&
                     any(is_by_arg, ordered_args(call))

function local_by_expr(table, verb, args; native=true)
    options = filter(is_by_arg, args)
    length(options) == 1 || throw(ArgumentError("repeated by option in $verb"))
    by = only(options).args[2]
    args = filter(!is_by_arg, args)
    by === :nothing && return table_query(table, [Expr(:call, verb, args...)]; native)
    selectors = Meta.isexpr(by, :tuple) || Meta.isexpr(by, :vect) ? by.args :
                is_call(by, :c) ? by.args[2:end] : (by,)
    specs = selection_specs(selectors, verb)
    keys = gensym(:keys)
    result = verb === :filter ? :(filter_rows($table, $keys, $(filter_conditions(args)))) :
             across_expr(table, keys, verb, args; temporary=true)
    quote
        $table isa GroupedDataFrame && throw(ArgumentError("by cannot be used on a grouped table"))
        let $keys = selection_columns($table, $specs)
            $result
        end
    end
end

# Rebind the table once per verb: callers may supply an expression, not just a variable.
function table_query(input, calls; native=true, post=true)
    table = gensym(:table)
    body = Expr(:block)
    i = 1
    while i <= length(calls)
        if post
            segment = post_query(table, calls, i; native)
            if !isnothing(segment)
                step, i = segment
                push!(body.args, :($table = $step))
                continue
            end
        end
        call = calls[i]
        i += 1
        # Group directly in Rust, even between Julia verbs; unsupported summaries stay in Julia.
        if native && is_call(call, :group_by) && i <= length(calls) &&
           is_call(calls[i], :summarise) && !has_local_by(calls[i])
            summary = try
                native_query(:(plain_table($table)), Expr(:block, call, calls[i]))
            catch err
                err isa ArgumentError || rethrow()
                nothing
            end
            if !isnothing(summary)
                keys = QuoteNode(Symbol[call.args[2:end]...])
                fallback = across_expr(:(plain_table($table)), keys, :summarise, ordered_args(calls[i]); native)
                guard = plan_bindings((calls[i],))
                push!(body.args, :($table = $guard ? $summary : $fallback))
                i += 1
                continue
            end
        end
        Meta.isexpr(call, :call) || throw(ArgumentError("expected a table verb: $call"))
        verb, args = first(call.args), ordered_args(call)
        step = if has_local_by(call)
            local_by_expr(table, verb, args; native)
        elseif verb in (:group_by, :count, :tally)
            group_expr(table, verb, args)
        elseif verb === :ungroup && isempty(args)
            :(plain_table($table))
        elseif verb in (:select, :rename, :rename_with)
            borrow = i <= length(calls) && projection_borrow(table, calls, i)
            select_expr(table, verb, args, borrow)
        elseif verb in (:arrange, :slice_min, :slice_max)
            order_expr(table, verb, args)
        elseif verb === :distinct
            distinct_expr(table, args)
        elseif haskey(table_joins, verb)
            fused = verb === :inner_join && i <= length(calls) ? join_filter_expr(table, args, calls[i]) : nothing
            if isnothing(fused)
                join_expr(table, verb, args)
            else
                i += 1
                fused
            end
        elseif verb in (:bind_rows, :bind_cols)
            bind_expr(table, verb, args)
        elseif verb in (:slice, :slice_head, :slice_tail, :slice_sample)
            slice_expr(table, verb, args)
        elseif verb in (:pivot_longer, :pivot_wider)
            pivot_expr(table, verb, args)
        elseif verb in (:drop_missing, :fill_missing, :pull, :relocate, :head)
            rows_columns_expr(table, verb, args)
        elseif verb in (:separate, :unite, :separate_rows)
            text_columns_expr(table, verb, args)
        elseif verb in (:clean_names, :glimpse, :summary)
            inspect_expr(table, verb, args)
        elseif verb in (:nest, :unnest_longer, :unnest_wider)
            nest_expr(table, verb, args)
        elseif verb === :filter
            table_filter_expr(table, call, args)
        elseif verb === :transmute || needs_table_transform(verb, args)
            result = across_expr(:(plain_table($table)), :(group_keys($table)), verb, args; native)
            verb === :summarise ? result : :(regroup_like($result, $table))
        elseif verb === :mutate
            mutations = map(mutation, args)
            source = mutate_input(table, args, calls, i)
            result = :(mutate_columns!($source, group_keys($table), [$(mutations...)]))
            :(regroup_like($result, $table))
        elseif verb === :summarise
            try
                p = plan(call)
                fallback = across_expr(:(plain_table($table)), :(group_keys($table)), verb, args; native)
                guard = plan_bindings((call,))
                if native
                    :($guard ? table_summary($table, $(QuoteNode(p))) : $fallback)
                else
                    :(let result = $guard && $table isa AbstractDataFrame ?
                            run_plan($table, $(QuoteNode(p))...; native=false) : nothing
                          result === nothing ? $fallback : result
                      end)
                end
            catch err
                err isa ArgumentError || rethrow()
                fresh = i > 2 && reusable_groups(calls[i-2], args)
                source = fresh ? table : :(plain_table($table))
                across_expr(source, :(group_keys($table)), verb, args; native)
            end
        else
            throw(ArgumentError("unsupported table verb: $call"))
        end
        push!(body.args, :($table = $step))
    end
    :(let $table = $input; $body; $table end)
end

# External groups can omit rows. Reuse only the preceding plain group_by, and
# only for direct calls with column names or numeric literals as arguments.
# Resolving a computed callable before the summary could mutate the keys.
function reusable_groups(previous, args)
    is_call(previous, :group_by) && length(previous.args) > 1 || return false
    all(x -> x isa Symbol, previous.args[2:end]) || return false
    for arg in args
        Meta.isexpr(arg, :kw, 2) || return false
        rhs = arg.args[2]
        Meta.isexpr(rhs, :call) && first(rhs.args) isa Symbol || return false
        all(x -> x isa Union{Symbol,Number}, Iterators.drop(rhs.args, 1)) || return false
    end
    true
end

function group_expr(table, verb, args)
    columns, options, computed = Symbol[], Expr[], Expr[]
    allowed = verb === :tally ? (:wt, :sort, :name) :
              verb === :count ? (:wt, :sort, :name, :drop) : (:add, :drop)
    seen = Set{Symbol}()
    for arg in args
        if arg isa Symbol
            verb === :tally && throw(ArgumentError("tally counts existing groups; use count to add columns"))
            arg in columns || push!(columns, arg)
            continue
        end
        (Meta.isexpr(arg, :kw, 2) || Meta.isexpr(arg, :(=), 2)) || throw(ArgumentError("expected column or option in $verb: $arg"))
        k, v = arg.args
        if !(k in allowed)
            verb === :tally && throw(ArgumentError("unknown tally option: $k"))
            rhs = v isa Symbol ? :(identity($v)) : v
            push!(computed, mutation(Expr(:kw, k, rhs)))
            k in columns || push!(columns, k)
            continue
        end
        k in seen && throw(ArgumentError("repeated $verb option: $k"))
        push!(seen, k)
        if k === :wt
            v isa Symbol || throw(ArgumentError("wt must name a column"))
            value = v === :nothing ? nothing : QuoteNode(v)
        elseif k === :name && v isa String
            value = QuoteNode(Symbol(v))
        else
            value = esc(v)
        end
        push!(options, Expr(:kw, k, value))
    end
    verb === :tally && push!(options, Expr(:kw, :tally, true))
    f = verb === :group_by ? :group_table : :counted_table
    df = :(plain_table($table))
    # Computed grouping keys are evaluated on the ungrouped input, even after group_by.
    isempty(computed) || (df = :(mutate_columns!(DataFrame($df), Symbol[], [$(computed...)])))
    Expr(:call, f, Expr(:parameters, options...), table, df, QuoteNode(columns))
end
