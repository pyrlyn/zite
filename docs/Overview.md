---
title: Zite overview
tags:
  - zite
  - overview
---

# Zite overview

Zite is an embedded database engine written in Zig: a library linked into the host
process, with one main database file plus a side file, and no server. The goal stated in
the [README](../README.md) is an alternative to SQLite with a PostgreSQL-inspired type
system, several storage engines in one database, a build-time and open-time module
system, a Zig driver and a C ABI.

It is for programs that need a local, transactional store and want to link it as a Zig
module or a static library.

## Current state

The package version in [build.zig.zon](../build.zig.zon) is `0.0.0`. Milestone M0
(scaffold) is done and M1 is in progress; see [plan.md](plan.md) for the status of each
milestone.

What exists in the code today:

| Area | State | Described in |
| --- | --- | --- |
| Virtual file layer (real files with an exclusive lock, in-memory file with crash and fault simulation) | Implemented | [[storage-format#File layer (`src/os/vfs.zig`)\|File layer]] |
| Page format with per-page CRC-32C checksums, database header, freelist | Implemented | [[storage-format#File layout (`src/pager/format.zig`)\|File layout]] |
| Page cache with clock eviction | Implemented | [[storage-format#Page cache (`src/pager/cache.zig`)\|Page cache]] |
| Write-ahead log: atomic commits, rollback, checkpoints, crash recovery | Implemented | [[storage-format#Write-ahead log (`src/pager/wal.zig`)\|Write-ahead log]] |
| Pager: transactional page access over the cache and the log | Implemented | [[storage-format#Pager (`src/pager/pager.zig`)\|Pager]] |
| Storage layer: one ordered key-value interface with transactions and cursors | Implemented | [[docs/storage\|Storage layer]] |
| LMDB Engine (default) and ZID Engine (Zite's own B+tree over the pager) | Implemented | [[docs/storage\|Storage layer]] |
| storage-rel trees: the ordered stores behind tables and indexes (keys and values are bytes; no rows or types yet) | Implemented | [[storage-rel\|storage-rel trees]] |
| Storage benchmark: LMDB Engine against ZID Engine | Implemented | [bench/results/README.md](../bench/results/README.md) |

What does not exist yet, and is planned in [plan.md](plan.md):

- SQL: types, lexer, parser, catalog, planner, executor (M2).
- The module system and open-time module configuration (M3).
- The Zig driver, the C ABI and the C++ and Rust wrappers (M4).
- Benchmarks against stock SQLite (M5).
- The vector engine (M6), the graph engine (M7) and the SQLite compatibility module (M8).

> [!note]
> [[architecture|The architecture note]] describes the target design. Its layer diagram
> and planned source layout include components that are not written yet. [[Modules]]
> lists only what is in the source tree now.

## What the library exposes today

[src/root.zig](../src/root.zig) is the library root. It exports:

- `vfs`: the virtual file layer;
- `pager`: the page format, page cache, write-ahead log and the `Pager` type;
- `storage`: the key-value storage layer (`Store`, `Txn`, `Cursor`, `Range`);
- `rel`: the storage-rel trees (`Tree`, `Cursor`, `Range`, `checkIntegrity`);
- `version_string` and `version`, taken from `build.zig.zon`.

[[Usage]] shows how to call the storage layer.

## Dependencies

- Zig, Python and CUE, pinned in [mise.toml](../mise.toml).
- LMDB, fetched by the Zig package manager and compiled from C. It is optional:
  `-Dlmdb=false` builds Zite without it. See [toolchain.md](toolchain.md).

Zite does not depend on any other pyrlyn repository.

## License

MIT; see [LICENSE](../LICENSE). LMDB is under the OpenLDAP Public License 2.8.
