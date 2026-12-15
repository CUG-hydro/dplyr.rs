#!/usr/bin/env python3
"""Compare real-data workflows, excluding package and data loading."""
import argparse
import csv
import math
import random
import shutil
import subprocess
import tempfile
from pathlib import Path
from statistics import median

from run import ENV, HERE, JULIA, once, output

EXAMPLES = {
    "species": "starwars",
    "hurricanes": "storms",
    "annual_peaks": "storms",
    "strong_winds": "storms",
}
HOLDOUT = ("flight_delays", "flight_peaks")
TEXT = {"carrier", "origin", "species", "name", "sex"}


def result(cmd, path):
    header, *rows = csv.reader(output(cmd, "verify", path).splitlines(), delimiter="\t")

    def cell(name, value):
        if value in ("missing", "NA"):
            return None
        return value if name in TEXT else float(value)

    assert all(len(row) == len(header) for row in rows), header
    return header, [tuple(map(cell, header, row)) for row in rows]


def measure(workload, path, reps, label=None, baseline=None, *, warm_reps=41,
            dataframes_meta=False, selected=None):
    label = label or workload
    r = ["Rscript", "--vanilla", HERE / "workflows.R", workload]
    julia = [*JULIA, HERE / "workflows.jl"]
    standard = [
        ("R dplyr", r),
        ("TidierData.jl", [*julia, "tidier", workload]),
        ("TableAlgebra.jl", [*julia, "dplyr", workload]),
    ]
    if workload in EXAMPLES or workload == "huber":
        standard.append(("TableAlgebra.jl (pure)", [*julia, "pure", workload]))
    if dataframes_meta:
        standard.append(("DataFramesMeta.jl", [*julia, "meta", workload]))
    baseline_entry = None
    if baseline:
        baseline_entry = ("TableAlgebra.jl (baseline)",
                          [*JULIA, f"--project={baseline}", HERE / "workflows.jl", "dplyr", workload])
    header, expected = result(r, path)
    standard_names = {name for name, _ in standard}
    for name, cmd in [*standard[1:], *([baseline_entry] if baseline_entry else [])]:
        if name in standard_names and selected is not None and name not in selected:
            continue
        got_header, got = result(cmd, path)
        assert got_header == header and len(got) == len(expected), (workload, name, got_header)
        for a, b in zip(got, expected):
            assert len(a) == len(b) and all(
                x == y or (isinstance(x, float) and isinstance(y, float) and math.isclose(x, y, rel_tol=1e-13))
                for x, y in zip(a, b)
            ), (workload, name, a, b)
    print(f"{label}: {len(expected)} rows; values and order match.", flush=True)
    entries = [entry for entry in standard if selected is None or entry[0] in selected]
    if not entries:
        raise SystemExit(f"{workload}: no selected engine available")
    if baseline_entry:
        entries.append(baseline_entry)
    names, commands = zip(*entries)
    if not reps:
        return
    results = [[] for _ in commands]
    for rep in range(reps):
        for i in range(len(commands)):
            j = (i + rep) % len(commands)
            results[j].append(once(commands[j], path))
    for name, cmd, results_for_engine in zip(names, commands, results):
        _, first, rss = zip(*results_for_engine)
        warm = output(cmd, "warm", path, warm_reps).splitlines()
        assert len(warm) == warm_reps
        print(f"| {label} | {name} | {median(first):.3f} | "
              f"{1000 * median(map(float, warm)):.3f} | {median(rss):.1f} |", flush=True)


def scale_flights(source, destination, copies):
    with source.open("rb") as inp, destination.open("wb") as out:
        out.write(inp.readline())
        start = inp.tell()
        for _ in range(copies):
            inp.seek(start)
            shutil.copyfileobj(inp, out)


def write_sales(path):
    rng = random.Random(2026)
    with path.open("w", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow(("store", "temperature", "sales"))
        for store in range(1, 1001):
            slope = rng.uniform(1, 5)
            for day in range(365):
                temperature = 23 + 9 * math.sin(math.tau * day / 365) + rng.gauss(0, 3)
                sales = 160 + slope * (temperature - 23) + rng.gauss(0, 5)
                if rng.random() < 0.05:
                    sales += rng.choice((-45, 60))
                writer.writerow((store, f"{temperature:.2f}", f"{sales:.2f}"))


def write_demand(path):
    rng = random.Random(2026)
    daily_factors = [1.2 if day % 7 >= 5 else 1.0 for day in range(90)]
    with path.open("wb") as stream:
        for _ in range(120):
            baseline = rng.randint(7, 25)
            demand = bytearray()
            for _ in range(256):
                level = baseline * rng.uniform(0.75, 1.30)
                noise = math.sqrt(level)
                demand.extend(max(0, round(rng.gauss(level * factor, noise)))
                              for factor in daily_factors)
            stream.write(demand)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--case", choices=("all", "flights", "mutate", "examples", *EXAMPLES,
                                           "holdout", *HOLDOUT, "pbc", "huber", "inventory"),
                        default="all")
    parser.add_argument("--reps", type=int, default=7)
    parser.add_argument("--flight-copies", type=int, nargs="+", default=[1])
    parser.add_argument("--fixtures", type=Path, help="directory containing the selected datasets as CSV")
    parser.add_argument("--baseline-project", type=Path, help="also compare a previous Julia package environment")
    parser.add_argument("--verify-only", action="store_true")
    parser.add_argument("--dataframes-meta", action="store_true", help="add DataFramesMeta.jl for the five figure cases")
    parser.add_argument("--engine", action="append", choices=("r", "tidier", "meta", "dplyr", "pure"),
                        help="engine to measure; repeat to select several (default: all)")
    args = parser.parse_args()
    if args.dataframes_meta and args.case not in ("examples", *EXAMPLES, "huber"):
        parser.error("--dataframes-meta requires --case examples, huber, or one of the four example names")
    if args.engine and "meta" in args.engine and not args.dataframes_meta:
        parser.error("--engine meta requires --dataframes-meta")
    if min(args.reps, *args.flight_copies) < 1:
        parser.error("reps and copy counts must be positive")
    if args.baseline_project and not (args.baseline_project / "Project.toml").is_file():
        parser.error("baseline project must contain Project.toml")
    selected = None
    if args.engine:
        selected = { {"r": "R dplyr", "tidier": "TidierData.jl", "meta": "DataFramesMeta.jl",
                      "dplyr": "TableAlgebra.jl", "pure": "TableAlgebra.jl (pure)"}[code]
                     for code in args.engine }
    reps = 0 if args.verify_only else args.reps
    with tempfile.TemporaryDirectory() as temp:
        scratch = Path(temp)
        fixtures = args.fixtures or scratch
        if args.fixtures is None and args.case == "huber":
            write_sales(fixtures / "sales.csv")
        elif args.fixtures is None and args.case == "inventory":
            write_demand(fixtures / "demand.bin")
        elif args.fixtures is None:
            if args.case == "pbc":
                mode = "prepare_pbc"
            else:
                mode = "prepare_examples" if args.case in ("examples", *EXAMPLES) else "prepare"
            subprocess.run(["Rscript", "--vanilla", HERE / "workflows.R", mode, fixtures],
                           check=True, env=ENV)
        if reps:
            print("| 数据 | 实现 | 首次执行（ms） | 稳定执行（ms） | 进程峰值 RSS（MiB） |", flush=True)
        if args.case == "huber":
            measure("huber", fixtures / "sales.csv", reps, baseline=args.baseline_project,
                    dataframes_meta=args.dataframes_meta, selected=selected)
        if args.case == "inventory":
            measure("inventory", fixtures / "demand.bin", reps,
                    baseline=args.baseline_project, warm_reps=15, selected=selected)
        if args.case == "pbc":
            measure("pbc", fixtures, reps, baseline=args.baseline_project, selected=selected)
        if args.case == "all":
            measure("airquality", fixtures / "airquality.csv", reps, baseline=args.baseline_project,
                    selected=selected)
        flights = fixtures / "flights.csv"
        for case, dataset in EXAMPLES.items():
            if args.case in ("all", "examples", case):
                measure(case, fixtures / f"{dataset}.csv", reps, baseline=args.baseline_project,
                        dataframes_meta=args.dataframes_meta, selected=selected)
        if args.case in ("all", "flights"):
            for copies in args.flight_copies:
                path = flights
                if copies != 1:
                    path = scratch / f"flights-{copies}.csv"
                    scale_flights(flights, path, copies)
                measure("flights", path, reps, f"flights ×{copies}", args.baseline_project,
                        selected=selected)
        if args.case == "mutate":
            measure("mutate", flights, reps, baseline=args.baseline_project, selected=selected)
        for case in HOLDOUT:
            if args.case in ("holdout", case):
                measure(case, flights, reps, baseline=args.baseline_project, selected=selected)
