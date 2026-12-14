#!/usr/bin/env python3
"""Convert the two five-engine benchmark logs to the Figure 4 CSV on stdout."""
import argparse
import csv
import sys
from collections import defaultdict
from decimal import Decimal


ENGINES = {
    "r": "R dplyr",
    "tidier": "TidierData.jl",
    "meta": "DataFramesMeta.jl",
    "dplyr": "TableAlgebra.jl",
    "pure": "TableAlgebra.jl (pure)",
}
METRICS = ("first", "warm", "rss_mib")


def timings(path, count):
    rows = defaultdict(dict)
    with open(path, encoding="utf-8") as log:
        for line in log:
            if not line.startswith("|"):
                continue
            fields = [cell.strip() for cell in line.strip().strip("|").split("|")]
            if len(fields) != 5 or fields[1] not in (*ENGINES.values(), "dplyr.jl", "dplyr.jl (pure)"):
                continue
            case, engine, *values = fields
            engine = {"dplyr.jl": "TableAlgebra.jl", "dplyr.jl (pure)": "TableAlgebra.jl (pure)"}.get(engine, engine)
            assert engine not in rows[case], (path, case, engine)
            assert all(Decimal(value).is_finite() and Decimal(value) > 0 for value in values)
            rows[case][engine] = values
    assert len(rows) == count and all(set(row) == set(ENGINES.values()) for row in rows.values()), path
    return rows


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("verbs")
    parser.add_argument("workflows")
    args = parser.parse_args()
    rows = timings(args.verbs, 11) | timings(args.workflows, 5)
    assert len(rows) == 16
    writer = csv.writer(sys.stdout, lineterminator="\n")
    writer.writerow(["case", *(f"{engine}_{metric}" for metric in METRICS for engine in ENGINES)])
    for case, row in rows.items():
        writer.writerow([case, *(row[engine][i] for i in range(len(METRICS)) for engine in ENGINES.values())])
