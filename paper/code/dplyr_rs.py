"""Measure the standalone Rust queries for the optional paper figures."""
import argparse
import csv
import gzip
import math
import subprocess
import sys
import tempfile
from pathlib import Path
from statistics import median

PAPER = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PAPER.parent / 'bench'))
import verbs
import workflows
from run import ENV, HERE, JULIA, once, output


def verify(case, cmd, path):
    if case in verbs.FIGURE_CASES:
        expected = verbs.result([*verbs.ENGINES['R dplyr'], case], path, case)
        assert verbs.result(cmd, path, case) == expected, case
        return
    r = ['Rscript', '--vanilla', HERE / 'workflows.R', case]
    names, expected = workflows.result(r, path)
    columns, rows = workflows.result(cmd, path)
    assert columns == names and len(rows) == len(expected), case
    for row, ref in zip(rows, expected):
        assert all(a == b or (isinstance(a, float) and isinstance(b, float)
                              and math.isclose(a, b, rel_tol=1e-13))
                   for a, b in zip(row, ref)), (case, row, ref)


def singles(binary, tmp):
    verbs.fixture(tmp / 'verbs.csv', 100_000)
    workflows.write_sales(tmp / 'huber.csv')
    subprocess.run(['Rscript', '--vanilla', HERE / 'workflows.R', 'prepare_examples', tmp],
                   env=ENV, check=True)
    inputs = dict.fromkeys(verbs.FIGURE_CASES, 'verbs') | workflows.EXAMPLES | {'huber': 'huber'}
    for case, source in inputs.items():
        cmd = [binary, case]
        path = tmp / f'{source}.csv'
        verify(case, cmd, path)
        first, warm = (3, 21) if source == 'verbs' else (5, 41)
        for rep in range(1, first + 1):
            _, ms, rss = once(cmd, path)
            yield case, 'first', rep, ms, rss
        times = output(cmd, 'warm', path, warm).splitlines()
        assert len(times) == warm
        for rep, seconds in enumerate(times, 1):
            yield case, 'warm', rep, float(seconds) * 1000, ''
        print(f'{case}: verified, {first} first / {warm} warm', flush=True)


def batches(binary, tmp):
    subprocess.run([*JULIA, PAPER / 'code/combinations.jl', 'export', tmp], check=True, env=ENV)
    with gzip.open(PAPER / 'data/groups.csv.gz') as f:
        assert f.read() == (tmp / 'groups.csv').read_bytes()
    with (PAPER / 'results/combinations.csv').open() as f:
        reference = [r for r in csv.DictReader(f) if r['package'] == 'pure' and r['pass'] == '1']
    for trial in range(1, 7):
        ids = [r['id'] for r in reference if int(r['round']) == trial]
        assert len(ids) == len(set(ids)) == 48
        first = csv.reader(output([binary, 'batch'], 'first', tmp, trial).splitlines())
        stable = csv.reader(output([binary, 'batch'], 'stable', tmp, trial).splitlines())
        times = {(p, i): float(ms) for p, i, ms in first}
        samples = {i: [] for i in ids}
        for rep, i, ms in stable:
            assert int(rep) == len(samples[i]) + 1
            samples[i].append(float(ms))
        assert list(times) == [(p, i) for p in ('1', '2') for i in ids]
        for pos, i in enumerate(ids, 1):
            warm = samples[i]
            assert len(warm) == 11
            yield (trial, 'rust', pos, i, times['1', i], times['2', i], median(warm), *warm)
        print(f'round {trial}: verified all 48 queries', flush=True)


def main(binary, out, queries_only):
    out.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory() as directory:
        tmp = Path(directory)
        queries = list(singles(binary, tmp))
        combinations = [] if queries_only else list(batches(binary, tmp))
    with (out / 'queries_rs.csv').open('w') as f:
        writer = csv.writer(f, lineterminator='\n')
        writer.writerow(['case', 'phase', 'rep', 'ms', 'rss_mib'])
        writer.writerows(queries)
    if not queries_only:
        with (out / 'combinations_rs.csv').open('w') as f:
            writer = csv.writer(f, lineterminator='\n')
            writer.writerow(['round', 'package', 'position', 'id', 'elapsed_ms', 'replay_ms', 'stable_ms',
                             *(f'warm_{i}' for i in range(1, 12))])
            writer.writerows(combinations)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('--queries-only', action='store_true',
                        help='run the 16 public queries without the local combinations experiment')
    args = parser.parse_args()
    main(args.binary.resolve(), args.out, args.queries_only)
