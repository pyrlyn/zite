#!/usr/bin/env python3
"""Runs the storage engine benchmark and writes JSON plus a Markdown table.

Usage: python3 bench/run_storage_bench.py [--runs N] [--dir DIR] [--out PREFIX]

Builds nothing: run "zig build bench" first. Each phase runs in its own
process so peak RSS is per phase. Database files are deleted after every
dataset to keep disk use bounded.
"""

import argparse
import json
import os
import platform
import subprocess
import sys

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
    parser.add_argument("--dir", default="/tmp/zite-bench-data")
    parser.add_argument("--out", default="bench/results/storage")
    args = parser.parse_args()
    os.makedirs(args.dir, exist_ok=True)
    results = []
    for run in range(args.runs):
        for name, records, value in DATASETS:
            for engine in ENGINES:
                path = os.path.join(args.dir, "db-" + engine)
                remove_db(path)
                try:
                    for phase, param in PHASES:
                        r = run_phase(engine, path, phase, records, value, param)
                        r.update(dataset=name, run=run, file_bytes=total_size(path))
                        results.append(r)
                        print(json.dumps(r), flush=True)
                finally:
                    remove_db(path)
    machine = f"{platform.system()} {platform.release()} {platform.machine()}"
    with open(args.out + ".json", "w") as f:
        json.dump({"machine": machine, "runs": args.runs, "results": results}, f, indent=1)
    with open(args.out + ".md", "w") as f:
        f.write(f"Machine: {machine}. Runs: {args.runs}. Every commit uses full durability.\n\n")
        f.write("| Dataset | Phase | Engine | ops/s | p50 us | p99 us | peak RSS MiB | files MiB |\n")
        f.write("| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |\n")
        for r in results:
            lat = (f"{r['p50_us']:.0f} | {r['p99_us']:.0f}" if r["phase"] == "single" else "- | -")
            f.write(f"| {r['dataset']} | {r['phase']} | {r['engine']} | {r['ops_per_sec']:.0f} | {lat} | "
                    f"{r['max_rss_bytes'] / MIB:.0f} | {r['file_bytes'] / MIB:.0f} |\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
