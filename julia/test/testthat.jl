using Test, DataFrames, TableAlgebra

# Adapted from tidyverse/dplyr@819c99f; see tests/testthat/LICENSE.md.
@testset "dplyr/testthat" begin
    include("testthat/columns.jl")
    include("testthat/expressions.jl")
    include("testthat/groups.jl")
    include("testthat/order.jl")
    include("testthat/combine.jl")
end
