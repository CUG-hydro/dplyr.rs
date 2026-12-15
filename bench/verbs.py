#!/usr/bin/env python3
"""Compare dplyr verbs across R and Julia on a shared, seeded fixture."""
import argparse
import csv
import tempfile
from decimal import Decimal
from pathlib import Path
from random import Random
from statistics import median

from run import HERE, JULIA, once, output

FIGURE_CASES = ("mutate", "across", "select", "summarize", "rename", "arrange", "relocate",
                "count", "group_by", "left_join", "bind_rows")
CASES = (*FIGURE_CASES, "mutate_nested", "mutate_grouped", "mutate_mixed", "bind_union",
         "summarize_multi", "arrange_mixed", "relocate_after")
ENGINES = {
    "R dplyr": ["Rscript", "--vanilla", HERE / "verbs.R"],
    "TidierData.jl": [*JULIA, HERE / "verbs.jl", "tidier"],
    "TableAlgebra.jl": [*JULIA, HERE / "verbs.jl", "dplyr"],
    "TableAlgebra.jl (pure)": [*JULIA, HERE / "verbs.jl", "pure"],
}
ENGINE_CODES = {
    "r": "R dplyr",
    "tidier": "TidierData.jl",
    "meta": "DataFramesMeta.jl",
    "dplyr": "TableAlgebra.jl",
    "pure": "TableAlgebra.jl (pure)",
}


def fixture(path, rows):
    rng = Random(19)
    with path.open("w", newline="") as f:
        writer = csv.writer(f, lineterminator="\n")
        writer.writerow(("site", "batch", "x", "y", "w"))
        for _ in range(rows):
            writer.writerow((f"s{rng.randrange(37):02d}", rng.randrange(3),
                             rng.randrange(-50, 51), rng.randrange(101), rng.randrange(10)))


def table(lines):
    header, *rows = csv.reader(lines.splitlines(), delimiter="\t")
    text_columns = {"site", "station", ".rows"}
    flags = [name in text_columns for name in header]
    assert all(len(row) == len(header) for row in rows), header
    def number(value):
        return None if value in ("NA", "missing") else Decimal(value)

    return header, [tuple(value if text else number(value)
                          for text, value in zip(flags, row)) for row in rows]


def result(cmd, path, case):
    data, sep, groups = output(cmd, "verify", path).rstrip("\n").partition("\n\n")
    header, rows = table(data)
    assert bool(sep) == (case == "group_by"), (case, "unexpected grouping state")
    if not sep:
        return header, rows, None
    keys, membership = table(groups)
    assert keys == ["site", "batch", ".rows"], (case, keys)
    return header, rows, membership


def measure(case, path, args, engines):
    commands = [[*cmd, case] for cmd in engines.values()]
    expected = result([*ENGINES["R dplyr"], case], path, case)
    for name, cmd in zip(engines, commands):
        if name == "R dplyr":
            continue
        got = result(cmd, path, case)
        assert got == expected, (case, name, "output or grouping differs from R dplyr")
    print(f"{case}: all {len(engines)} results match.", flush=True)
    if args.verify_only:
        return

    samples = [[] for _ in commands]
    for rep in range(args.reps):
        for i in range(len(commands)):
            j = (rep + i) % len(commands)
            samples[j].append(once(commands[j], path))
    for name, cmd, runs in zip(engines, commands, samples):
        _, cold, rss = zip(*runs)
        warm = list(map(float, output(cmd, "warm", path, args.warm_reps).splitlines()))
        assert len(warm) == args.warm_reps
        print(f"| {case} | {name} | {median(cold):.3f} | "
              f"{1000 * median(warm):.3f} | {median(rss):.1f} |", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(
        description=__doc__,
        epilog="TidierData timings include sorting across and count results by their keys, "
               "ordering groups by their keys, and sorting left_join output by input row number.",
    )
    parser.add_argument("--case", choices=("all", *CASES), default="all")
    parser.add_argument("--rows", type=int, default=100_000)
    parser.add_argument("--reps", type=int, default=7, help="fresh processes per engine and case")
    parser.add_argument("--warm-reps", type=int, default=41, help="calls after one untimed warmup")
    parser.add_argument("--verify-only", action="store_true")
    parser.add_argument("--dataframes-meta", action="store_true", help="add DataFramesMeta.jl for the 11 figure cases")
    parser.add_argument("--engine", action="append", choices=ENGINE_CODES,
                        help="engine to measure; repeat to select several (default: all)")
    args = parser.parse_args()
    if min(args.rows, args.reps, args.warm_reps) < 1:
        parser.error("rows and rep counts must be positive")
    cases = FIGURE_CASES if args.dataframes_meta else CASES
    if args.case != "all" and args.case not in cases:
        parser.error("--dataframes-meta is only supported for the 11 figure cases")
    with tempfile.TemporaryDirectory() as temp:
        path = Path(temp) / "verbs.csv"
        fixture(path, args.rows)
        if not args.verify_only:
            print(f"{args.rows:,} rows; median of {args.reps} cold "
                  f"and {args.warm_reps} warm samples.")
            print("| Case | Engine | First execution (ms) | Warm (ms) | Peak cold RSS (MiB) |",
                  "| --- | --- | ---: | ---: | ---: |", sep="\n", flush=True)
        engines = ENGINES.copy()
        if args.dataframes_meta:
            engines["DataFramesMeta.jl"] = [*JULIA, HERE / "verbs.jl", "meta"]
        if args.engine:
            selected = {ENGINE_CODES[code] for code in args.engine}
            if "DataFramesMeta.jl" in selected and not args.dataframes_meta:
                parser.error("--engine meta requires --dataframes-meta")
            engines = {name: cmd for name, cmd in engines.items() if name in selected}
        for case in cases if args.case == "all" else (args.case,):
            measure(case, path, args, engines)
