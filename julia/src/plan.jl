# Expand only the small query plan, never a Julia function specialised on the input table.
const comparisons = (:>, :>=, :<, :<=, :(==), :(!=))
const reductions = (:mean, :sum, :minimum, :maximum)
is_call(x, f) = Meta.isexpr(x, :call) && first(x.args) === f

# Match Expr.args so single verbs and blocks share one planner specialization.
query_calls(block) = Meta.isexpr(block, :block) ? filter(x -> !(x isa LineNumberNode), block.args) : Any[block]

# Julia moves arguments after `;` ahead of positional arguments in the AST.
function ordered_args(call)
    args = call.args
    length(args) > 1 && Meta.isexpr(args[2], :parameters) ?
        append!(args[3:end], (args[2]::Expr).args) : args[2:end]
end

is_external(x) = is_call(x, :!) && length(x.args) == 2 &&
                 is_call(x.args[2], :!) && length(x.args[2].args) == 2

function filter_parts(call; external=false)
    length(call.args) == 2 || return nothing
    comparison_parts(call.args[2]; external)
end

function comparison_parts(cond; external=false)
    Meta.isexpr(cond, :call, 3) || return nothing
    op, x, value = cond.args
    op isa Symbol || return nothing
    k = findfirst(==(op), comparisons)
    !isnothing(k) && x isa Symbol && x ∉ column_constants || return nothing
    value isa Union{Int64,Float64} && return (k, x, value)
    # Only read a binding early, never evaluate an arbitrary !!expression.
    external && is_external(value) || return nothing
    name = value.args[2].args[2]
    name isa Symbol ? (k, x, name) : nothing
end

function filter_expr(df, call)
    k, col, value = filter_parts(call)
    :(_before_mutate($df, $(getfield(Base, comparisons[k])), $(QuoteNode(col)), $value))
end

function plan(block)
    inputs, outputs, steps = Symbol[], Symbol[], Step[]
    function column(x)
        x isa Symbol || throw(ArgumentError("expected a column name: $x"))
        x in inputs || push!(inputs, x)
        findfirst(==(x), inputs) - 1
    end
    function output(x)
        x isa Symbol && !(x in outputs) || throw(ArgumentError("invalid or duplicate output: $x"))
        push!(outputs, x)
    end
    calls = query_calls(block)
    !isempty(calls) && is_call(last(calls), :summarise) || throw(ArgumentError("end the query with summarise(...)"))
    grouped = false
    for (j, call) in enumerate(calls)
        if is_call(call, :filter) && !grouped && length(call.args) == 2
            k, x, value = filter_parts(call)
            s = Step(value isa Int64 ? k-1 : k+5, column(x), value)
            push!(steps, s)
        elseif is_call(call, :group_by) && !grouped && length(call.args) > 1
            grouped = true
            for x in call.args[2:end]
                output(x)
                push!(steps, Step(12, column(x)))
            end
        elseif j == length(calls) && length(call.args) > 1
            for arg in call.args[2:end]
                Meta.isexpr(arg, :kw, 2) || throw(ArgumentError("expected name = reduction(column)"))
                name, expr = arg.args
                output(name)
                if is_call(expr, :n) && length(expr.args) == 1
                    push!(steps, Step(13))
                    continue
                end
                Meta.isexpr(expr, :call) && length(expr.args) in (2, 3) || throw(ArgumentError("unsupported summary: $expr"))
                op, x = expr.args[1:2]
                k = findfirst(==(op), reductions)
                isnothing(k) && throw(ArgumentError("unsupported reduction: $op"))
                na_rm = false
                if length(expr.args) == 3
                    opt = expr.args[3]
                    Meta.isexpr(opt, :kw, 2) && opt.args[1] === :na_rm && opt.args[2] isa Bool ||
                        throw(ArgumentError("expected na_rm = true or false"))
                    na_rm = opt.args[2]
                end
                push!(steps, Step(13+k, column(x), na_rm))
            end
        else
            throw(ArgumentError("expected filter → optional group_by → summarise; got $call"))
        end
    end
    (; inputs, steps, outputs)
end

# mean is also a DSL reduction when Statistics is not imported. n() and desc()
# are DSL syntax, not calls into the caller. All other candidates need identity.
function builtin_binding(name; stable=false)
    binding = esc(name)
    defined = Expr(:isdefined, binding)
    f = name === :mean ? statistics_mean : getfield(Base, name)
    test = :($defined && $binding === $(QuoteNode(f)))
    if stable
        scope = esc(:(@__MODULE__))
        test = :($test && isconst($scope, $(QuoteNode(name))) && fieldcount(typeof(() -> $binding)) == 0)
    end
    name === :mean && !stable ? :(!$defined || $test) : test
end

function plan_bindings(calls; stable=false)
    names = Symbol[]
    for call in calls
        if is_call(call, :filter)
            push!(names, comparisons[first(filter_parts(call; external=true))])
        elseif is_call(call, :summarise)
            for arg in ordered_args(call)
                f = first(last(arg.args).args)
                f in reductions && push!(names, f)
            end
        end
    end
    reduce((a, b) -> :($a && $b), (builtin_binding(f; stable) for f in unique(names)); init=true)
end

function native_query(df, block)
    names, steps, outputs = plan(block)
    :(run_plan($df, $(QuoteNode(names)), $(QuoteNode(steps)), $(QuoteNode(outputs))))
end

# The caller truncates the plan at the last fully supported arrange.
function append_order!(p, args)
    isempty(args) && return false
    for (i, arg) in enumerate(args)
        desc = is_call(arg, :desc) && length(arg.args) == 2
        name = desc ? arg.args[2] : arg
        name isa Symbol || return false
        col = findfirst(==(name), p.outputs)
        isnothing(col) && return false
        push!(p.steps, Step(i == 1 ? 30 : 31, col-1, desc))
    end
    true
end

function after_literal_filters(calls, i)
    while i <= length(calls) && is_call(calls[i], :filter) && !isnothing(filter_parts(calls[i]))
        i += 1
    end
    i
end

post_filter(op, col, value) = Step(value isa Int64 ? op : op + 6, col, value)

# Extend the existing summary plan only through an arrange: a trailing
# filter alone exposes a view of the *unfiltered* parent and cannot be elided.
function post_query(table, calls, start; native=true)
    after_filters = after_literal_filters(calls, start)
    i = after_filters
    i <= length(calls) && is_call(calls[i], :group_by) && (i += 1)
    i <= length(calls) && is_call(calls[i], :summarise) || return nothing
    if native
        i < length(calls) || return nothing
        is_call(calls[i+1], :filter) || is_call(calls[i+1], :arrange) || return nothing
    else
        i > after_filters || return nothing  # Julia's dense kernel requires a group key.
    end
    prefix = calls[start:i]
    p = try
        plan(Expr(:block, prefix...))
    catch err
        err isa ArgumentError || rethrow()
        return nothing
    end
    last_call, last_step = native ? (0, 0) : (i, length(p.steps))
    bounds = Pair{Int,Symbol}[]
    for j in i+1:length(calls)
        call = calls[j]
        if is_call(call, :filter)
            parts = filter_parts(call; external=true)
            isnothing(parts) && break
            k, name, value = parts
            col = findfirst(==(name), p.outputs)
            isnothing(col) && break
            if value isa Symbol
                push!(bounds, (length(p.steps) + 1) => value)
                value = Int64(0)
            end
            push!(p.steps, post_filter(17+k, col-1, value))
        elseif is_call(call, :arrange) && length(call.args) > 1
            append_order!(p, ordered_args(call)) || break
            last_call, last_step = j, length(p.steps)
            native || break  # The Julia kernel handles one arrange at a time.
        else
            break
        end
    end
    last_call == 0 && return nothing
    resize!(p.steps, last_step)
    segment = calls[start:last_call]
    guard = plan_bindings(segment)
    # A shadowed predicate can return a plain Julia table; the following
    # summary/arrange is then eligible again, without repeating the predicate.
    fallback = if native && start < after_filters
        filtered = table_query(table, calls[start:after_filters-1]; post=false)
        table_query(filtered, calls[after_filters:last_call])
    else
        table_query(table, segment; native, post=false)
    end
    args = Expr[]
    for (idx, name) in bounds
        idx > last_step && break
        value = esc(name)
        guard = :($guard && $(Expr(:isdefined, value)))
        push!(args, :(($idx, $value)))
    end
    native && (guard = :(native_ready() && post_ready() && $guard))
    run = :(run_bound_post($table, $(QuoteNode(p)), $native, $(args...)))
    step = :(let result = $guard ? $run : nothing
                 result === nothing ? $fallback : result
             end)
    step, last_call + 1
end

function mutation(arg)
    Meta.isexpr(arg, :kw, 2) && first(arg.args) isa Symbol || throw(ArgumentError("expected name = f(column, ...)"))
    name, rhs = arg.args
    rowwise = Meta.isexpr(rhs, :., 2) && Meta.isexpr(rhs.args[2], :tuple)
    if rowwise || Meta.isexpr(rhs, :call)
        f = first(rhs.args)
        inputs = rowwise ? rhs.args[2].args : rhs.args[2:end]
        helper = f isa Symbol && (haskey(row_helpers, f) || haskey(column_helpers, f))
        if !helper && !isempty(inputs) && all(x -> x isa Symbol && !(x in (:missing, :nothing, :NaN, :Inf)), inputs)
            cols = Symbol[inputs...]
            if rowwise
                return :(Mutation($(QuoteNode(name)), $(QuoteNode(cols)), $(esc(f)), true))
            elseif f in row_calls && allunique(cols)
                return :(row_mutation($(QuoteNode(name)), $(QuoteNode(cols)), () -> $(esc(f)),
                                      $(esc(:(@__MODULE__))), $(QuoteNode(f))))
            elseif !(f in row_calls || f in comparisons || f in (:in, :∈, :∉))
                return :(Mutation($(QuoteNode(name)), $(QuoteNode(cols)), $(esc(f)), false))
            end
        end
    end
    expression_mutation(name, rhs)
end

function mutate_tail(keys, tail)
    isempty(tail) && return nothing
    block(calls) = plan(Expr(:block, calls...))
    isempty(keys) && return (full=block(tail), compact=nothing)
    # Filters act on the mutated rows before Rust groups them for the final summary.
    pos = something(findfirst(call -> !is_call(call, :filter), tail), length(tail) + 1)
    insert!(tail, pos, Expr(:call, :group_by, keys...))
    full = block(tail)
    tail[pos] = Expr(:call, :group_by, gensym(:group))
    compact = block(tail)
    (full=full, compact=isdisjoint(keys, compact.inputs) ? compact : nothing)
end

function arithmetic_bindings!(ops, @nospecialize(x))
    x isa Symbol && return x ∉ column_constants
    x isa LiftNumber && return true
    Meta.isexpr(x, :call) || return false
    f = first(x.args)
    f isa Symbol && f in (:+, :-, :*, :/, :^, :%, :abs, :abs2, :sqrt, :log, :exp) || return false
    push!(ops, f)
    for arg in x.args[2:end]
        arithmetic_bindings!(ops, arg) || return false
    end
    true
end

# Only borrow across arithmetic. A later callable can mutate its input even
# while being resolved, so its own step must copy before evaluating arguments.
function mutate_input(table, args, calls, next)
    fallback = :(DataFrame(plain_table($table)))
    intermediate = next <= length(calls) && is_call(calls[next], :mutate) &&
                   !has_local_by(calls[next]) && !needs_table_transform(:mutate, ordered_args(calls[next]))
    intermediate || (length(args) == 1 && Meta.isexpr(only(args).args[2], :call)) || return fallback
    ops = Symbol[]
    for arg in args
        arithmetic_bindings!(ops, arg.args[2]) || return fallback
    end
    guard = reduce((a, b) -> :($a && $b), (builtin_binding(f) for f in unique(ops)); init=true)
    target = intermediate ? nothing : first(only(args).args)
    :(mutation_frame($table, $guard, $(QuoteNode(target))))
end

function mutate_query(df, calls, last_mutate)
    keys = Symbol[]
    for (i, call) in enumerate(calls[1:last_mutate])
        if is_call(call, :filter)
            df = filter_expr(df, call)
        elseif is_call(call, :group_by)
            cols = call.args[2:end]
            isempty(keys) && !isempty(cols) && all(x -> x isa Symbol, cols) || throw(ArgumentError("expected one group_by(columns...)"))
            append!(keys, cols)
        elseif is_call(call, :mutate)
            length(call.args) > 1 || throw(ArgumentError("expected mutate(name = f(column), ...)"))
            args = call.args[2:end]
            mutations = map(mutation, args)
            input = isempty(keys) ? mutate_input(df, args, calls, i+1) : :(DataFrame($df))
            tail = i == last_mutate ? mutate_tail(keys, calls[i+1:end]) : nothing
            df = :(_mutate!($input, $(QuoteNode(copy(keys))), [$(mutations...)], $(QuoteNode(tail))))
        else
            throw(ArgumentError("expected filter, group_by or mutate; got $call"))
        end
    end
    # Native mutation keeps the grouping built by this query, like the Julia executor.
    last_mutate == length(calls) && !isempty(keys) || return df
    :(regroup($df, $(QuoteNode(keys)), true))
end

function needs_table_transform(verb, args)
    (verb in (:mutate, :summarise) && any(a -> is_call(a, :across), args)) ||
        (verb === :summarise && any(is_distinct_summary, args))
end

# Keep the fused Rust / UDF plan for a filter → group → mutate → summary pipeline.
# Verbs that change the schema or expose a grouped table execute one stage at a time.
function can_fuse(calls)
    isempty(calls) && return false
    (is_call(last(calls), :mutate) || is_call(last(calls), :summarise)) || return false
    grouped = mutated = false
    for (i, call) in enumerate(calls)
        if is_call(call, :group_by)
            (grouped || length(call.args) < 2 || !all(x -> x isa Symbol, call.args[2:end])) && return false
            grouped = true
        elseif is_call(call, :filter)
            (isnothing(filter_parts(call)) || grouped && !mutated) && return false
        elseif is_call(call, :mutate) || (i == length(calls) && is_call(call, :summarise))
            needs_table_transform(first(call.args), ordered_args(call)) && return false
            mutated |= is_call(call, :mutate)
        else
            return false
        end
    end
    true
end

"""
    @dplyr verb(table, ...)
    @dplyr table |> verb(...) |> ...
    @dplyr table begin ... end
    @dplyr julia_only=true table |> verb(...) |> ...

Apply dplyr table verbs to a DataFrame or a GroupedDataFrame.
Prefix any form with `julia_only=true` to execute the verbs in Julia without Rust.
When TidyPolars is not loaded, queries run on the Julia executor automatically.
"""
macro dplyr(df, args...)
    native = native_ready()
    if Meta.isexpr(df, :(=), 2) && first(df.args) === :julia_only
        flag = last(df.args)
        flag isa Bool || throw(ArgumentError("julia_only must be true or false"))
        isempty(args) && throw(ArgumentError("expected a query after julia_only"))
        native = native && !flag
        length(args) == 2 && return expand_query(args[1], args[2]; native)
        df, args = only(args), ()
    end
    length(args) == 1 && return expand_query(df, only(args); native)
    isempty(args) || throw(ArgumentError("expected a table and one query block"))
    block = Expr(:block)
    while is_call(df, :|>) && length(df.args) == 3
        _, df, call = df.args
        push!(block.args, call)
    end
    if isempty(block.args)
        Meta.isexpr(df, :call) || throw(ArgumentError("expected verb(table, ...) or table |> verb(...)"))
        verb, args = first(df.args), ordered_args(df)
        (isempty(args) || Meta.isexpr(first(args), :kw)) &&
            throw(ArgumentError("$verb requires a table as its first argument"))
        return expand_query(first(args), Expr(:call, verb, args[2:end]...); native)
    end
    reverse!(block.args)
    expand_query(df, block; native)
end

function expand_query(df, block; native)
    calls = query_calls(block)
    isempty(calls) && throw(ArgumentError("expected a table verb"))
    if any(c -> is_call(c, :summarize), calls)
        calls = [is_call(c, :summarize) ? Expr(:call, :summarise, c.args[2:end]...) : c for c in calls]
        block = Expr(:block, calls...)
    end
    # Don't build both grouped and native plans when there is nothing to fuse.
    if length(calls) == 1 || all(c -> is_call(c, :mutate), calls) || any(has_local_by, calls)
        return table_query(esc(df), calls; native)
    end
    if length(calls) == 2 && is_call(first(calls), :group_by) && is_call(last(calls), :summarise)
        keys, args = first(calls).args[2:end], ordered_args(last(calls))
        if !isempty(keys) && all(x -> x isa Symbol, keys) && needs_table_transform(:summarise, args)
            return across_expr(:(plain_table($(esc(df)))), QuoteNode(unique(Symbol[keys...])), :summarise, args; native)
        end
    end
    native && can_fuse(calls) || return table_query(esc(df), calls; native)
    last_mutate = findlast(c -> is_call(c, :mutate), calls)
    fused(input) = isnothing(last_mutate) ? native_query(input, block) : mutate_query(input, calls, last_mutate)
    first_nonfilter = findfirst(c -> !is_call(c, :filter), calls)
    try
        input = gensym(:input)
        groups = is_call(calls[first_nonfilter], :group_by)
        fast = fused(groups ? :(plain_table($input)) : input)
        guard = plan_bindings(calls; stable=!isnothing(last_mutate))
        return :(let $input = $(esc(df))
                     if $guard && ($groups || !($input isa GroupedDataFrame))
                         $fast
                     else
                         $(table_query(input, calls))
                     end
                 end)
    catch err
        err isa ArgumentError || rethrow()
        table_query(esc(df), calls)
    end
end

include("summary.jl")
include("dense_groups.jl")
