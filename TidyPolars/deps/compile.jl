using Libdl: dlext

root = normpath(joinpath(@__DIR__, "..", ".."))
target = abspath(get(ENV, "CARGO_TARGET_DIR", joinpath(root, "target")))
run(`cargo build --manifest-path $(joinpath(root, "Cargo.toml")) --target-dir $target --profile julia -p dplyr-jl`)
name = (Sys.iswindows() ? "" : "lib") * "dplyr_jl.$dlext"
cp(joinpath(target, "julia", name), joinpath(@__DIR__, "libdplyr_jl.$dlext"); force=true)
