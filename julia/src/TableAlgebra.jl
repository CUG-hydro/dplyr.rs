module TableAlgebra

using Base.BinaryPlatforms: HostPlatform
using DataFrames: AbstractDataFrame, DataFrame, Not, groupby, groupindices, nrow, select!, transform!
using Dates: Date, DateTime
using LazyArtifacts
using Libdl: dlext, dlopen, dlclose, dlsym, dlsym_e
using PrecompileTools: @compile_workload

export @dplyr, group_key

# Private ABI; field order and opcodes match native/src/lib.rs.
struct Input
    data::Ptr{Cvoid}
    valid::Ptr{UInt8}
    kind::UInt32
end

struct Step
    op::UInt32
    column::UInt32
    value::UInt64

    Step(op::Integer, column::Integer=0, value::UInt64=UInt64(0)) = new(op, column, value)
end

Step(op::Integer, column::Integer, value::Union{Signed,Bool}) = Step(op, column, reinterpret(UInt64, Int64(value)))
Step(op::Integer, column::Integer, value::Float64) = Step(op, column, reinterpret(UInt64, value))

step_int(s::Step) = reinterpret(Int64, s.value)
step_float(s::Step) = reinterpret(Float64, s.value)


include("plan.jl")
include("expressions.jl")
include("helpers.jl")
include("mutate.jl")
include("grouped_mutate.jl")
include("table.jl")
include("grouped_expression.jl")
include("select.jl")
include("across.jl")
include("count.jl")
include("order.jl")
include("distinct.jl")
include("combine.jl")
include("slice.jl")
include("pivot.jl")
include("rows_columns.jl")
include("text_columns.jl")
include("inspect.jl")
include("nest.jl")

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
        version != C_NULL || error("missing dplyr_abi_version at $path; rebuild with julia julia/deps/compile.jl")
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

# Private ABI: Julia owns every string; Rust only borrows its bytes during this call.
struct KeySpan
    data::Ptr{UInt8}
    len::Csize_t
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

# Return lexical ranks so the native group order matches Julia's.
function string_ranks(v::AbstractVector{T}, codes=Vector{Int64}(undef, length(v))) where T
    if issorted(v)
        levels = T[]
        for (i, s) in enumerate(v)
            (isempty(levels) || !isequal(s, last(levels))) && push!(levels, s)
            codes[i] = length(levels)
        end
        return codes, levels
    end

    runs = has_key_runs(v)
    if v isa Vector{String} && length(v) >= 16384 && !runs && rankptr[] != C_NULL
        return native_string_ranks(v, codes)
    end
    rank_keys!(codes, v, eachindex(v), nothing, runs; pack_levels=T === String)
end

# Sample adjacent pairs across the column to keep random keys on the hash-only path.
function has_key_runs(v)
    stride = length(v) ÷ 8
    stride >= 8 || return false
    start = firstindex(v)
    repeats = 0
    for i in start:stride:(start + 7stride)
        repeats += v[i] === v[i + 1]
    end
    repeats >= 4
end

# Hash keys before sorting the distinct levels; then remap integers only.
function rank_keys!(codes, v::AbstractVector{T}, rows, maxlevels=nothing, reuse_runs=false; pack_levels=false) where T
    ids = Dict{T,Int64}()
    prev, id = nothing, 0
    for i in rows
        s = v[i]
        if !reuse_runs || id == 0 || s !== prev
            id = get!(ids, s, length(ids) + 1)
            !isnothing(maxlevels) && length(ids) > maxlevels && return nothing
            prev = s
        end
        codes[i] = id
    end
    rank = Vector{Int64}(undef, length(ids))
    levels = pack_levels ? packed_levels!(rank, ids) : nothing
    if isnothing(levels)
        levels = sort!(collect(keys(ids)))
        for (i, s) in enumerate(levels)
            rank[ids[s]] = i
        end
    end
    for i in rows
        codes[i] = rank[codes[i]]
    end
    codes, levels
end

# Sort the distinct keys as integers, carrying their IDs to avoid a second hash lookup.
function packed_levels!(rank, ids::Dict{String,Int64})
    n = length(ids)
    id_mask = 0x0fffffff
    1024 <= n <= id_mask && all(s -> ncodeunits(s) <= 12, keys(ids)) || return nothing

    levels = Vector{String}(undef, n)
    order = Vector{UInt128}(undef, n)
    @inbounds for (s, id) in ids
        levels[id] = s
        w = ncodeunits(s)
        # 12 big-endian bytes, then length (distinguishes trailing NULs), then ID.
        key = (UInt128(w) << 28) | UInt128(id)
        for j in 1:w
            key |= UInt128(codeunit(s, j)) << (128 - 8j)
        end
        order[id] = key
    end
    sort!(order)
    sorted = similar(levels)
    @inbounds for (i, key) in enumerate(order)
        id = Int(key & id_mask)
        rank[id] = i
        sorted[i] = levels[id]
    end
    sorted
end

struct GroupKey{T} <: AbstractVector{T}
    codes::Vector{Int64}
    levels::Vector{T}
end

Base.size(v::GroupKey) = size(v.codes)
Base.IndexStyle(::Type{<:GroupKey}) = IndexLinear()
Base.getindex(v::GroupKey, i::Int) = v.levels[v.codes[i]]
string_ranks(v::GroupKey) = v.codes, v.levels

"""
    group_key(v)

Encode a string column once for repeated `@dplyr` groupings. The returned
read-only vector is independent of subsequent changes to `v`. Store it in
an existing DataFrame with `df[!, :site] = group_key(df[!, :site])`.
"""
group_key(v::Union{AbstractVector{String},AbstractVector{Union{String,Missing}}}) =
    GroupKey(string_ranks(v)...)

plain_string(v) = Base.nonmissingtype(eltype(v)) === String && !(v isa GroupKey)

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

include("precompile.jl")

end
