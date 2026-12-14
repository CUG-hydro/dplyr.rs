using Base.BinaryPlatforms: Platform
using Pkg.Artifacts: bind_artifact!
using SHA: sha256
using Tar

length(ARGS) == 2 || error("Usage: julia TidyPolars/deps/artifacts.jl TAG DIST")
tag, dist = ARGS
base = "https://github.com/CUG-hydro/dplyr.rs/releases/download/$tag"
manifest = tempname(dist)

for file in readdir(dist)
    endswith(file, ".tar.gz") || continue
    m = match(r"^dplyr-jl-(linux|macos|windows)-(x86_64|aarch64)\.tar\.gz$", file)
    isnothing(m) && error("Unexpected bundle: $file")
    os, arch = String.(m.captures)
    archive = joinpath(dist, file)
    tree = Base.SHA1(Tar.tree_hash(`gzip -dc $archive`))
    digest = bytes2hex(open(sha256, archive))
    bind_artifact!(manifest, "dplyr", tree; platform=Platform(arch, os), lazy=true,
                   download_info=[("$base/$file", digest)])
end

isfile(manifest) || error("No bundles found in $dist")
mv(manifest, joinpath(dist, "Artifacts.toml"); force=true)
