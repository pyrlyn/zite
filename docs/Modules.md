---
title: Zite modules
tags:
  - zite
  - module
---

# Zite modules

This note lists the source modules that exist today. The target design, including
components that are not written yet, is in [[architecture|the architecture note]].

"Module" here means a Zig source module under `src/`. The planned module system
(engines, type packs and dialects chosen at build and open time) is a different thing;
see [[architecture#Module system]].

## How they depend on each other

```mermaid
flowchart TD
    root["src/root.zig<br/>library root"]
    rel["src/storage/rel/tree.zig<br/>storage-rel trees"]
    api["src/storage/api.zig<br/>Store, Txn, Cursor, Range"]
    lmdb["src/storage/lmdb.zig<br/>LMDB Engine"]
    zid["src/storage/zid.zig<br/>ZID Engine (B+tree)"]
    check["src/storage/zid_check.zig<br/>ZID structure check"]
    liblmdb["liblmdb (C)"]
    pager["src/pager/pager.zig<br/>Pager"]
    cache["src/pager/cache.zig<br/>page cache"]
    wal["src/pager/wal.zig<br/>write-ahead log"]
    format["src/pager/format.zig<br/>page format, CRC-32C"]
    vfs["src/os/vfs.zig<br/>file layer"]

    root --> rel
    root --> api
    root --> pager
    root --> vfs
    rel --> api
    api --> lmdb
    api --> zid
    lmdb --> liblmdb
    zid --> pager
    zid --> check
    check --> pager
    check --> format
    zid --> format
    zid --> vfs
    pager --> cache
    pager --> wal
    pager --> format
    pager --> vfs
    wal --> format
    wal --> vfs
    cache --> format
```

The LMDB Engine does not use the pager, the log or the file layer: LMDB manages its own
file. The ZID Engine gets durability, atomic commits, checksums and crash recovery from
the pager.

## Library root

[src/root.zig](../src/root.zig) re-exports `vfs`, `pager` (`format`, `cache`, `wal`,
`Pager`, `Page`, `Options`, `Error`), `storage` and `rel`, plus `version_string` and `version`
from `build.zig.zon`. Its `test` block pulls in every module's tests, so
`zig build test` runs all of them.

Depends on: every module below and the generated `build_options` module.

## File layer

[src/os/vfs.zig](../src/os/vfs.zig). All I/O goes through `vfs.File`: `readAt`,
`readExactAt`, `writeAt`, `sync`, `length`, `setLength`, `random` and `map` (a read-only memory
map).

- `OsFile` opens a real file, by default with an exclusive advisory lock; a second
  opener gets `error.DatabaseLocked`.
- `MemFile` is an in-memory file for tests. It tracks the durable image separately and
  can simulate a power loss (`crash`) and inject I/O errors.

Depends on: the Zig standard library only. Details:
[[storage-format#File layer (`src/os/vfs.zig`)|File layer]].

## Page format

[src/pager/format.zig](../src/pager/format.zig). Defines the page header, page types,
the database header on page 0 (`DatabaseHeader`), the freelist page, and the page
checksum: `seal` writes it, `verify` checks the checksum and the page number. `Crc` is
CRC-32C: an interleaved implementation on ARMv8 with the CRC extension, the standard
library's elsewhere. Page sizes are powers of two from `min_page_size` (512) to
`max_page_size` (65536); `default_page_size` is 4096.

Depends on: the Zig standard library only. Details:
[[storage-format#File layout (`src/pager/format.zig`)|File layout]].

## Page cache

[src/pager/cache.zig](../src/pager/cache.zig). `PageCache` holds a fixed number of
frames with pin counts, dirty flags and clock eviction. It does no I/O; the pager fills
and flushes frames. `victim` returns `error.CacheFull` when every frame is pinned.

Depends on: `format.zig`. Details: [[storage-format#Page cache (`src/pager/cache.zig`)|Page cache]].

## Write-ahead log

[src/pager/wal.zig](../src/pager/wal.zig). `Wal` appends page frames with a chained
checksum, marks commit frames, recovers the log on `open`, keeps an in-memory index from
page to frames (`findCommitted`, `findLatest`) and resets the log with a new salt after a
checkpoint. Frames are buffered and written `write_buffer_frames` (64) at a time.

Depends on: `format.zig`, `vfs.zig`. Details:
[[storage-format#Write-ahead log (`src/pager/wal.zig`)|Write-ahead log]].

## Pager

[src/pager/pager.zig](../src/pager/pager.zig). `Pager.create` and `Pager.open` take a
main file and a log file as `vfs.File` values. The pager hands out pinned `Page`
handles (`get`, `getReadOnly`, `allocate`, `free`), serves readers a fixed commit
(`beginSnapshot`, `getSnapshot`, `endSnapshot`), and makes changes atomic and durable
through the log (`commit`, `rollback`, `checkpoint`). `Options` sets the page size, cache
size, `synchronous` level, automatic checkpoint threshold and the memory-map size. The
pager is not thread-safe.

[src/pager/recovery_test.zig](../src/pager/recovery_test.zig) holds the power-loss
scenarios with fault injection.

Depends on: `format.zig`, `cache.zig`, `wal.zig`, `vfs.zig`. Details:
[[storage-format#Pager (`src/pager/pager.zig`)|Pager]].

## Storage layer

[src/storage/api.zig](../src/storage/api.zig). The interface the rest of Zite is meant
to build on: `Store.open(Config)`, `Store.begin(.read | .write)`, `Txn.get`, `put`,
`delete`, `cursor`, `checkIntegrity`, `commit`, `abort`, `Cursor.first`, `last`, `seek`, `next`, `prev`,
`close`, and `Range` for half-open key ranges. `Store`, `Txn` and `Cursor` are tagged
unions over the engine, so each call is a switch on the engine tag.

[src/storage/conformance_test.zig](../src/storage/conformance_test.zig) runs the same
tests against every compiled-in engine.

Depends on: `lmdb.zig` (when compiled in), `zid.zig`, `build_options`. Details:
[[docs/storage|Storage layer]]; calling it: [[Usage]].

## storage-rel trees

[src/storage/rel/tree.zig](../src/storage/rel/tree.zig). The ordered stores behind tables
and indexes. A `Tree` is the key range of the store under one tree id: `get`, `insert`,
`put`, `delete`, `cursor` and `range`; `checkIntegrity` checks all trees of a store. It
never names an engine.

`tree_test.zig` next to it holds the contract and property tests, `crash_test.zig` the
crash tests, `test_model.zig` the model they compare with.

Depends on: `api.zig`. Details: [[storage-rel|storage-rel trees]].

## LMDB Engine

[src/storage/lmdb.zig](../src/storage/lmdb.zig). A thin wrapper over the LMDB C API,
declared with `extern "c"` functions. One unnamed database per environment, in a single
file plus `<path>-lock`. Compiled in by default; `-Dlmdb=false` removes it and its C
sources.

Depends on: `api.zig`, liblmdb (C, needs libc). Details:
[[docs/storage#LMDB Engine]].

## ZID Engine

[src/storage/zid.zig](../src/storage/zid.zig). Zite's own B+tree on the pager: slotted
pages, word-at-a-time key comparison, an append-friendly split. Page 1 is the meta page
(root, height, entry count). Files: `<path>` and `<path>-wal`. `maxEntrySize(page_size)`
gives the largest key plus value that fits; there are no overflow pages yet.
`Store.openFiles` runs it on `vfs.File` values, such as `MemFile` in crash tests.

[src/storage/zid_check.zig](../src/storage/zid_check.zig) checks the structure of a whole
database: nodes, separators, depth, entry count, freelist, and that every page is
reachable exactly once. See [[docs/storage#Integrity check]].

Depends on: `api.zig`, `pager.zig`, `format.zig`, `vfs.zig`. Details:
[[docs/storage#ZID Engine]].

## Outside `src/`

| Path | Role |
| --- | --- |
| [bench/storage_bench.zig](../bench/storage_bench.zig) | Benchmark binary `zite-storage-bench`: one phase (`load`, `mixed`, `scan`, `single`, `delete`) per process |
| [bench/run_storage_bench.py](../bench/run_storage_bench.py) | Runs every phase for both engines and writes `bench/results/storage.json` and `storage.md` |
| [tools/coverage/test_runner.zig](../tools/coverage/test_runner.zig) | Test runner of `zig build coverage`: which lines of the library the unit tests run |
| [scripts/make_fuzz_corpus.py](../scripts/make_fuzz_corpus.py) | Writes the inputs in `src/pager/fuzz_corpus/` that the fuzz tests start from |
| [ci/cue/](../ci/cue) | CUE sources of the GitHub Actions workflows |
| [ci/cue/gen.sh](../ci/cue/gen.sh) | Generates `.github/workflows/` from the CUE sources; `check` reports drift |

See [[Build]] for the commands and [[ci]] for the workflow generation.
