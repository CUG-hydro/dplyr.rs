engine, workload, mode, path, reps = ARGS
const pure = engine == "TableAlgebra.jl"
if pure
    ENV["DPLYR_JL_LIBRARY"] = ""
    engine = "TidyPolars"  # Use the exact same query definitions.
end
if engine == "TidyPolars"
    using TableAlgebra, Libdl
    pure || using TidyPolars
    @assert any(contains("libdplyr_jl"), dllist()) == !pure
elseif engine == "DataFramesMeta.jl"
    using DataFramesMeta
else
    @assert engine == "TidierData.jl"
    using TidierData
end

# Some workflows contain two macros. Enable Julia-only execution for both.
function query_source(code)
    pure || return code
    @assert occursin("@dplyr ", code)
    replace(code, "@dplyr " => "@dplyr julia_only=true ")
end
