---
title: Zite architecture
tags:
  - zite
  - architecture
---

# Zite architecture

This document describes how Zite is put together. It is the target design;
each milestone in [plan.md](plan.md) implements part of it and updates this
file when the implementation differs. Sections marked **Proposed** are
decisions the owner has not yet confirmed (they are also listed as open
questions in the plan).

## Goals and non-goals

Goals:

- Embedded: a library linked into the host process, no server.
- Single-file friendly: one main database file plus a WAL file, like SQLite
  in WAL mode.
- A richer type system than SQLite, modelled on PostgreSQL.
- Several storage engines in one database, chosen per table.
- Modules (engines, type packs, dialects, SQLite compatibility) picked at
  build time and enabled at open time.
- Beat stock SQLite on the benchmark workloads listed in the plan, measured
  honestly with matching durability settings.

Non-goals (for v0.x):

- Client/server networking, replication, multi-process writers across
  machines.
- Hot-swapping modules in an open database.
- Full PostgreSQL or full SQLite SQL compatibility.

## Layers

```
 ┌──────────────────────────────────────────────────────────────┐
 │ Bindings: C ABI (include/zite.h) → C++, Rust, Python, Go ... │
 ├──────────────────────────────────────────────────────────────┤
 │ Zig driver (driver/zig): connection, statements, rows, txns  │
 ├──────────────────────────────────────────────────────────────┤
 │ SQL front end: lexer → parser → AST → binder                 │
 │   (dialect modules: zite default, sqlite-compat)             │
 ├──────────────────────────────────────────────────────────────┤
 │ Core (src/core)                                              │
 │   catalog · type system · planner · executor · errors        │
 │   transaction manager · buffer/page cache                    │
 ├──────────────────────────────────────────────────────────────┤
 │ Storage engine API (src/storage/api.zig)                     │
 │   storage-rel (B+tree) · storage-graph · storage-vector      │
 ├──────────────────────────────────────────────────────────────┤
 │ Pager + WAL + OS file layer (shared by all engines)          │
 └──────────────────────────────────────────────────────────────┘
          ▲ Module registry (src/modules) wires the selected
            engines, type packs and dialects in at open time.
```

### Planned source layout

| Path | Contents | Milestone |
| --- | --- | --- |
| `src/root.zig` | Library root and public re-exports | M0 |
| `src/os/` | Virtual file layer: real files with locking, in-memory files with crash and fault simulation (done) | M1 |
| `src/pager/` | Page format, pager, buffer cache, WAL, checkpoint, recovery (done) | M1 |
| `src/storage/api.zig` | Storage engine interface (vtable) | M1 |
| `src/storage/rel/` | B+tree row store (`storage-rel`) | M1 |
| `src/core/types/` | Type system core and built-in types | M2, M9 |
| `src/core/sql/` | Lexer, parser, AST, binder | M2 |
| `src/core/plan/`, `src/core/exec/` | Planner, EXPLAIN, executor | M2 |
| `src/core/catalog/` | System catalog | M2 |
| `src/core/txn/` | Transaction manager | M1–M2 |
| `src/modules/` | Module registry, config parsing and validation | M3 |
| `driver/zig/` | Idiomatic Zig API | M4 |
| `bindings/c/`, `include/zite.h` | Stable C ABI | M4 |
| `bindings/cpp/`, `bindings/rust/` | Wrappers on the C ABI | M4 |
| `bench/` | Benchmark harness (Zig) and report generator (Python) | M5 |
| `src/storage/vector/` | `storage-vector` with HNSW | M6 |
| `src/storage/graph/` | `storage-graph` | M7 |
| `modules/sqlite-compat/` | Dialect, file import, `sqlite3_*` shim | M8 |
| `tools/coverage/` | Test runner that reports line coverage (done) | M1 |
| `tests/` | sqllogictest files, crash and concurrency tests | M1 onward |

## Core components

### Pager, page format and WAL

- Fixed-size pages; the page size is chosen at database creation and stored
  in the file header (default 4 KiB, power of two from 512 B to 64 KiB).
  The exact layout is in [[storage-format|storage-format.md]].
- Every page carries a header with its type, a checksum and the LSN of the
  last change, so torn pages are detected on read.
- Writes go to an append-only WAL file next to the database. A commit is a
  WAL frame marked as a commit record; durability depends on the
  synchronous level (see below). Checkpointing copies committed pages back
  into the main file.
- Recovery on open replays committed WAL frames and ignores frames after the
  last valid commit record.
- All storage engines share one pager and one WAL, so a single transaction
  can span tables in different engines atomically.

### Concurrency and transactions — single writer, many readers

Zite uses a single-writer / multi-reader model with snapshot reads
(decided 2026-12-12; see the plan's *Decisions* table):

- At most one write transaction is active per database at a time (a
  process-level lock plus a file lock for multi-process access).
- Readers take a snapshot at transaction start: the WAL position of the
  last commit. They see pages as of that point, through the WAL index, and
  never block the writer or each other.
- Isolation is therefore *serializable* for writers (they are serialized)
  and *snapshot* for read-only transactions, which together give
  serializable behaviour for every committed transaction.

Why not MVCC with concurrent writers from day one: it multiplies the work in
the pager, the B+tree and garbage collection, and embedded workloads are
usually dominated by one writer. The engine API is designed so that row-level
MVCC can be added later without changing engines' public contract (see the
plan's open questions).

Durability levels mirror SQLite so benchmarks compare like with like:

| Level | Behaviour |
| --- | --- |
| `off` | No fsync. Fast, can lose committed transactions on power loss. |
| `normal` | fsync the WAL at checkpoint only. A power loss can lose the most recent commits but never corrupts the database. |
| `full` | fsync the WAL on every commit. |

### Buffer / page cache

A fixed-capacity cache of page frames with pin counts and a clock (or
similar) eviction policy. Readers resolve a page through the WAL index first
(for their snapshot), then the main file.

### Type system

PostgreSQL-inspired built-in types (bool, int2/4/8, numeric, float4/8,
text/varchar, bytea, uuid, date/time/timestamp/timestamptz/interval,
json/jsonb, arrays, enums, composite types, ranges, inet/cidr, vector(n)).

Each type is described by a type descriptor: identity (a stable type id),
on-disk encoding and decoding, comparison (for indexes), hashing, text
input/output, casts, and operators. Types are grouped into **type packs**;
the core pack ships the basic scalar types and other packs are modules.
Encodings are designed so that key comparison can work on encoded bytes
where possible (memcmp-able keys for B+tree indexes).

### SQL front end, planner and executor

- A hand-written lexer and recursive-descent parser for a PostgreSQL-flavoured
  subset: DDL, DML, joins, subqueries and CTEs first, window functions later.
- The binder resolves names and types against the catalog.
- A rule-based planner first, cost-based later, fed by per-engine statistics
  through the storage API. `EXPLAIN` prints the chosen plan.
- A pull-based (iterator) executor initially; vectorized batches are a
  performance-pass option (M9).

### Error model

Zig error unions internally. At the driver and C ABI boundary, errors map to
a stable numeric code (an enum) plus an English message and, where useful,
a position in the SQL text. The code list is part of the ABI.

## Storage engine interface

The storage layer (`src/storage/api.zig`, M1) is one transactional, ordered
key-value interface: `Store`, `Txn`, `Cursor` and `Range`. Two engines sit
behind it, picked at open time with `Config.engine`:

- **LMDB Engine** (primary): a thin wrapper over LMDB.
- **ZID Engine** (fallback): Zite's own B+tree over the pager and WAL.

Code above the storage layer never names an engine, so switching engines
changes no other code. The contract, configuration and benchmarks are in
[[docs/storage|storage.md]].

The table engines below (M2–M3) are built on this layer: they map tables,
indexes and engine-specific structures onto keys in the same store, so one
transaction can span tables of every kind.

Tables declare their engine: `CREATE TABLE t (...) USING graph`. Without
`USING`, the default engine (`rel`) is used.

### Engines

- **storage-rel** (default): B+tree row store keyed by primary key (or a
  hidden row id), with B+tree secondary indexes. Its trees exist
  ([[storage-rel|storage-rel trees]]); rows and indexes on them come in M2.
- **storage-vector**: vector columns with exact search and HNSW ANN search,
  metrics L2, cosine and inner product.
- **storage-graph**: nodes and edges with adjacency indexes and traversal
  operators (k-hop, shortest path), exposed through SQL table functions.

## Module system

Modules are storage engines, type packs, SQL dialects and the SQLite
compatibility layer.

1. **Build time.** Zig build options choose which modules are compiled in,
   e.g. `zig build -Dstorage-graph=true -Dsqlite-compat=false`. A module that
   is not compiled in has no code in the binary.
2. **Open time.** A config value or connection string chooses which of the
   compiled-in modules are enabled for this database, e.g.
   `file:app.zite?modules=rel,vector`. Startup checks that every requested
   module is compiled in, that dependencies are satisfied and that versions
   are compatible, and fails with a clear English error otherwise.
3. **No runtime hot-swap.** The set of modules is fixed for the lifetime of
   an open database handle. Swapping engines or dialects under live
   statements, cached plans and open cursors would require reference
   counting and quiescing across every layer and would make the on-disk
   format depend on load order. Reopening the database is the supported way
   to change modules.

A database file records which modules its tables need; opening it without
them fails with an error naming the missing module, rather than corrupting
data.

### Compression module — Decided

An optional module, off by default, with pluggable codecs (`none`, `lz4`,
`zstd`) chosen per database and per table, and recorded per value so mixed
settings coexist. It follows the three steps above: compiled in with a
build option, enabled at open time, and recorded in the file as a required
module. Only values are compressed, in one layer above the storage API
(`Store`/`Txn`), so it works the same on the LMDB Engine and the ZID
Engine and changes neither format. Each compressed value carries a short
header (codec id, original length, CRC-32C over the stored bytes); the ZID
WAL already holds the stored bytes, so recovery never decompresses. There
is no page-level compression, and the page flags byte stays reserved. The
header and interface are fixed in M3 and the module is built after M5; see
the plan (*Compression module*).

## Storage layer choice — Decided

The plan's storage engine study compares two options before M2 builds on
the storage layer: LMDB as the storage layer (it would replace the pager,
WAL and page format above, with every engine as a named database in one
LMDB environment), or a Zite engine that matches LMDB's features (cursors,
nested transactions, snapshot readers, named databases, dupsort, range
scans, hot copy). The faster option with the lower resource use wins, on
benchmarks of at least 2 GB and 10 M to 50 M keys. Decided 2026-12-12 (see
the plan's *Decisions*): the LMDB Engine is the primary engine and the ZID
Engine, built on the pager + WAL described in this document, is the
fallback, behind one interface ([[docs/storage|storage.md]]).

## SQLite compatibility

An optional module, off by default: SQLite dialect quirks and type affinity,
import of SQLite database files, and a C shim mirroring a documented subset
of the `sqlite3_*` API. With the module disabled the core has no
compatibility code paths; the dialect hooks it uses are generic.

## Drivers and bindings

The Zig driver is the primary API. The C ABI is a thin, stable layer over the
driver with explicit ABI versioning (`ZITE_ABI_VERSION`) and a header check
in CI. C++, Rust, Python, Go and others wrap the C ABI.
