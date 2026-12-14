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
for symbol in ("dj_run", "dj_run_v2", "dj_rank_strings", "dj_integer_sum", "dj_free_error"):
    getattr(lib, symbol)

for file in ("Project.toml", "Artifacts.toml", "README.md"):
    shutil.copy2(package / file, bundle)
for directory in ("src", "examples", "test"):
    shutil.copytree(package / directory, bundle / directory)
shutil.copy2(root / "LICENSE.md", bundle)
