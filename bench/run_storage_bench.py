#!/usr/bin/env python3
"""Runs the storage engine benchmark and writes JSON plus a Markdown table.

Usage: python3 bench/run_storage_bench.py [--runs N]

Results go to bench/results/storage.json and bench/results/storage.md.
Database files live in a private temporary directory (tempfile.mkdtemp).

Builds nothing: run "zig build bench" first. Each phase runs in its own
process so peak RSS is per phase. Database files are deleted after every
dataset to keep disk use bounded.
"""

import argparse
import json
import os
import platform
import subprocess
import shutil
import sys
import tempfile

BENCH = os.path.join("zig-out", "bin", "zite-storage-bench")
ENGINES = ["lmdb", "zid"]
# (name, records, value bytes)
DATASETS = [("10M x 100 B", 10_000_000, 100), ("2M x 1 KiB", 2_000_000, 1024)]
LOAD_BATCH = 100_000
MIXED_OPS = 200_000
SINGLE_COMMITS = 200
PHASES = [("load", LOAD_BATCH), ("mixed", MIXED_OPS), ("scan", 0), ("single", SINGLE_COMMITS)]
SIDE_SUFFIXES = ["", "-lock", "-wal"]
MIB = 1 << 20
OUT_PREFIX = os.path.join("bench", "results", "storage")


def db_files(path):
    return [path + s for s in SIDE_SUFFIXES if os.path.exists(path + s)]


def remove_db(path):
    for f in db_files(path):
        os.remove(f)


def total_size(path):
    return sum(os.path.getsize(f) for f in db_files(path))


def run_phase(engine, path, phase, records, value, param):
    out = subprocess.run([BENCH, engine, path, phase, str(records), str(value), str(param)],
                         capture_output=True, text=True, check=True)
    return json.loads(out.stderr.strip().splitlines()[-1])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--runs", type=int, default=1)
    args = parser.parse_args()
    data_dir = tempfile.mkdtemp(prefix="zite-bench-")
    try:
        results = run_all(args.runs, data_dir)
    finally:
        shutil.rmtree(data_dir, ignore_errors=True)
    write_reports(args.runs, results)
    return 0


def run_all(runs, data_dir):
    results = []
    for run in range(runs):
        for name, records, value in DATASETS:
            for engine in ENGINES:
                path = os.path.join(data_dir, "db-" + engine)
                remove_db(path)
                try:
                    for phase, param in PHASES:
                        r = run_phase(engine, path, phase, records, value, param)
                        r.update(dataset=name, run=run, file_bytes=total_size(path))
                        results.append(r)
                        print(json.dumps(r), flush=True)
                finally:
                    remove_db(path)
    return results


def write_reports(runs, results):
    machine = f"{platform.system()} {platform.release()} {platform.machine()}"
    with open(OUT_PREFIX + ".json", "w") as f:
        json.dump({"machine": machine, "runs": runs, "results": results}, f, indent=1)
    with open(OUT_PREFIX + ".md", "w") as f:
        f.write(f"Machine: {machine}. Runs: {runs}. Every commit uses full durability.\n\n")
        f.write("| Dataset | Phase | Engine | ops/s | p50 us | p99 us | peak RSS MiB | files MiB |\n")
        f.write("| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |\n")
        for r in results:
            lat = (f"{r['p50_us']:.0f} | {r['p99_us']:.0f}" if r["phase"] == "single" else "- | -")
            f.write(f"| {r['dataset']} | {r['phase']} | {r['engine']} | {r['ops_per_sec']:.0f} | {lat} | "
                    f"{r['max_rss_bytes'] / MIB:.0f} | {r['file_bytes'] / MIB:.0f} |\n")


if __name__ == "__main__":
    sys.exit(main())
