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
import statistics
import sys
import tempfile
import time

BENCH = os.path.join("zig-out", "bin", "zite-storage-bench")
ENGINES = ["lmdb", "zid"]
# (name, records, value bytes, ZID page size). 1 KiB values use 8 KiB ZID
# pages: more entries per page, measured faster than 4 KiB and 16 KiB.
DATASETS = [("10M x 100 B", 10_000_000, 100, 4096), ("2M x 1 KiB", 2_000_000, 1024, 8192)]
LOAD_BATCH = 100_000
MIXED_OPS = 200_000
SINGLE_COMMITS = 200
DELETE_BATCH = 100_000
# "delete" goes last: it removes nine of ten loaded keys.
PHASES = [("load", LOAD_BATCH), ("mixed", MIXED_OPS), ("scan", 0), ("single", SINGLE_COMMITS),
          ("delete", DELETE_BATCH)]
SIDE_SUFFIXES = ["", "-lock", "-wal"]
MIB = 1 << 20
# Pause after flushing dirty pages before each phase, so writeback left by
# the previous phase (F_FULLFSYNC flushes the whole drive cache) does not
# land in the next phase's timings. Applies to both engines.
SETTLE_SECONDS = 2
OUT_PREFIX = os.path.join("bench", "results", "storage")


def db_files(path):
    return [path + s for s in SIDE_SUFFIXES if os.path.exists(path + s)]


def remove_db(path):
    for f in db_files(path):
        os.remove(f)


def total_size(path):
    return sum(os.path.getsize(f) for f in db_files(path))


def settle():
    os.sync()
    time.sleep(SETTLE_SECONDS)


def run_phase(engine, path, phase, records, value, param, page_size):
    settle()
    cmd = [BENCH, engine, path, phase, str(records), str(value), str(param)]
    if engine == "zid":
        cmd.append(str(page_size))
    out = subprocess.run(cmd,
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
        for name, records, value, page_size in DATASETS:
            for engine in ENGINES:
                path = os.path.join(data_dir, "db-" + engine)
                remove_db(path)
                try:
                    for phase, param in PHASES:
                        size_before = total_size(path)
                        r = run_phase(engine, path, phase, records, value, param, page_size)
                        r.update(dataset=name, run=run, file_bytes_before=size_before,
                                 file_bytes=total_size(path))
                        results.append(r)
                        print(json.dumps(r), flush=True)
                finally:
                    remove_db(path)
    return results


def spread(values):
    values = sorted(values)
    return statistics.median(values), values[0], values[-1]


def write_reports(runs, results):
    machine = f"{platform.system()} {platform.release()} {platform.machine()}"
    with open(OUT_PREFIX + ".json", "w") as f:
        json.dump({"machine": machine, "runs": runs, "results": results}, f, indent=1)
    groups = {}
    for r in results:
        groups.setdefault((r["dataset"], r["phase"], r["engine"]), []).append(r)
    with open(OUT_PREFIX + ".md", "w") as f:
        f.write(f"Machine: {machine}. Runs: {runs}. Every commit uses full durability. "
                "Each cell: median (min-max).\n\n")
        f.write("| Dataset | Phase | Engine | ops/s | p50 us | p99 us | peak RSS MiB | "
                "files before MiB | files after MiB |\n")
        f.write("| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |\n")
        for (dataset, phase, engine), rs in groups.items():
            def cell(key, scale=1.0):
                med, lo, hi = spread([x[key] / scale for x in rs])
                return f"{med:.0f} ({lo:.0f}-{hi:.0f})"
            lat = f"{cell('p50_us')} | {cell('p99_us')}" if phase == "single" else "- | -"
            f.write(f"| {dataset} | {phase} | {engine} | {cell('ops_per_sec')} | {lat} | "
                    f"{cell('max_rss_bytes', MIB)} | {cell('file_bytes_before', MIB)} | "
                    f"{cell('file_bytes', MIB)} |\n")


if __name__ == "__main__":
    sys.exit(main())
