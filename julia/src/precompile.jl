import Statistics

# Cache the planner and executor independently of query names or arity.
@compile_workload begin
    precompile(findlast, (Function, Vector{Any}))
    # Cache keyword dispatch for the Julia-only planner, without any query.
    table_query(esc(:df), Any[]; native=false)
    table_query(:df, Any[]; native=false, post=false)
    # Cache the syntax check for reusing groups, without expanding a query or calling a UDF.
    reusable_groups(:(group_by(key)), Any[Expr(:kw, :out, :(f(x)))])
    macroexpand(@__MODULE__, :(@dplyr summarize(df; m = mean(a), s = sum(b, na_rm = true), n = n())))
    df = DataFrame(a=[1, 2], b=[3, 4])
    p = plan(:(summarise(m = mean(a), s = sum(b), n = n())))
    precompile(run_bound_post, (DataFrame, typeof(p), Bool))
    for T in (Int64, Float64, Bool, String, Date, DateTime)
        precompile(run_bound_post, (DataFrame, typeof(p), Bool, Tuple{Int, T}))
    end
    table_summary(df, p)
    run_plan(df, p, false)

    # Compile dictionary binding and handoff without loading the native library.
    for key in ("a", Date(2000), DateTime(2000), true)
        keys = DataFrame(k=[key])
        template = (inputs=[:k], steps=[Step(19)], outputs=[:k])
        data = bind_ranks(keys, template, Dict{Int,Any}(1 => key))
        precompile(length, (typeof(data.k),))
    end
end

@compile_workload begin
    df = DataFrame(label=["a", "b"], id=[1, 2], value=[1.0, 2.0],
                   score=Union{Missing,Float64}[1.0, missing])
    df[[2, 1], :]
    borrowable_columns(df)
    # A row filter returns an indexed view, not a DataFrame.
    rows = view(df, [2, 1], :)
    arrange_table(rows, ((:label, false),))
    # Filtered sorts dispatch on the view's element type, including count columns.
    for v in (df.id, df.value, df.score, UInt32[1, 2], [missing, "a"])
        arrange_values(v)
        arrange_values(view(v, [2, 1]))
    end
    @dplyr rows select(label, id, value)
    # Aliases use DataFrames' transformation path, specialized on arity and source types.
    select_table(rows, SelectionSpec[(false, :label, :name)], false)
    @dplyr rows select(name=label, id, value)
    order_expr(:table, :arrange, Any[:key])
    order_expr(:(view(table, :, :)), :arrange, Any[:key])
end

# Cache one column at a time, independent of names and the other sort keys.
precompile(arrange_table, (DataFrame, ArrangeSpecs))
precompile(arrange_table, (GroupedDataFrame{DataFrame}, ArrangeSpecs))
for T in (Bool, Int32, UInt32, Int, Float32, Float64, String, Symbol), K in (T, Union{Missing,T})
    R = Vector{UnitRange{Int}}
    precompile(arrange_builtin, (Vector{K},))
    precompile(arrange_column!, (Vector{Int}, R, R, Vector{K}, Bool, Bool))
end

for table in (DataFrame, GroupedDataFrame{DataFrame}), anchor in (Nothing, Vector{Symbol})
    precompile(relocate_table, (table, DataFrame, Vector{Symbol}, anchor, Bool))
end

# Compile the schema-independent entry points at package installation, not on the first query.
precompile(var"@dplyr", (LineNumberNode, Module, Expr))
precompile(var"@dplyr", (LineNumberNode, Module, Expr, Expr))
precompile(var"@dplyr", (LineNumberNode, Module, Expr, Symbol, Expr))
precompile(var"@dplyr", (LineNumberNode, Module, Symbol, Expr))
precompile(expression_mutation, (Symbol, Expr))
precompile(filter_condition, (Expr,))
for T in (Int64, Float64, UInt32)
    precompile(step_filter!, (BitVector, Vector{T}, Step))
    for op in comparisons, B in (Int64, Float64)
        F = LiteralFilter{typeof(getfield(Base, op)),B}
        precompile(apply_column_filter!, (BitVector, F, Vector{T}))
    end
end
precompile(unary_filter_parts, (Expr,))
precompile(filter_rows, (DataFrame, Vector{Symbol}, Vector{Mutation}))
precompile(borrowable_columns, (DataFrame,))
precompile(mutation_frame, (DataFrame, Bool, Nothing))
# Cache grouped table setup independently of the user's mutate expression.
precompile(mutation_frame, (GroupedDataFrame{DataFrame}, Bool, Symbol))
precompile(group_table, (DataFrame, DataFrame, Vector{Symbol}))
precompile(summarise_mutations, (DataFrame, Vector{Symbol}, Vector{Mutation}, Bool))
for K in (Int, String), A in (Int, Float64), B in (Int, Float64)
    precompile(join_filter_rows, (Vector{K}, Vector{K}, Vector{A}, Vector{B}))
end
# Cache independently dispatched column copies, not Base indexing.
for T in (Bool, Int32, UInt32, Int, Float32, Float64, String), K in (T, Union{Missing,T})
    precompile(gather_column, (Vector{K}, Vector{Int}))
    precompile(gather_column, (Vector{K}, Colon))
    precompile(bind_dense_column, (Type{K}, Vector{Int}, Vector{Union{Nothing,Vector}}))
    precompile(left_join_column, (Vector{K}, Vector{Int}))
    for Key in (Int, String)
        _, rows = left_join_rows(Key[], Key[], 1)
        precompile(left_join_column, (Vector{K}, typeof(rows)))
    end
end
precompile(row_mutation, (Symbol, Vector{Symbol}, Any, Module, Symbol))
precompile(table_query, (Symbol, Vector{Any}))
precompile(table_query, (Expr, Vector{Any}))
precompile(plain_table, (GroupedDataFrame{DataFrame},))
precompile(mutate_query, (Symbol, Vector{Any}, Int))
for run in (run_plan, run_julia)
    precompile(run, (DataFrame, Vector{Symbol}, Vector{Step}, Vector{Symbol}))
end
@compile_workload begin
    macroexpand(@__MODULE__, :(@dplyr df begin
        filter(x > 0)
        filter(x <= 10.5)
        group_by(k)
        summarise(rows = n(), s = sum(x), m = mean(x, na_rm = true),
                  lo = minimum(x), hi = maximum(x, na_rm = false))
    end))
    # Compile the native planner without loading a backend or executing the plan.
    expand_query(:df, :(begin
        group_by(k)
        summarise(rows = n())
    end); native=true)
    # Cache the transform machinery; a caller's own kernel is still compiled on first use.
    obs = DataFrame(a=["j", "k"], b=["x", "y"], i=[1, 2], v=[1., 2.])
    # Compile the Julia-only table verbs on a tiny frame, never on user data or user functions.
    @dplyr obs select(a, v)
    @dplyr obs select(label=a, v)
    @dplyr obs rename(value = v)
    # Duplicate keys also exercise the DataFrames fallback.
    @dplyr obs left_join(DataFrame(a=["k", "k"], label=[1, 2]); by=a)
    @dplyr obs inner_join(DataFrame(i=[2], label=[1]); by=i)
    @dplyr obs bind_rows(obs)
    @dplyr obs bind_rows(DataFrame(i=[3]))
    @dplyr obs count(a; wt=v, sort=true)
    @dplyr obs count(a, i; wt=i)
    @dplyr obs begin
        group_by(i)
        summarise(across(where(is_numeric), sum; names="{col}_total"))
    end
    @dplyr obs |> group_by(a) |> summarise(across(c(i, v), sum; names="{col}_total"))
    macroexpand(@__MODULE__, :(@dplyr df mutate(y = identity(v))))
    @dplyr obs mutate(y = max.(v, i))
    @dplyr obs mutate(y = abs.(v))
    @dplyr obs begin
        filter(v > 0)
        group_by(a, b)
        mutate(y = sum(v), z = abs.(y))
    end
    # Compile grouped handoff and key restoration without calling the native library.
    groupcols = [:a, :b]
    plans = mutate_tail(groupcols, [:(summarise(rows = n(), total = sum(v)))])
    precompile(_mutate!, (DataFrame, typeof(groupcols), Vector{Mutation}, typeof(plans)))
    restore_group_keys(obs, groupcols, DataFrame(id=[2, 1], rows=UInt32[1, 1], total=[2., 1.]), :id)
    for w in 0:7
        precompile(append_bytes!, (Vector{Int64}, Vector{String}, Val{w}))
        precompile(count_bounds, (Vector{String}, Int, Val{w}))
        precompile(append_count_codes!, (Vector{Int64}, Vector{String}, Int64, Int, Val{w}))
    end
    precompile(append_count_codes!, (Vector{Int64}, Vector{Int64}, Int64, Int, Val{0}))
    groups = groupby(obs, partition_keys(obs, groupcols, :id); sort=false)
    write_column!(obs, groups, Mutation(:v2, [:v], reverse, false), obs.v)
    write_column!(obs, groups, Mutation(:v3, [:v2], abs, true), obs.v2)
    # Cache DataFrames' two-result adapter for both numeric column types.
    grouped = groupby(obs, groupcols; sort=true)
    combine(grouped, Pair[[:i] => PairedReduction(:sum) => [:s, :m],
                          [:v] => PairedReduction(:maximum) => [:hi, :lo]]; threads=false)
    # DataFrames specializes grouping on key types and scalar adapters on column storage.
    for sorted in (true, nothing)
        groupby(obs, [:i, :a]; sort=sorted)
        groupby(obs, [:a, :i]; sort=sorted)
    end
    groupby(DataFrame(k=[1, typemax(Int64)]), [:k]; sort=true)
    counts = Mutation(:rows, Symbol[], nothing, false)
    total = Mutation(:total, [:x], AcrossReduction(:sum, true), false)
    for x in ([2, 3], [2, missing])
        data = DataFrame(k=["a", missing], x=x)
        summarise_mutations(data, [:k], Mutation[counts, total], false, false)
    end
    # Cache scalar collection independently of the grouping schema and query plan.
    for col in ([1, 2], [1, missing], [1., 2.], [1., missing])
        reduce_groups(col, [1, 2], [1:2], Step(16, 0, true))
    end
    # Exercise the result schema without calling Rust during package precompilation.
    DataFrame(AbstractVector[Int64[1], Float64[2], UInt32[1]], [:key, :value, :rows]; copycols=false)
    for T in (Int64, Float64, String)
        arrange_values(T === String ? ["a"] : [one(T)])
    end
    for v in (["b", "a"], [missing, "a"])
        df = DataFrame(site=v; copycols=false)
        groupby(df, [:site])
        df[!, :site] = group_key(df[!, :site])
    end
end

# Cache independent filter kernels and distinct-key handling for common column types.
@compile_workload begin
    df = DataFrame(units=[1, 2], score=Union{Missing,Float64}[missing, 2.0], weight=[1.0, Inf])
    @dplyr df filter(units > 0, !ismissing(score), isfinite(weight))
    @dplyr df filter(units == weight)
    for op in comparisons
        filter_condition(Expr(:call, op, :units, 1))
        _before_mutate(df, getfield(Base, op), :units, 1)
    end
    for values in ([1, 1], [1., 1.], ["a", "a"])
        df = DataFrame(value=values)
        @dplyr df distinct(value)
    end
end

# Cache dense allocations and copies for common promotions and nullable columns.
@compile_workload begin
    lhs = DataFrame(value=[1], score=Union{Missing,Int}[missing], count=[1], label=["a"], flag=[true])
    rhs = DataFrame(value=[1.5], score=[2.5], weight=[3.5])
    bind_rows(lhs, rhs; source=nothing)
end

# Cache the evaluator and common primitive signatures, not complete user queries.
@compile_workload begin
    ints, floats = [2, 3], [2.0, 3.0]
    for op in (+, -, *, /), lhs in (ints, floats), rhs in (ints, floats)
        broadcast(op, lhs, rhs)
        broadcast(op, lhs, first(rhs))
        broadcast(op, first(lhs), rhs)
    end
    for col in (ints, floats), op in (abs, abs2, sqrt)
        broadcast(op, col)
    end
    df = DataFrame(key=[1, 2], weight=floats, units=ints)
    groups = groupby(df, :key; sort=false)
    @dplyr df mutate(amount=abs2(weight / units))
    @dplyr groups mutate(norm=abs2(weight + prod(units)))
end

# Grouped expressions and DataFrames callbacks receive different kinds of column views.
@compile_workload begin
    types = (Int32, Int64, Float32, Float64)
    kernels = (minimum, maximum, sum, prod, statistics_mean, length)
    keys = [1, 2, 1, 2]
    for T in types
        col = T[1, 2, 3, 4]
        groups = groupby(DataFrame(k=keys, x=col), :k; sort=false)
        for f in kernels
            group_scalars(f, col, groups)
        end
        for f in (kernels..., Statistics.var, Statistics.std, Statistics.median)
            m = Mutation(:value, [:x], f, false)
            summarise_mutations(groups, [:k], Mutation[m], false, false)
        end
    end

    # Compile the two-column adapter once per storage pair, independently of the callback.
    delta = Mutation(:delta, [:x, :y], (x, y) -> sum(x) - sum(y), false)
    for T in types, S in types
        df = DataFrame(k=keys, x=T[1, 2, 3, 4], y=S[4, 3, 2, 1])
        summarise_mutations(groupby(df, :k), [:k], Mutation[delta], false, false)
    end
end
