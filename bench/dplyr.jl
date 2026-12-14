using DataFrames, TableAlgebra

numeric_query = """@dplyr d |>
    filter(Q > 15) |>
    group_by(site) |>
    summarise(Q_mean = mean(Q), count = n())"""

key_query = """@dplyr d |>
    group_by(site) |>
    summarise(rows = n(), total = sum(value))"""

include("driver.jl")
