"""Run from the repository root: python3 -B paper/code/session.py > session.csv"""

import csv
import os
import random
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
ENGINES = ("r", "tidier", "dplyr", "no_workload")


def fixture(path):
    rng = random.Random(7361)
    data = [
        (s, y, rng.randrange(1000))
        for s in range(120)
        for y in range(2010, 2020)
        for _ in range(20)
    ]
    rng.shuffle(data)
    with path.open("w", newline="") as out:
        csv.writer(out, lineterminator="\n").writerows(data)
    return data


def reference(data, width, cutoff):
    groups = {}
    for row in data:
        groups.setdefault(row[:width], []).append(row[-1])
    columns = ["site", "year"][:width] + ["peak", "low"]
    rows = [(*k, max(v), min(v)) for k, v in sorted(groups.items()) if max(v) >= cutoff]
    return columns, rows


def without_workload(tmp):
    # Preserve Julia's package cache and all dependency versions. Only the explicit
    # precompile workload is omitted, in a private path matching the manifest.
    project = tmp / "bench"
    project.mkdir()
    for name in ("Project.toml", "Manifest.toml"):
        shutil.copy(ROOT / "bench" / name, project)
    package = tmp / "julia"
    shutil.copytree(ROOT / "julia/src", package / "src")
    shutil.copy(ROOT / "julia/Project.toml", package)
    (package / "src/precompile.jl").write_text("")
    native = tmp / "TidyPolars"
    shutil.copytree(ROOT / "TidyPolars/src", native / "src")
    for name in ("Project.toml", "Artifacts.toml"):
        shutil.copy(ROOT / "TidyPolars" / name, native)
    return project


def run(engine, tmp, control, expected, env):
    source = tmp / "flow.csv"
    if engine == "r":
        cmd = ["Rscript", "--vanilla", HERE / "session.R", source, tmp]
    else:
        project = control if engine == "no_workload" else ROOT / "bench"
        cmd = [
            "julia", "--startup-file=no", "--threads=1", f"--project={project}",
            HERE / "session.jl", engine, source, tmp,
        ]
    times = list(map(float, subprocess.check_output(cmd, env=env, text=True).splitlines()))
    if len(times) != len(expected):
        raise ValueError(f"{engine}: unexpected timing count")
    for i, (names, rows) in enumerate(expected, 1):
        path = tmp / f"{i}.csv"
        with path.open() as stream:
            reader = csv.reader(stream)
            if next(reader) != names or [tuple(map(float, r)) for r in reader] != rows:
                raise ValueError(f"{engine}: query {i} differs from reference")
        path.unlink()
    return times


def main(tmp):
    library, = (ROOT / "TidyPolars/deps").glob("libdplyr_jl.*")
    env = dict(
        os.environ, POLARS_MAX_THREADS="1", OPENBLAS_NUM_THREADS="1",
        OMP_NUM_THREADS="1", JULIA_NUM_THREADS="1", DPLYR_JL_LIBRARY=str(library),
    )
    data = fixture(tmp / "flow.csv")
    expected = [reference(data, w, c) for w, c in ((1, 950), (1, 990), (2, 990), (2, 950))]
    control = without_workload(tmp)
    for engine in ENGINES:
        run(engine, tmp, control, expected, env)  # verify before sampling
    writer = csv.writer(sys.stdout, lineterminator="\n")
    writer.writerow(["round", "position", "engine", "q1_ms", "q2_ms", "q3_ms", "q4_ms"])
    for i in range(8):
        start = i % len(ENGINES)
        for j, engine in enumerate(ENGINES[start:] + ENGINES[:start]):
            writer.writerow([i + 1, j + 1, engine, *run(engine, tmp, control, expected, env)])


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        main(Path(directory))
