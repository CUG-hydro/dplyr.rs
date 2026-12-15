#!/usr/bin/env python3
"""Convert the two five-engine benchmark logs to the Figure 4 CSV on stdout."""
import argparse
import csv
import sys
from collections import defaultdict
from decimal import Decimal
from pathlib import Path


ENGINES = ("R dplyr", "TidierData.jl", "DataFramesMeta.jl", "TidyPolars", "TableAlgebra.jl")
METRICS = ("first", "warm", "rss_mib")


def timings(path, count=None, complete=True):
    rows = defaultdict(dict)
    with open(path, encoding="utf-8") as log:
        for line in log:
            if not line.startswith("|"):
                continue
            fields = [cell.strip() for cell in line.strip().strip("|").split("|")]
            if len(fields) != 5 or fields[1] in ("Engine", "实现", "---"):
                continue
            case, engine, *values = fields
            if engine not in ENGINES:
                raise ValueError(f"{path}: unknown engine {engine!r}; check the log version")
            assert engine not in rows[case], (path, case, engine)
            assert all(Decimal(value).is_finite() and Decimal(value) > 0 for value in values)
            rows[case][engine] = values
    assert count is None or len(rows) == count, path
    if complete:
        assert all(set(row) == set(ENGINES) for row in rows.values()), path
    return rows


def existing_rows(path):
    with open(path, newline="", encoding="utf-8") as stream:
        rows = {row["case"]: row for row in csv.DictReader(stream)}
    assert len(rows) == 16, path
    return {case: {name: [row[f"{name}_{metric}"] for metric in METRICS]
                   for name in ENGINES} for case, row in rows.items()}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("verbs")
    parser.add_argument("workflows")
    parser.add_argument("--existing", type=Path, help="CSV supplying engines absent from the input logs")
    args = parser.parse_args()
    rows = timings(args.verbs, None if args.existing else 11, complete=args.existing is None)
    rows |= timings(args.workflows, None if args.existing else 5, complete=args.existing is None)
    if args.existing:
        merged = existing_rows(args.existing)
        for case, row in rows.items():
            assert case in merged, case
            merged[case].update(row)
        rows = merged
    assert len(rows) == 16 and all(set(row) == set(ENGINES) for row in rows.values())
    writer = csv.writer(sys.stdout, lineterminator="\n")
    writer.writerow(["case", *(f"{engine}_{metric}" for metric in METRICS for engine in ENGINES)])
    for case, row in rows.items():
        writer.writerow([case, *(row[engine][i] for i in range(len(METRICS)) for engine in ENGINES)])
