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

| Tool | Used for |
| --- | --- |
| Zig | Compiler, build system, unit tests, fuzzer, formatter |
| Python | Helper scripts: CI generation, benchmark runner |
| CUE | Source of the GitHub Actions workflows |

```sh
mise install
```

[build.zig.zon](../build.zig.zon) sets `minimum_zig_version` and declares one
dependency, LMDB, pinned by hash. It is fetched on first build into
`zig-pkg/`, which is git-ignored.

## Tasks

Every task below is defined in [mise.toml](../mise.toml); run it with `mise run <task>`.

| Task | Command it runs | Purpose |
| --- | --- | --- |
| `build` | `zig build` | Build the static library into `zig-out/lib` |
| `test` | `zig build test --summary all` | Run all unit tests, both engines |
| `test:zid` | `zig build test -Dlmdb=false --summary all` | Run all unit tests with the LMDB Engine compiled out |
| `fuzz` | `zig build test --fuzz=50000 -Doptimize=ReleaseSafe -Dlmdb=false` | Bounded run of Zig's integrated fuzzer over the fuzz tests |
| `coverage` | `zig build coverage` | Run the unit tests and report line coverage (x86-64 Linux only) |
| `bench:build` | `zig build bench` | Build `zig-out/bin/zite-storage-bench` (always ReleaseFast) |
| `bench:storage` | `python3 bench/run_storage_bench.py` (after `bench:build`) | Run the LMDB Engine against ZID Engine benchmark |
| `fmt` | `zig fmt build.zig build.zig.zon src tools`, `cue fmt ./ci/cue` | Format Zig and CUE sources in place |
| `fmt:check` | The same with `--check` | Fail if a source is not formatted |
| `ci:gen` | `bash ci/cue/gen.sh` | Regenerate `.github/workflows` from `ci/cue` |
| `ci:check` | `bash ci/cue/gen.sh check` | Fail if the workflows are out of date |
| `ci` | `fmt:check`, `ci:check`, `test` | The local pre-PR check |

Plain `zig build` and `zig build test` work when the pinned Zig is on `PATH`.

> [!note]
> `mise run fuzz` builds in ReleaseSafe with `-Dlmdb=false`. The comments in `mise.toml`
> give the reasons: Debug builds on x86-64 produce no fuzzer coverage data, and LMDB's C
> code fails to link with fuzz instrumentation.

## Build steps and options

[build.zig](../build.zig) defines four steps:

| Step | Result |
| --- | --- |
| `zig build` | Static library `zite` installed into `zig-out/lib` |
| `zig build test` | Runs every unit test reachable from `src/root.zig` |
| `zig build coverage` | Runs the unit tests and writes `zig-out/coverage/summary.md` and `lcov.info` |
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
- ZID Engine reopen and torn-log tests in `src/storage/zid.zig`, and tests of its
  structure check in `src/storage/zid_check.zig`;
- contract, property and crash tests of the storage-rel trees in `src/storage/rel/`.

What each group covers is listed in [[storage-format#How to test it]],
[[docs/storage#How to test]] and [[storage-rel#How to test]].

### Line coverage

`zig build coverage` (`mise run coverage`) runs the unit tests with the runner in
[tools/coverage/test_runner.zig](../tools/coverage/test_runner.zig), without any other
tool. It puts a breakpoint at the start of every line of code under `src/`, removes it
when the line runs, and reports the lines that ran. The step fails if a test fails or if
less than 85 % of the lines ran (`coverage_minimum_percent` in `build.zig`, the v0.1 goal
in [[plan]]). `lcov.info` works with editors and other tools that show coverage.

Test code does not count: files that end in `_test.zig`, `test` blocks, and what follows
`const testing = std.testing` (or the first `test`, in a file without that line).

Limits: x86-64 Linux only; lines, not branches; code for other targets, such as the ARM
CRC-32C, is not compiled and does not count. Zig also compiles no function that nothing
calls, so the summary lists such functions by name.

### Fuzz corpus

The fuzz tests start from the files in `src/pager/fuzz_corpus/`. Every normal test run
feeds them to the same functions, and two more tests check that each file still leads to
the outcome in its name. `python3 scripts/make_fuzz_corpus.py` writes the files; run it
again after a change to the file format. To keep an input that made a fuzz test fail, copy
it there and add it to the corpus next to the test.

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

The `CI` workflow runs on pushes to `main` and once per pull request, when it is opened,
reopened or marked ready for review. Drafts and later pushes start nothing; comment `/ci`
or `run ci` on the pull request to run it for the last commit. The jobs run in the order
below: lint, Linux, then coverage and macOS side by side. A failed job stops the jobs
after it. The workflow is generated from
`ci/cue`; see [[ci]].

| Job | Runner | Steps |
| --- | --- | --- |
| Lint | `ubuntu-24.04` | `mise run fmt:check`, `mise run ci:check` |
| Build and test | `ubuntu-24.04` | `mise run build`, `mise run test`, `mise run test:zid`, `mise run bench:build`, `mise run fuzz` |
| Line coverage | `ubuntu-24.04` | `mise run coverage`; the summary is on the page of the run |
| Build and test | `macos-15` | The same as on Ubuntu without `mise run fuzz` |

`mise run ci` covers the lint job and `mise run test`. Run `mise run test:zid`,
`mise run bench:build`, `mise run fuzz` and `mise run coverage` as well to match the rest of the workflow.

## Contribution rules

[CONTRIBUTING.md](../CONTRIBUTING.md) sets the rules a pull request follows: tools
pinned through mise, helper scripts in Python, no magic numbers, regression tests for
bugs, docs with the change, and generated CI.
