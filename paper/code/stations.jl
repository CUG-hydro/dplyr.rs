using DataFrames, TableAlgebra, TidyPolars

obs = DataFrame(site=["A", "A", "A", "B", "B", "C", "C"],
                flow=[99.0, 100.0, missing, 80.0, 90.0, NaN, missing])

valid(x) = count(isfinite, skipmissing(x))
function hit_rate(x, limit)
    n = valid(x)
    n == 0 && return missing
    count(q -> isfinite(q) && q >= limit, skipmissing(x)) / n
end

function report(obs, level)
    @dplyr obs |> group_by(site) |>
        summarise(rows=n(), used=valid(flow), rate=hit_rate(flow, !!level))
end

result = report(obs, 100.0)
