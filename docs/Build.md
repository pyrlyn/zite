---
title: Building and testing Zite
tags:
  - zite
  - guide
---

# Building and testing Zite

## Toolchain

Tools are pinned in [mise.toml](../mise.toml) and explained in
[toolchain.md](toolchain.md).

| Tool | Version | Used for |
| --- | --- | --- |
| Zig | 0.17.1 | Compiler, build system, unit tests, fuzzer, formatter |
| Python | 3.14.11 | Helper scripts: CI generation, benchmark runner |
| CUE | 0.18.0 | Source of the GitHub Actions workflows |

```sh
mise install
```

[build.zig.zon](../build.zig.zon) sets `minimum_zig_version` to `0.17.1` and declares
one dependency, LMDB 0.9.36, pinned by hash. It is fetched on first build into
`zig-pkg/`, which is git-ignored.

## Tasks

Every task below is defined in [mise.toml](../mise.toml); run it with `mise run <task>`.

| Task | Command it runs | Purpose |
| --- | --- | --- |
| `build` | `zig build` | Build the static library into `zig-out/lib` |
| `test` | `zig build test --summary all` | Run all unit tests, both engines |
| `test:zid` | `zig build test -Dlmdb=false --summary all` | Run all unit tests with the LMDB Engine compiled out |
| `fuzz` | `zig build test --fuzz=50000 -Doptimize=ReleaseSafe -Dlmdb=false` | Bounded run of Zig's integrated fuzzer over the fuzz tests |
| `bench:build` | `zig build bench` | Build `zig-out/bin/zite-storage-bench` (always ReleaseFast) |
| `bench:storage` | `python3 bench/run_storage_bench.py` (after `bench:build`) | Run the LMDB Engine against ZID Engine benchmark |
| `fmt` | `zig fmt build.zig build.zig.zon src`, `cue fmt ./ci/cue` | Format Zig and CUE sources in place |
| `fmt:check` | The same with `--check` | Fail if a source is not formatted |
| `ci:gen` | `python3 scripts/ci_gen.py` | Regenerate `.github/workflows` from `ci/cue` |
| `ci:check` | `python3 scripts/ci_gen.py --check` | Fail if the workflows are out of date |
| `ci` | `fmt:check`, `ci:check`, `test` | The local pre-PR check |

Plain `zig build` and `zig build test` work when the pinned Zig is on `PATH`.

> [!note]
> `mise run fuzz` builds in ReleaseSafe with `-Dlmdb=false`. The comments in `mise.toml`
> give the reasons: Debug builds on x86-64 produce no fuzzer coverage data, and LMDB's C
> code fails to link with fuzz instrumentation.

## Build steps and options

[build.zig](../build.zig) defines three steps:

| Step | Result |
| --- | --- |
| `zig build` | Static library `zite` installed into `zig-out/lib` |
| `zig build test` | Runs every unit test reachable from `src/root.zig` |
| `zig build bench` | Installs `zite-storage-bench` into `zig-out/bin` |

and two project options, next to Zig's standard target and optimize options:

| Option | Default | Effect |
| --- | --- | --- |
| `-Dlmdb=<bool>` | `true` | Compile in the LMDB Engine. `false` leaves out the LMDB C sources |
| `-Ddefault-engine=<lmdb\|zid>` | `lmdb`, or `zid` with `-Dlmdb=false` | Engine used when the configuration names none |

[[Usage]] explains what the options mean for callers.

## Tests

Tests live next to the code and are all reached from `src/root.zig`:

- unit and model tests for the file layer, page format, page cache, log and pager;
- fuzz tests in `src/pager/format.zig` and `src/pager/wal.zig`;
- power-loss scenarios with fault injection in `src/pager/recovery_test.zig`;
- the storage conformance suite in `src/storage/conformance_test.zig`, run against
  every compiled-in engine;
- ZID Engine reopen and torn-log tests in `src/storage/zid.zig`.

What each group covers is listed in [[storage-format#How to test it]] and
[[docs/storage#How to test]].

## Benchmark

```sh
zig build bench
python3 bench/run_storage_bench.py --runs 3
```

The runner takes one flag, `--runs N` (default 1). It writes
`bench/results/storage.json` and `bench/results/storage.md`, and keeps the database
files in a temporary directory that it deletes afterwards. The datasets are large (10
million 100-byte values and 2 million 1 KiB values). Results and their reading are in
[bench/results/README.md](../bench/results/README.md).

## What CI runs

The `CI` workflow runs on every pull request and on pushes to `main`. It is generated
from `ci/cue`; see [[ci]].

| Job | Runner | Steps |
| --- | --- | --- |
| Lint | `ubuntu-24.04` | `mise run fmt:check`, `mise run ci:check` |
| Build and test | `ubuntu-24.04`, `macos-15` | `mise run build`, `mise run test`, `mise run test:zid`, `mise run bench:build`, and on Linux `mise run fuzz` |

`mise run ci` covers the lint job and `mise run test`. Run `mise run test:zid` and
`mise run fuzz` as well to match the rest of the workflow.

## Contribution rules

[CONTRIBUTING.md](../CONTRIBUTING.md) sets the rules a pull request follows: tools
pinned through mise, helper scripts in Python, no magic numbers, regression tests for
bugs, docs with the change, and generated CI.
