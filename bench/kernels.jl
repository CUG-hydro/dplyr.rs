# One fresh process per query. Loading, input construction and validation are not timed.
using DataFrames, TableAlgebra, Statistics

count_rows(d) = @dplyr d summarise(rows = n())
total(d) = @dplyr d summarise(value = sum(Q, na_rm = true))
average(d) = @dplyr d summarise(value = mean(Q, na_rm = true))
smallest(d) = @dplyr d summarise(value = minimum(Q, na_rm = true))
largest(d) = @dplyr d summarise(value = maximum(Q, na_rm = true))
grouped(d) = @dplyr d |>
    filter(Q > 15) |>
    group_by(site) |>
    summarise(rows = n(), total = sum(Q), avg = mean(Q), lo = minimum(Q), hi = maximum(Q))

function measure(f, d, reps)
    # Dispatch after starting the clock so the first measurement includes first-use JIT.
    start = time_ns()
    out = Base.invokelatest(f, d)
    first_ms = (time_ns() - start) / 1e6
    warm_ms = [(@elapsed Base.invokelatest(f, d)) * 1000 for _ in 1:reps]
    out, first_ms, median(warm_ms)
end

function check(f, out, d)
    if f === grouped
        ref = combine(groupby(d[d.Q .> 15, :], :site; sort=true), nrow => :rows,
                      :Q => sum => :total, :Q => mean => :avg,
                      :Q => minimum => :lo, :Q => maximum => :hi)
        @assert isequal(out, ref)
    elseif f === count_rows
        @assert only(out.rows) == nrow(d)
    else
        reduce = f === total ? sum : f === average ? mean : f === smallest ? minimum : maximum
        @assert only(out.value) ≈ reduce(filter(!isnan, d.Q))
    end
end

let
    queries = (; n=count_rows, sum=total, mean=average, minimum=smallest, maximum=largest, grouped)
    f = queries[Symbol(only(ARGS))]
    i = 0:999_999
    d = DataFrame(site=(i .÷ 8) .% 200, Q=[j % 17 == 0 ? NaN : (13j % 701) / 4 for j in i]; copycols=false)
    out, first_ms, warm_ms = measure(f, d, 9)
    check(f, out, d)
    println(only(ARGS), '\t', round(first_ms; digits=2), '\t', round(warm_ms; digits=2))
end
