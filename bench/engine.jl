engine, workload, mode, path, reps = ARGS
const pure = engine == "pure"
if pure
    ENV["DPLYR_JL_LIBRARY"] = ""
    engine = "dplyr"  # Use the exact same query definitions.
end
if engine == "dplyr"
    using TableAlgebra, Libdl
    pure || using TidyPolars
    @assert any(contains("libdplyr_jl"), dllist()) == !pure
elseif engine == "meta"
    using DataFramesMeta
else
    @assert engine == "tidier"
    using TidierData
end

# Some workflows contain two macros. Enable Julia-only execution for both.
function query_source(code)
    pure || return code
    @assert occursin("@dplyr ", code)
    replace(code, "@dplyr " => "@dplyr julia_only=true ")
end
