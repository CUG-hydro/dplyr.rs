module TidyPolars

using Base.BinaryPlatforms: HostPlatform
using DataFrames: AbstractDataFrame, DataFrame, nrow
using Dates: Date, DateTime
using LazyArtifacts
using Libdl: dlext, dlopen, dlclose, dlsym, dlsym_e
using PrecompileTools: @compile_workload
import TableAlgebra
using TableAlgebra: GroupKey, Step, plain_string, rank_keys!, step_float, step_int, string_ranks

# Private ABI; field order and opcodes match native/src/lib.rs.
struct Input
    data::Ptr{Cvoid}
    valid::Ptr{UInt8}
    kind::UInt32
end

# Private ABI: Julia owns every string; Rust only borrows its bytes during this call.
struct KeySpan
    data::Ptr{UInt8}
    len::Csize_t
end

const ABI_VERSION = UInt32(3)
const runptr = Ref{Ptr{Cvoid}}(C_NULL)
const postptr = Ref{Ptr{Cvoid}}(C_NULL)
const freeptr = Ref{Ptr{Cvoid}}(C_NULL)
const rankptr = Ref{Ptr{Cvoid}}(C_NULL)

function __init__()
    path = get(ENV, "DPLYR_JL_LIBRARY") do
        name = "libdplyr_jl.$dlext"
        bundled = joinpath(@__DIR__, "..", "deps", name)
        isfile(bundled) && return bundled
        # Defer platform lookup: a local build may have no published artifact yet.
        root = @artifact_str("dplyr", HostPlatform())
        joinpath(root, "dplyr-jl", "deps", name)
    end
    isempty(path) && return  # DPLYR_JL_LIBRARY="" skips native loading for Julia-only use.
    lib = dlopen(path)
    try
        version = dlsym_e(lib, :dplyr_abi_version)
        version != C_NULL || error("missing dplyr_abi_version at $path; rebuild with julia julia/TidyPolars/deps/compile.jl")
        abi = ccall(version, UInt32, ())
        abi == ABI_VERSION || error("incompatible dplyr ABI at $path: expected $ABI_VERSION, got $abi")
        entry = dlsym(lib, :dplyr_run)
        free = dlsym(lib, :dplyr_free_error)
        rankptr[] = dlsym(lib, :dplyr_rank_strings)
        freeptr[] = free
        runptr[] = postptr[] = entry
    catch
        dlclose(lib)
        rethrow()
    end
    TableAlgebra.BACKEND[] = (run = run_native, ranks = native_string_ranks, post_ready = () -> postptr[] != C_NULL)
end

function numeric(v, ::Type{T}, roots, kind) where T
    valid = C_NULL
    if Missing <: eltype(v)
        values = Vector{T}(undef, length(v))
        flags = zeros(UInt8, cld(length(v), 8))
        for (i, x) in enumerate(v)
            bit = i - 1
            flags[(bit >> 3) + 1] |= UInt8(!ismissing(x)) << (bit & 7)
            values[i] = coalesce(x, zero(T))
        end
        push!(roots, flags)
        valid = pointer(flags)
    else
        values = v isa Vector{T} ? v : Vector{T}(v)
    end
    push!(roots, values)
    Input(pointer(values), valid, kind)
end

function native_string_ranks(v::Vector{String}, codes::Vector{Int64})
    length(codes) == length(v) || throw(DimensionMismatch("expected one rank per string"))
    entry = rankptr[]
    entry != C_NULL || error("native string ranking is unavailable; rebuild the dplyr library")
    reps = Vector{Int}(undef, length(v))
    count = GC.@preserve v begin
        spans = map(s -> KeySpan(pointer(s), ncodeunits(s)), v)
        ccall(entry, Csize_t, (Ptr{KeySpan}, Csize_t, Ptr{Int64}, Ptr{Csize_t}),
              spans, length(v), codes, reps)
    end
    count <= length(reps) || error("native string ranking failed")
    codes, v[resize!(reps, Int(count))]
end

function key_candidates(df, names, steps)
    nrow(df) >= 4096 || return nothing
    s = first(steps)
    # A positive finite Float64 `>` comparison is identical to the native R-style
    # filter (NaNs never pass). Leave other predicates and numeric types to Rust.
    s.op in (0, 6) || return nothing
    cutoff = s.op == 0 ? Float64(step_int(s)) : step_float(s)
    0 < cutoff < Inf && (s.op != 0 || cutoff == step_int(s)) || return nothing
    v = df[!, names[s.column+1]]
    v isa Vector{Float64} || return nothing
    any(step -> step.op == 12 && plain_string(df[!, names[step.column+1]]), steps) || return nothing
    keep = v .> cutoff
    count(keep) <= length(v) ÷ 2 ? findall(keep) : nothing
end

struct PackedKeys end

# Seven bytes plus the length fit in a positive Int64. Big-endian order with
# length as the tie-breaker matches string order, even with embedded NULs.
function pack_keys!(codes, v::Vector{String}, rows)
    @inbounds for i in rows
        s = v[i]
        w = ncodeunits(s)
        w <= 7 || return false
        code = w + 1  # Reserve zero for non-candidates.
        for j in 1:w
            code |= Int64(codeunit(s, j)) << (60 - 8j)
        end
        codes[i] = code
    end
    true
end

function unpack_key(code)
    w = (code & 15) - 1
    w >= 0 || error("unencoded string key")
    String(UInt8[(code >> (60 - 8j)) % UInt8 for j in 1:w])
end

restore_keys(levels, raw) = levels[raw]
restore_keys(::PackedKeys, raw) = unpack_key.(raw)

function native_keys(v, rows)
    if isnothing(rows)
        # Short UTF-8 keys go straight to Rust without hashing or sorting a dictionary.
        if v isa Vector{String} && length(v) >= 4096 && ncodeunits(first(v)) <= 7
            codes = Vector{Int64}(undef, length(v))
            pack_keys!(codes, v, eachindex(v)) && return codes, PackedKeys()
            return string_ranks(v, codes)  # Reuse the buffer if a later key is too long.
        end
        return string_ranks(v)
    end
    v isa GroupKey && return string_ranks(v)
    codes = zeros(Int64, length(v))  # Rows skipped before the native filter retain code zero.
    v isa Vector{String} && pack_keys!(codes, v, rows) && return codes, PackedKeys()
    rank_keys!(codes, v, rows)
end

function prepare(v, key_only, roots, candidates=nothing)
    T = Base.nonmissingtype(eltype(v))
    T === Int64 && return numeric(v, T, roots, 1), nothing
    T === Float64 && return numeric(v, T, roots, 2), nothing
    # Only grouping can use ordered ranks in place of the original values.
    key_only || throw(ArgumentError("unsupported column type $(eltype(v)) for native filtering or reduction"))
    codes, levels = native_keys(v, candidates)
    numeric(codes, Int64, roots, 1), levels
end

mutable struct Output
    columns::Vector{AbstractVector}
    levels::Vector{Any}
    error::Any
end

function unpack(::Type{T}, data, n, valid, offset, levels) where T
    raw = unsafe_wrap(Vector{T}, Ptr{T}(data), Int(n); own=false)
    !isnothing(levels) && return restore_keys(levels, raw)
    valid == C_NULL && return copy(raw)
    result = Vector{Union{Missing,T}}(undef, n)
    for i in eachindex(raw)
        bit = Int(offset) + i - 1
        byte = unsafe_load(valid, (bit >> 3) + 1)
        result[i] = isodd(byte >> (bit & 7)) ? raw[i] : missing
    end
    result
end

function receive(ctx, i, kind, data, n, valid, offset)::Cint
    out = unsafe_pointer_to_objref(ctx)::Output
    try
        T = kind == 1 ? Int64 : kind == 2 ? Float64 : UInt32
        out.columns[i+1] = unpack(T, data, n, valid, offset, out.levels[i+1])
        return 0
    catch err
        out.error = err  # Never unwind through Rust.
        return 1
    end
end

function run_native(df::AbstractDataFrame, names, steps, outputs)
    entry = last(steps).op >= 18 ? postptr[] : runptr[]
    entry == C_NULL && error("native execution disabled; use @dplyr julia_only=true or set DPLYR_JL_LIBRARY and restart Julia")

    inputs = Input[]
    roots = Any[]
    out = Output(Vector{AbstractVector}(undef, length(outputs)), Any[nothing for _ in outputs], nothing)
    candidates = key_candidates(df, names, steps)
    for (i, name) in enumerate(names)
        # Post-summary steps address output columns, not inputs.
        key_only = all(s -> s.op >= 18 || s.column != i-1 || s.op in (12, 13), steps)
        x, levels = prepare(df[!, name], key_only, roots, candidates)
        push!(inputs, x)
        if !isnothing(levels)
            out.levels[findfirst(==(name), outputs)] = levels
        end
    end
    callback = @cfunction(receive, Cint, (Ptr{Cvoid}, Csize_t, UInt32, Ptr{Cvoid}, Csize_t, Ptr{UInt8}, Csize_t))
    err = GC.@preserve roots out begin
        ccall(entry, Ptr{Cchar},
              (Ptr{Input}, Csize_t, Csize_t, Ptr{Step}, Csize_t, Ptr{Cvoid}, Ptr{Cvoid}),
              inputs, length(inputs), nrow(df), steps, length(steps), pointer_from_objref(out), callback)
    end
    if err != C_NULL
        try
            isnothing(out.error) || throw(out.error)
            message = unsafe_string(err)
            occursin("Int64 sum overflow", message) && throw(OverflowError(message))
            error(message)
        finally
            ccall(freeptr[], Cvoid, (Ptr{Cchar},), err)
        end
    end
    DataFrame(out.columns, outputs; copycols=false)
end

@compile_workload begin
    for T in (Int64, Float64, String)
        v = T === String ? ["a"] : [one(T)]
        prepare(v, true, Any[], nothing)
        prepare(Union{Missing,T}[v[1], missing], true, Any[], nothing)
    end
    for v in (["b", "a"], [missing, "a"])
        prepare(v, true, Any[])
        prepare(v, true, Any[], [2])
        prepare(GroupKey(string_ranks(v)...), true, Any[])
    end
    precompile(native_string_ranks, (Vector{String}, Vector{Int64}))
    precompile(run_native, (DataFrame, Vector{Symbol}, Vector{Step}, Vector{Symbol}))
    # Compile the dynamically dispatched output copies without loading Rust or saving any pointers.
    for T in (Int64, Float64, UInt32)
        precompile(unpack, (Type{T}, Ptr{Cvoid}, Csize_t, Ptr{UInt8}, Csize_t, Nothing))
    end
    for L in (Vector{String}, Vector{Union{Missing,String}}, Vector{Date}, Vector{DateTime}, Vector{Bool}, PackedKeys)
        precompile(unpack, (Type{Int64}, Ptr{Cvoid}, Csize_t, Ptr{UInt8}, Csize_t, L))
    end
end

end
