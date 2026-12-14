"""Assemble a standalone Julia package without installing Julia on each runner."""

import ctypes
import shutil
import sys
from pathlib import Path

package = Path(__file__).resolve().parents[1]
root = package.parent
bundle = Path("dplyr-jl")
name = {
    "linux": "libdplyr_jl.so",
    "darwin": "libdplyr_jl.dylib",
    "win32": "dplyr_jl.dll",
}[sys.platform]
library = root / "target" / "julia" / name

(bundle / "deps").mkdir(parents=True)
path = shutil.copy2(library, bundle / "deps" / f"libdplyr_jl{library.suffix}")
lib = ctypes.CDLL(str(path.resolve()))
lib.dplyr_abi_version.restype = ctypes.c_uint32
abi = lib.dplyr_abi_version()
if abi != 3:
    raise RuntimeError(f"Expected dplyr ABI 3, got {abi}")
for symbol in ("dplyr_run", "dplyr_rank_strings", "dplyr_free_error"):
    getattr(lib, symbol)

for file in ("Project.toml", "Artifacts.toml", "README.md"):
    shutil.copy2(package / file, bundle)
shutil.copytree(package / "src", bundle / "src")
for file in ("compile.jl", "artifacts.jl"):
    shutil.copy2(package / "deps" / file, bundle / "deps" / file)
shutil.copy2(root / "LICENSE.md", bundle)
