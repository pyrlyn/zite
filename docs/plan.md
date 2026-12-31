# Zite plan

This is the roadmap for Zite up to v0.1: the milestones, the decisions still
open, and the risks. It changes by pull request like any other file; each
milestone PR updates its own section (status, scope changes, what slipped).

The architecture these milestones build is described in
[architecture.md](architecture.md).

## Remaining work (as of 2026-12-31)

M0 is done and M1 is in progress: the pager, the WAL and the storage API
with two engines are merged, and CI on `main` is green. SQL (M2) has not
started and there is no release yet. This list groups the open work; the
milestone sections below keep the detail. P1 is needed to finish M1, P2
is planned scope, P3 comes later.

### P1: to finish M1

- [ ] **Build the storage-rel B+tree.** Give tables and indexes an
  ordered store on top of the storage API, the last large part of M1.
  Done when insert, delete, point seek and range scan work over both
  storage engines; property tests check the tree invariants; crash tests
  end with an integrity check of the tree; the storage docs describe the
  layout and its limits. Source: M1 table, `m1/btree`.
- [ ] **Store values larger than a page.** Rows with long text or
  vectors can be stored on the ZID Engine. Done when open question 23
  (overflow format and size limits) is decided; values above the
  threshold use overflow pages, with checksums, and are freed with their
  row; the largest key and value sizes are enforced with named errors
  and tested at the boundary; `docs/limits.md` lists all limits. Depends
  on: decision on open question 23. Source: *Large values and overflow
  pages*, open question 23.

### P2: planned

- [ ] **Reclaim space in the ZID Engine.** Files shrink again after
  deletes. Done when pages merge or are freed when a delete leaves them
  empty or nearly empty; trailing free pages are cut off at a
  checkpoint; the benchmark reports file size before and after a
  delete-heavy workload. Source: *Vacuum and compaction*, open question
  25.
- [ ] **Let readers run while a writer is active.** The ZID Engine
  offers snapshot readers next to its single writer. Done when several
  read transactions can stay open during a write transaction and see a
  stable snapshot; the pager enforces that a commit or checkpoint cannot
  overwrite pages in use by a mapped read-only view; concurrency tests
  cover readers during commits and checkpoints; open question 1 (access
  from several processes) is decided and documented. Depends on:
  decision on open question 1 for the part about several processes.
  Source: [storage.md](storage.md),
  [review notes](review/2026-12-27-review-notes.md), open question 1.
- [ ] **Add coverage, a fuzz corpus and storage-level fault tests to
  CI.** The v0.1 test goals can be measured. Done when a CI job reports
  line coverage for the core; fuzz targets start from a committed corpus
  that also runs as a regression test; random fault injection runs
  against the ZID Engine, not only against the pager; an integrity check
  in quick mode closes every crash test. Source: M1 table,
  `m1/coverage`, and *Integrity check*.
- [ ] **Fix the LMDB error mapping and the WAL salt after a reset.**
  Error codes follow the running system, and a reset log always gets a
  fresh salt. Done when lock errors use the platform's own constants,
  and a deadlock is reported separately; a WAL that is reset after a
  damaged header gets a random salt; both have regression tests. Source:
  [review notes](review/2026-12-27-review-notes.md).
- [ ] **Start M2: types, SQL, planner and executor.** The first
  milestone that runs SQL. Done when the M2 section is split into pull
  requests like M1; open questions 5, 6 and 25 are decided. Depends on:
  M1. Source: section M2.

### P3: later

- [ ] **Close the ZID speed gap to LMDB.** Scans and random loads come
  closer to the primary engine. Done when the storage benchmark shows
  the gap before and after, and the plan records a target. Source: M1
  table, `m1/storage-api`.
- [ ] **Milestones M3 to M9.** Module system, driver and bindings,
  benchmarks, vector and graph storage, SQLite compatibility, extended
  types. Done when the *v0.1 exit criteria* hold. Depends on: M2.
  Source: sections M3 to M9.

### In progress

- [#24](https://github.com/pyrlyn/zite/pull/24): site generator update,
  waits for review.
- [#14](https://github.com/pyrlyn/zite/pull/14): SonarCloud job, saved
  as a backup branch; needs a decision.

## Ground rules for every milestone

- One branch (`m<N>/<topic>`) and one PR per milestone. A milestone that
  grows too large is split into several small PRs (`m1/pager`, `m1/wal`,
  `m1/btree`, ...), each reviewable on its own.
- No PR is merged without the owner's approval.
- Each PR ships its docs (how it works, how to enable/disable, how to test,
  limitations), its tests, and regression tests for any bug it fixes.
- New tools and dependencies only when needed, pinned in `mise.toml` and
  listed in [toolchain.md](toolchain.md).

## Milestones

Status legend: ☐ not started · ◐ in progress · ☑ done.

### M0 — Scaffold ☑

Repository, mise toolchain (Zig, Python, CUE), CI generated from CUE
(`mise run ci:gen`), a library that builds and runs one unit test, README,
`docs/architecture.md`, `docs/toolchain.md`, `docs/ci.md`, this plan,
CONTRIBUTING and license.

Exit criteria: CI green on Linux and macOS; `mise run ci` passes locally.

### M1 — Pager, WAL, storage API, storage-rel ◐

- File header and page format (page types, checksums, LSNs).
- OS layer: file I/O, locking, fsync semantics per platform.
- Pager and buffer cache.
- WAL: frame format, commit records, WAL index, checkpoint, recovery.
- `src/storage/api.zig`: the engine vtable, versioned.
- `storage-rel`: B+tree with insert, delete, point seek and range scan.
- Tests: unit tests, property tests for B+tree invariants, fuzz tests for
  the page decoder and WAL recovery, crash tests (kill during write, torn
  pages, simulated power loss through a fault-injecting file layer).
- Coverage job in CI.

Split into PRs:

| PR | Scope | Status |
| --- | --- | --- |
| `m1/pager` | File layer with crash/fault simulation, page format, page cache, pager, freelist, fuzz targets | ☑ merged (#2) |
| `m1/wal` | WAL frames, commit records, WAL index, checkpoint, recovery, atomic commits, crash tests | ☑ merged (#4) |
| `m1/storage-api` | `src/storage/api.zig` key-value storage interface; LMDB Engine (primary) and ZID Engine (fallback B+tree over the pager); conformance suite; storage benchmark (docs/storage.md); ZID speed round 2: memory-mapped reads, verify-once checksums, buffered log writes, coalesced checkpoints; round 3: interleaved CRC-32C, map-backed cache fills, quieter benchmark phases. Open: ZID scan and random-load gap to LMDB, overflow pages, page merge on delete | ☑ merged (#5); edge-case conformance tests ☑ merged (#6); ZID speed round 3 ☑ merged (#7) |
| `m1/btree` | `storage-rel` B+tree: insert, delete, seek, range scan, property tests | ☐ |
| `m1/coverage` | Coverage job in CI | ☐ |

Format decisions taken in `m1/pager` (open questions 3 and 4, revisable
until v1.0): no on-disk compatibility promise, the header's format version
must match exactly; default page size 4 KiB, any power of two from 512 B
to 64 KiB at creation.

### M2 — Types, SQL, planner, executor ☐

- Type system core: type descriptors, encodings, comparison; scalar types
  bool, int2/4/8, float4/8, text/varchar, bytea, uuid, date/time/timestamp/
  timestamptz/interval.
- Lexer and parser for DDL (`CREATE/DROP TABLE`, `CREATE INDEX`) and DML
  (`INSERT`, `SELECT` with `WHERE`, `ORDER BY`, `LIMIT`, joins, `UPDATE`,
  `DELETE`), plus `EXPLAIN`.
- Catalog, binder, rule-based planner, iterator executor.
- Transactions: `BEGIN`, `COMMIT`, `ROLLBACK` with the single-writer model.
- sqllogictest runner (Zig binary, Python wrapper if needed) and a first
  corpus.
- Concurrency tests: readers during a writer; anomaly checks.

### M3 — Module system ☐

- Build options per module (`-Dstorage-graph`, `-Dstorage-vector`,
  `-Dsqlite-compat`, type packs).
- Module registry: manifest (name, version, API version, dependencies).
- Open-time configuration through a config struct and connection string;
  validation of presence, dependencies and versions with clear English errors.
- Database files record required modules; opening without them fails cleanly.
- Docs explaining why there is no runtime hot-swap.

### M4 — Driver and bindings ☐

- Zig driver: connections, prepared statements, typed binding, row
  decoding, transactions, streaming results.
- C ABI (`include/zite.h`, `bindings/c`): stable functions, ABI version,
  header check in CI (compile a C program against the header; compare the
  exported symbol list with a committed list).
- C++ header-only RAII wrapper with example and tests (CMake).
- Rust: `zite-sys` (bindgen) and safe `zite` crate, example and tests.
- Cross-language test scenarios run through C, C++ and Rust.

Python and Go wrappers are follow-up PRs; Swift and Kotlin/Native are stretch.

### M5 — Benchmarks ☐

- Harness in Zig (`bench/`), report generator in Python.
- Baseline: stock SQLite on the same machine, WAL mode, both
  `synchronous=NORMAL` and `synchronous=FULL`, with the exact pragmas
  committed and documented.
- Workloads: bulk insert, point lookup by primary key, range scan, secondary
  index lookup, mixed OLTP (TPC-C-like lite), aggregates/group by, joins.
  JSON, vector and graph workloads join when their features land.
- Metrics: throughput, p50/p99 latency, file size. Results committed as
  JSON plus a Markdown table; CI marks regressions (non-blocking at first).
- First comparison report, honest about where Zite loses.
- Key-value baselines: LMDB and RocksDB, driven below SQL through the
  storage API, next to the SQL-level SQLite baseline. Their durability
  settings, build flags and workloads come from the storage engine study
  (see *Storage engine: LMDB or a Zite engine* and *Benchmarks against LMDB
  and RocksDB* below).
- Large-scale runs (≥ 2 GB of data, 10 M and 50 M keys) on the benchmark
  machine; CI runs a scaled-down smoke version of the same scripts so they
  keep working.

### M6 — storage-vector ☐

`vector(n)` type, exact search, HNSW index, distance metrics L2, cosine and
inner product, SQL syntax for top-k. Benchmarks against sqlite-vec where
available.

### M7 — storage-graph ☐

Node and edge storage with adjacency indexes, k-hop and shortest-path
operators as SQL table functions (or a small graph extension). Benchmarks
against recursive CTEs in SQLite.

### M8 — SQLite compatibility module ☐

Off by default. SQLite dialect and type affinity, import of SQLite database
files (read-write is stretch), C shim for a documented subset of
`sqlite3_*`. Runs relevant parts of SQLite's public sqllogictest corpus.
With the module disabled, the core has zero compat code paths.

### M9 — Extended types and performance ☐

numeric (arbitrary precision), ranges, arrays, enums, composite types,
inet/cidr, json/jsonb with operators. Then performance passes until the
benchmark goals hold.

### v0.1 exit criteria

- ≥ 85% line coverage of core and storage-rel.
- Crash, fuzz and concurrency suites green in CI.
- Zite beats SQLite on bulk insert, point lookup, range scan, mixed OLTP,
  vector top-k and graph k-hop under matching durability settings, or the
  report says plainly where it does not.

## Compression module (optional)

Status: decided 2026-12-13 (see *Decisions*, open questions 18–20): values
only, in one engine-neutral layer above the storage API; the value header
and `src/compress/api.zig` are fixed in M3, the module is built after M5,
and it is not part of v0.1.

Why: smaller files, fewer bytes read and written (WAL, checkpoint,
backups), and faster reads whenever decompressing a value is cheaper than
reading it from disk (cold caches, slow disks, data sets larger than RAM).
It costs CPU on writes and on cache misses, and it helps little for small,
random or already-compressed data, so it is off by default and measured
before any default changes.

### Scope and configuration

- Off by default. A build without the module contains no compression code.
- Settings at three levels; the most specific one wins:
  - **Database**: a default codec and level chosen at creation or in the
    config (`compression=zstd:3` in the connection string), stored in the
    file.
  - **Table or collection**: `CREATE TABLE t (...) WITH (compression =
    'lz4')`; `ALTER TABLE ... SET (compression = ...)` applies to new writes
    only (for tables whose values carry the value header; see open question
    28).
  - **Value**: every stored value records whether it is compressed and with
    which codec, so values written under different settings coexist and
    changing a setting never forces a rewrite. The writer stores a value
    raw when compression does not save a configurable minimum.
- Only values are compressed. Keys never are: their byte order is the
  index order, and the key limit (`max_key_len`, 511 bytes) applies to
  the key as given.
- Codecs: `none`, `lz4`, `zstd` (with a level). Codecs are pluggable: each
  one is a module with a numeric codec id that is part of the file format.

### Module interface

Compression follows the same module model as engines and type packs:

1. **Build time**: `-Dcompress-lz4=true`, `-Dcompress-zstd=true`, both off
   by default.
2. **Open time**: the config or connection string enables a compiled-in
   codec; the module registry checks presence and API version.
3. **In the file**: the database records the codecs its data uses as
   required modules. Opening a file that uses `zstd` with a build that lacks
   it fails with an error naming the module instead of returning garbage.

The interface (`src/compress/api.zig`, versioned like
`src/storage/api.zig`): codec id and name, API version,
`maxCompressedLen(n)`, `compress(src, dst, level)` and `decompress(src,
dst)`, where `dst` has the exact expected length and any mismatch or
malformed input is an error, never a crash or an overrun. Zstd dictionaries
(trained per table) are a later option.

Dependencies (open question 20): the pinned Zig 0.17.1 standard library has
a Zstd decoder but no Zstd encoder and no LZ4, so the module builds the
reference C libraries from pinned sources in `build.zig.zon`, the way the
LMDB Engine builds LMDB 0.9.36. Unlike LMDB, which is compiled in by
default (`-Dlmdb`, default true), both codecs are off by default, and they
are declared as lazy dependencies so a default build does not fetch them.

1. **LZ4** first (BSD-2-Clause): small, fast, the default codec when
   compression is turned on.
2. **Zstd** second (BSD-3-Clause or GPLv2, used under BSD), as the pinned C
   library for both directions. Zig's standard Zstd decoder replaces the C
   decoder only if the benchmarks below show it is not slower.

### Where compression runs

One layer between the engines that own tables (storage-rel, later
storage-vector and storage-graph) and the storage API (`Store`, `Txn` and
`Cursor` in `src/storage/api.zig`):

- On write, the layer compresses the value and adds the value header, then
  calls `Txn.put`. On read, `Txn.get` and the cursor calls return the stored
  bytes, and the layer checks and decompresses them before handing them up.
- The storage engines never see a codec. The layer works the same over the
  LMDB Engine and the ZID Engine, and neither the ZID page format nor the
  LMDB file changes.
- Size limits apply to the stored bytes. On ZID, which has no overflow
  pages yet, a compressed value must fit `zid.maxEntrySize` with its header
  (`docs/storage.md`, *Limitations*); on LMDB values are limited only by the
  map size.

Page-level compression is dropped from the plan. The LMDB Engine, the
primary store, has no Zite pages and no page flags to mark a compressed
page, and on the ZID Engine it would save disk space only with a
page-mapping layer for variable-size pages or with hole punching.

### Value header

Every value of a table with compression carries a short header, written
before the stored bytes:

| Field | Proposed size | Meaning |
| --- | --- | --- |
| Codec id | 1 byte | 0 = stored raw, then one id per codec (`lz4`, `zstd`) |
| Original length | 4 bytes | Length after decompression; the decoder must produce exactly this many bytes (values stay under the 1 GiB limit of open question 23) |
| CRC-32C | 4 bytes | Over the stored bytes after the header, that is after compression |

The exact layout, byte order and any version bits are fixed in M3 with
`src/compress/api.zig`, before any file with compressed values exists. The
page header's flags byte (offset 5) stays reserved, as in
`docs/storage-format.md`: value-level compression does not use it.

### Checksums

Decided (open question 19): the CRC-32C in the value header covers the
bytes as stored, that is after compression. Corruption is then caught
before any decompressor sees the data (a decoder is attack surface for
damaged or hostile files), and the integrity check and backups can verify
values without the codec. LMDB 0.9 has no checksums of its own, so on the
LMDB Engine this is the only check on that data; on the ZID Engine the page
CRC-32C also covers the page that holds the value. Zstd's own content
checksum is turned off as redundant. Decoders still check the decompressed
length and get fuzz targets.

### WAL, LSN and recovery

- Values are compressed before `Txn.put`, so the ZID Engine's WAL frames
  already carry compressed values: fewer bytes appended and fsynced per
  commit.
- Recovery and checkpoint copy frames byte for byte and never decompress.
  The LSN lives in the uncompressed page header, so ordering does not
  change. The LMDB Engine has no WAL.
- Compressing only at checkpoint is dropped: it needs page-level
  compression, and with value-level compression the WAL already holds the
  stored bytes.
- Encryption, if it is ever added, runs after compression.

### Benchmarks

Codecs `none`, `lz4`, and `zstd` at levels 1, 3 and 9, on JSON or text-like
rows, numeric rows, random (incompressible) bytes and float vectors, over
both the LMDB Engine and the ZID Engine.

| Metric | How |
| --- | --- |
| Compression ratio | Logical bytes / file bytes; WAL bytes per commit (ZID) |
| CPU | User + system time per operation; ns per byte to compress and to decompress |
| Read latency | p50/p99 with a warm and with a cold cache |
| Write cost | Throughput and commit latency p50/p99 |
| File size | After load and after updates |
| Zstd decoder | Zig's standard decoder against the C library, ns per byte on the same frames (open question 20) |

They run in the M5 harness at the scale defined for the storage engine
study below.

### Milestones

M3, with the module system: the value header and `src/compress/api.zig`
are fixed, so later work does not break the file format. After M5: the
module is built as an optional module, LZ4 first and Zstd second, and
measured from the first day. It is not part of v0.1 and not in the v0.1
exit criteria.

## Storage engine: LMDB or a Zite engine

Status: decided 2026-12-12 (see *Decisions*): the LMDB Engine is the
primary key-value store and the ZID Engine (variant B1) the fallback,
behind one interface (#5, [storage.md](storage.md)). The study below is
kept as the record of how the choice was made; nothing above the storage
API may depend on which engine is in use.

### Option A: LMDB as the storage layer

| Area | What the study checks |
| --- | --- |
| Zig integration | LMDB is C (`mdb.c`, `midl.c`). Build it with `build.zig` from pinned sources in `build.zig.zon` and call it through `@cImport` or hand-written `extern` declarations; check cross-compilation for every CI target and for the C ABI build. |
| License | OpenLDAP Public License 2.8, a permissive BSD-style license. Expected to be compatible with shipping Zite under MIT as long as the OLDAP notice is kept in source and binary distributions; the owner confirms. |
| mmap and map size | The map size is set when the environment opens and can only grow while no transaction is active; a full map fails writes (`MDB_MAP_FULL`). Needs a growth policy. I/O errors on mapped pages arrive as signals (SIGBUS) or Windows exceptions. On 32-bit targets the address space caps the database well below 4 GB (see open question 2). |
| Write amplification and file growth | Copy-on-write rewrites every page on the root-to-leaf path on each commit, plus a meta page, with two fsyncs per durable commit. Freed pages are reused only once no reader can see them, so long-lived readers grow the file, and the file never shrinks without a compacting copy. Measure bytes written per logical byte. |
| Platforms | Linux, macOS and Windows (also BSD, Android, iOS). Check file preallocation and growth on Windows, and network or unusual file systems. |
| Fit with Zite | LMDB has no WAL: it replaces Zite's pager, WAL and page format. All engines (storage-rel, storage-vector, storage-graph) become named databases in one LMDB environment, which keeps one atomic transaction across engines. Lost or to be rebuilt on top: per-page CRC-32C checksums and page-number checks (LMDB 0.9 has none), page-level compression, Zite's file header and required-modules record, the fault-injecting file layer and its crash tests, and control of the format. Keys are limited to 511 bytes by default (dupsort values too). HNSW graphs and adjacency lists sit on key/value pairs instead of engine-owned pages. |
| Dependency policy | A C dependency in the core: pinned version, listed in `docs/toolchain.md`, upgraded in dedicated PRs. |

### Option B: a Zite engine as a full alternative to LMDB

It must provide:

- **Cursors**: seek (exact and greater-or-equal), next, prev, first, last,
  bounded ranges; a cursor stays valid across its own transaction's writes.
- **Transactions, including nested ones**: one writer; child transactions
  as savepoints, built as a stack of dirty-page overlays merged into the
  parent on commit and dropped on abort. They also back SQL `SAVEPOINT`.
- **MVCC readers**: one writer and many snapshot readers (decided
  2026-12-12).
- **Several named databases in one file**: a catalog tree mapping names to
  root pages, one tree per table, index or collection, all inside one
  atomic transaction.
- **A dupsort equivalent** (several sorted values per key). Proposed:
  composite keys (key followed by value) in the same tree first, which
  non-unique secondary indexes need anyway; sub-trees per key only if
  benchmarks ask for them.
- **Range scans** (already planned in M1).
- **Hot copy and backup**: a consistent copy taken from a reader snapshot
  while the writer continues (see *Backup* under *Other gaps*).

Design variants to compare (open question 16):

| Variant | For | Against |
| --- | --- | --- |
| B1: page cache + WAL (the current design, like SQLite in WAL mode) | Sequential WAL appends and one fsync per commit; group commit; checksums and page-level compression fit naturally; memory bounded by the cache size; one WAL shared by all engines | Pages written twice (WAL, then checkpoint); readers find pages through the WAL index; checkpoint pauses; the WAL grows while old readers are open |
| B2: mmap reads + copy-on-write B+tree (like LMDB) | Zero-copy reads; no checkpoint; simple recovery (latest valid meta page); no double write | Whole path rewritten per commit; two fsyncs per durable commit; file growth with long readers; I/O errors arrive as signals; the OS owns the page cache; zero-copy reads conflict with page-level compression, encryption and checksum-on-read; 32-bit limits |

A hybrid (B1 with an mmap read path for the main file) is worth one
benchmark run as well.

### Selection criterion

The option that is faster and uses fewer resources (CPU, RAM, disk I/O,
file size) under matching durability settings wins. Proposed rule (open
question 15): an option wins if, at both 10 M and 50 M keys, it leads on
most decisive metrics and is no more than 10 % behind on any of them;
otherwise the owner decides from the published table, weighing what option
A gives up (checksums, page-level compression, control of the format).

### Benchmarks required before the decision

Only large-scale runs count:

- at least 2 GB of data per run;
- 10 M and 50 M keys;
- realistic key and value sizes. Proposed profiles:

| Profile | Keys | Values | Data at 10 M / 50 M keys |
| --- | --- | --- | --- |
| S | 16 B (u64 + random suffix) | 200 B | ≈ 2.2 GB / 10.8 GB |
| M | 24–40 B, text-like | 100–1000 B, mean ≈ 400 B | ≈ 4.3 GB / 21.6 GB |
| L (supplementary: overflow, compression) | 16 B | 8 KiB | ≈ 4.1 GB at 500 K keys |

Each profile also runs once with the data set larger than the memory
available to the process (a cgroup limit on Linux), so cache misses are
measured and not only warm-cache speed.

Decisive metrics:

| Area | Measurement |
| --- | --- |
| Writes | Sequential and random key order; batched (bulk load in one transaction, and 1,000 writes per transaction) and one transaction per write on a preloaded database; throughput and commit latency p50/p99 |
| Random reads | Point lookups of present and missing keys; throughput with one and with N reader threads; latency p50/p99 |
| Cursor | Full scan (keys/s and MB/s); range scans of 100 and 10,000 keys from random start keys |
| Memory | Peak RSS and page cache use (cgroup memory statistics), counting mapped pages on every side so the comparison is fair |
| File size | After load, after 50 % random updates and deletes, and after compaction; bytes written per logical byte (write amplification) |

CPU time per operation (user + system) is recorded with every run.

Comparisons use matching durability. Proposed mapping (open question 17),
with each row's real guarantee verified and written down by the study:

| Zite | LMDB | SQLite (WAL mode) | RocksDB |
| --- | --- | --- | --- |
| `full` | default flags (sync on commit) | `synchronous=FULL` | WAL on, `sync=true` per write |
| `normal` | `MDB_NOMETASYNC` | `synchronous=NORMAL` | WAL on, `sync=false`, WAL synced periodically |
| `off` | `MDB_NOSYNC` | `synchronous=OFF` | WAL on, `sync=false`, never synced |

- LMDB at every scale; SQLite where it fits (a `WITHOUT ROWID` key/value
  table); RocksDB with documented options (block cache equal to the other
  engines' cache budget, compression off unless the run is about
  compression).
- Same machine, file system and memory budget for every engine; caches
  dropped before cold runs.

Deliverables:

- Reproducible scripts: Python orchestration (data sets generated from a
  fixed seed; environment captured: CPU, kernel, file system, library
  versions, build flags) driving thin native drivers per engine (Zig for
  Zite and LMDB, the C API for SQLite, C++ for RocksDB) so binding overhead
  does not skew the results.
- Results committed as raw JSON per run plus a Markdown table generated
  from it.
- The decision recorded in the *Decisions* table with a link to the
  results.

LMDB, RocksDB and SQLite are benchmark-only dependencies here: pinned in
the benchmark setup, listed in `docs/toolchain.md`, and not linked into
Zite unless option A wins.

### Milestone

The study runs during M1, alongside `m1/wal` and `m1/btree` (option B needs
them to exist), as its own PR (proposed branch `m1/engine-study`). The
decision is needed before M2 builds on the storage layer and at the latest
before M3 freezes the storage API.

## LMDB feature comparison

| LMDB feature | Zite plan status | Milestone |
| --- | --- | --- |
| mmap B+tree | Done: the LMDB Engine (primary) is LMDB's mmap B+tree. The ZID Engine (fallback) reads clean pages from a read-only map of the main file, on top of its page cache (`Config.mmap_reads`). | M1 (#5) |
| Copy-on-write MVCC | Through the LMDB Engine. The ZID Engine keeps the WAL design: snapshots come from the WAL and main-file pages are updated in place at checkpoint. Snapshot readers running beside a writer are not wired into the storage interface yet. | M1 (#5); readers M1–M2 |
| One writer, many readers | Planned (decided 2026-12-12). | M1–M2 |
| Crash safety without a WAL | Through the LMDB Engine. The ZID Engine gets atomic commits and crash recovery from the WAL plus per-page checksums. | M1 (#4, #5) |
| Nested transactions | Not in the plan yet. Proposed as savepoints (child dirty-page overlays) that also back SQL `SAVEPOINT`. | M2 |
| Named databases | Partly: one file holds many tables and indexes through the catalog. A catalog tree of named B+trees is proposed for option B. | M1 (`m1/btree`) – M2 (catalog) |
| dupsort | Not planned as such. Proposed through composite keys in storage-rel (needed for non-unique secondary indexes). | M1–M2 |
| Cursors | Part of the storage interface (`src/storage/api.zig`): first, last, seek (≥), next, prev and half-open ranges. `src/storage/conformance_test.zig` checks them on both engines, including byte order, seek edges, and position after inserts and deletes in the same transaction. After a call returns null the position is unspecified. | M1 |
| Environment and map size limits | The LMDB Engine has a fixed map size set at open (`Config.map_size`, default 64 GiB of address space), which caps the database size. The ZID Engine has no map size. Zite's own limits (page count, key and value size, cache size) are listed under *Limits and resource settings*. | M1 (#5)–M3 |
| Hot backup (`mdb_env_copy`) | Not in the plan yet. Proposed as an online copy from a reader snapshot (see *Backup*). | M2 (primitive), M4 (API) |

## Other gaps

Each item gives a proposal and the milestone it belongs to; the decisions
the owner must take are open questions below.

### Backup: hot copy, dump, export

Proposal (open question 24):

- **Hot copy**: copy every page of a reader snapshot into a new file while
  the writer keeps going, then sync it (like `sqlite3_backup` and
  `mdb_env_copy`). A compacting variant skips free pages and doubles as
  vacuum. Pager primitive in M2 (once snapshot readers exist); Zig and C API
  in M4.
- **Dump**: a SQL text dump (`CREATE` and `INSERT` statements) that does not
  depend on the file format, so it is also the migration path before v1.0.
  It needs a command-line tool, which the plan does not have yet; proposed:
  a small `zite` CLI in M4.
- **Export**: CSV and JSON per table or per query (for example
  `COPY ... TO`), M4 or later.
- Tests: a backup taken during concurrent writes opens and passes the
  integrity check; dump and restore round-trips.

### Vacuum and compaction

Today the freelist never shrinks the file and spends one page per free page
(see the `m1/pager` limitations). Proposal (open question 25):

- Truncate trailing free pages at checkpoint: cheap and automatic; an M1
  follow-up after `m1/wal`.
- A compact freelist (trunk pages that list many free pages) before files
  get large; M1–M2.
- `VACUUM` and `VACUUM INTO 'file'`: rewrite live pages into a new, compact
  file (sharing code with the compacting hot copy) and replace the old file
  atomically; M2–M4.
- Benchmarks report file size before and after compaction.

### File format migration

Before v1.0 the format version must match exactly (adopted provisionally in
`m1/pager`). Proposal (open question 22):

- Before v1.0: dump and restore is the supported way to move between
  versions, and release notes say when the format changed.
- Before compression, encryption or other optional on-disk features land
  (M3): feature flags in the header in three sets, *compatible* (old builds
  may open the file), *read-only compatible* (old builds may open it
  read-only) and *incompatible* (old builds must refuse it), next to the
  required-modules record.
- From v1.0: in-place upgrades for metadata-only changes, an offline
  `zite migrate` for incompatible ones, and a committed corpus of database
  files from every released format version that each build must open (or
  refuse cleanly).

### Encryption at rest

Proposal (open question 21): a non-goal for v0.1, added to the
architecture's non-goals once confirmed, with one format hook reserved now:
a per-database number of reserved bytes at the end of every page, chosen at
creation (like SQLite's reserved space). A later optional module could then
add page-level authenticated encryption (AES-256-GCM or XChaCha20-Poly1305,
nonce derived from page number and LSN, tag in the reserved bytes, key
passed at open time and never stored in the file), applied after
compression, without a format break.

### Large values and overflow pages

Not in the plan yet, and storage-rel needs it from its first version: a
`vector(768)` of float32 is 3 KiB, most of a 4 KiB page. Proposal (open
question 23), in `m1/btree`:

- A value above a threshold (proposed: chosen so a leaf always holds at
  least four cells) keeps a prefix in the leaf and moves the rest to a chain
  of overflow pages, a new page type with the normal header, checksum and
  LSN. Contiguous runs of pages (as LMDB does) are an alternative to
  measure.
- Until overflow pages land, an oversized value fails with a named error.
- Interactions: compression compresses the whole value before it is split;
  vacuum and the integrity check walk overflow chains; deleting a row frees
  its chain.

### Limits and resource settings

| Setting or limit | Proposal | Milestone |
| --- | --- | --- |
| Page cache size | Configurable in bytes (`cache_size=64MiB`) as well as in pages. Today `Options.cache_pages` defaults to 1024 pages (4 MiB), probably too small as a default. | M1; connection string in M3 |
| Maximum database size | 2^32 pages (u32 page numbers): 16 TiB with 4 KiB pages, 256 TiB with 64 KiB pages | M1 (documented) |
| Maximum key size | Small enough that a leaf holds at least four keys (about 1 KiB with 4 KiB pages) | M1 (`m1/btree`) |
| Maximum value size | 1 GiB (like PostgreSQL), through overflow pages | M1 (`m1/btree`) |
| WAL size | Auto-checkpoint threshold, and a hard cap with a clear error | M1 (`m1/wal`) |
| Readers | Maximum number of concurrent snapshot readers, if reader slots are fixed | M1–M2 |
| Query memory | Memory limit for sorts and hash joins before they spill | M2 |

Key and value limits are part of open question 23. All limits are
documented in one place (`docs/limits.md`), enforced with named errors and
tested at the boundary.

### Observability

Proposal (open question 26):

- **Counters**: pages read and written; cache hits, misses and evictions;
  WAL frames and bytes; fsyncs; checkpoints and their duration; commits and
  rollbacks; active readers and the age of the oldest snapshot (which drives
  WAL growth); compression ratio when enabled. Cheap enough to stay on in
  release builds. Pager counters in M1 (the benchmarks need them), engine
  and SQL counters in M2.
- **Access**: a stats struct in the Zig driver and `zite_stats()` in the C
  ABI (M4); a SQL view (for example `zite_stats`) in M2–M3.
- **Logs**: the library never writes to stdout or stderr. It calls an
  optional log callback with a level and a message (M4). Statement tracing
  hooks come later.

### Integrity check

Proposal (open question 27): a check like SQLite's `PRAGMA
integrity_check`, run on a read snapshot so it works on a live database.

- Quick mode: every page's checksum and page number.
- Full mode: the freelist chain (no cycles, length matches the header);
  every page reachable exactly once (from a tree root, an overflow chain or
  the freelist); B+tree invariants (key order, balanced depth, separator
  keys); index entries match table rows; catalog consistency.
- Page-level checks in M1 (every crash test ends with one), structural
  checks in `m1/btree`, index and catalog checks in M2, exposed through the
  driver, the C ABI and SQL in M4.

### Benchmarks against LMDB and RocksDB in M5

M5 compares only against SQLite today. Proposal (the lines added to M5
above): LMDB and RocksDB become key/value baselines with the durability
mapping and scale rules of the storage engine study, reusing its scripts;
SQLite stays the SQL-level baseline. Milestone: M5, where the study's
scripts become the start of the harness.

## Open design questions

These need the owner's input. Each lists a proposal; the milestone in
brackets is the latest point the decision is needed.

Resolved questions move to *Decisions* below.

1. **Multi-process access** [M1]. Must two processes be able to open the same
   file at once (like SQLite), or is one process per file acceptable for
   v0.1? Multi-process needs shared-memory WAL index and file locks on every
   platform.
2. **Supported platforms** [M1]. CI covers Linux and macOS. Is Windows a
   v0.1 target? It affects the OS layer and fsync/locking semantics. Are
   32-bit and big-endian targets in scope?
3. **File format stability** [M1]. Adopted provisionally in `m1/pager`: no on-disk compatibility
   promise before v1.0; a format version in the header that refuses
   unknown versions.
4. **Default page size** [M1]. Adopted provisionally in `m1/pager`: 4 KiB, configurable at creation.
5. **SQL dialect baseline** [M2]. Which PostgreSQL version's semantics do we
   follow where they differ (e.g. integer division, NULL ordering, string
   comparison and collation)? Is collation support (ICU) in scope, given it
   would add a large dependency?
6. **Default synchronous level** [M2]. Proposed `full` as default (safe),
   with `normal` available; benchmarks report both.
7. **Connection string format** [M3]. Proposed URI style
   (`file:path?modules=rel,vector&synchronous=normal`), mirroring SQLite URIs.
8. **Minimum Zig version policy** [M4]. Zig is pre-1.0 and breaks APIs every
   release. Proposed: pin one Zig version; upgrade in dedicated PRs.
9. **Benchmark machine** [M5]. GitHub-hosted runners are noisy. Do we have
   a dedicated machine for published numbers, with CI runners used only for
   regression trends?
10. **Benchmark “win” threshold** [M5]. What margin counts as beating SQLite
   (e.g. ≥ 10% on throughput and not worse p99)? Which SQLite version and
   compile options are the baseline?
11. **sqlite-compat file support** [M8]. Is read-only import enough for v0.1,
   or is read-write of SQLite files required?
12. **Branding and package names** [M4]. Crate names `zite`/`zite-sys` on
   crates.io, header `zite.h`; are those names available and approved?
13. **Repository visibility and release cadence**. The repo is public now;
   when do we tag v0.0.x pre-releases?
14. **Storage engine: LMDB or a Zite engine** [end of M1, before M2].
   Proposed: keep building the current design (variant B1) while the study
   runs and decide only from the large-scale benchmark results; record the
   choice and the results in *Decisions*. Resolved 2026-12-12: see
   *Decisions*.
15. **Engine selection rule** [M1, before the study's runs]. Proposed: an
   option wins if it leads on most decisive metrics at both 10 M and 50 M
   keys and is no more than 10 % behind on any; otherwise the owner decides
   from the table. Is 10 % the right margin, and do non-performance factors
   (checksums, compression, control of the format) count?
16. **Own-engine variant** [M1, during the study]. Proposed: benchmark B1
   (WAL + page cache) and B1 with an mmap read path; prototype B2
   (copy-on-write) only if B1 loses to LMDB on reads by more than the
   margin of question 15.
17. **Comparison settings** [M1 for the study, M5 for published reports].
   Proposed: the durability mapping in the storage engine study; the latest
   LMDB 0.9.x and RocksDB releases and the M5 SQLite baseline version;
   RocksDB compression off unless the run is about compression. Is the
   benchmark machine of question 9 available for the study?
18. **Compression unit and schedule** [M3]. Proposed: large and inline
   values first; page-level compression only if benchmarks justify a
   page-mapping layer; interface in M3, implementation after M5. Is
   compression in scope for v0.1 at all? Resolved 2026-12-13: values only,
   in one layer above the storage API; page-level compression dropped; not
   in v0.1. See *Decisions*.
19. **Checksums and WAL with compression** [M3]. Proposed: CRC-32C over the
   stored (compressed) bytes; WAL frames carry compressed images; compare
   with compress-at-checkpoint in benchmarks. Resolved 2026-12-13: CRC-32C
   over the stored bytes, in the value header; compress-at-checkpoint
   dropped. See *Decisions*.
20. **Codec dependencies** [M3]. Proposed: LZ4 and Zstd C sources pinned in
   `build.zig.zon`, both off by default; Zig's standard Zstd decoder only if
   it matches the C library's speed. Resolved 2026-12-13: LZ4 first, Zstd
   second; Zig's Zstd decoder only if it is not slower. See *Decisions*.
21. **Encryption at rest** [M3]. Proposed: a non-goal for v0.1; reserve
   per-page bytes now so a module can add it later without a format break.
22. **Format migration and feature flags** [M3]. Proposed: dump and restore
   before v1.0; compatible, read-only-compatible and incompatible feature
   flags in the header from M3; in-place upgrades and a corpus of old files
   from v1.0.
23. **Overflow pages and size limits** [M1, `m1/btree`]. Proposed: overflow
   chains with a threshold that keeps at least four cells per leaf; maximum
   key about a quarter of the page payload; maximum value 1 GiB; at most
   2^32 pages.
24. **Backup, dump and a CLI** [M4]. Proposed: hot copy from a reader
   snapshot (pager primitive in M2, API in M4), a SQL text dump, and a small
   `zite` CLI in M4 to run them. Is a CLI in scope for v0.1?
25. **Vacuum** [M2]. Proposed: automatic truncation of trailing free pages
   at checkpoint; explicit `VACUUM` and `VACUUM INTO` for full compaction;
   no automatic full vacuum.
26. **Observability surface** [M4]. Proposed: always-on counters, a stats
   struct and `zite_stats()`, a SQL stats view and a log callback; the
   library itself prints nothing.
27. **Integrity check surface** [M4]. Proposed: quick and full modes, run
   online on a snapshot, available from the driver, the C ABI and SQL.
28. **Value header on tables without compression** [M3]. Proposed: a table
   carries the value header on every value from its creation whenever a
   database or table compression setting exists, and the catalog records
   that; `ALTER TABLE ... SET (compression = ...)` on a table without
   headers rewrites the table, like `VACUUM`. The alternative is a header on
   every value of every table, which costs about 9 bytes per value even
   when compression is never used, but gives LMDB tables a value checksum.

## Decisions

| Date | Decision | Notes |
| --- | --- | --- |
| 2026-12-12 | License: MIT | Confirmed by the owner on PR #1. |
| 2026-12-12 | Storage: LMDB Engine is the primary key-value store; the ZID Engine (own B+tree over the pager and WAL) is the fallback, behind one interface | Owner decision after the LMDB vs own-engine study. LMDB 0.9.36 is the only new dependency. Benchmarks in bench/results. |
| 2026-12-12 | Concurrency: single writer, many snapshot readers over a shared WAL | Confirmed by the owner on PR #1. Row-level MVCC with concurrent writers stays possible later behind the same storage API. |
| 2026-12-13 | Compression: values only, in one engine-neutral layer above `Store`/`Txn`, with a value header (codec id, original length, CRC-32C over the stored bytes); page-level compression dropped; LZ4 first, Zstd second | Owner decision on open questions 18–20. The value header and `src/compress/api.zig` are fixed in M3; the module is built after M5 and is not in v0.1. Codecs are pinned C sources in `build.zig.zon`, off by default; Zig's standard Zstd decoder only if benchmarks show it is not slower. |

## Risks

| # | Risk | Impact | Mitigation |
| --- | --- | --- | --- |
| 1 | Scope: SQL engine + three storage engines + compat layer + bindings is years of work for a small team | Milestones slip; quality drops | Small PRs; strict milestone scope; v0.1 exit criteria above; defer window functions, Swift/Kotlin, read-write SQLite files |
| 2 | Beating SQLite is hard: it is extremely tuned and its benchmarks are well known | Success criterion not met | Benchmark harness early (M5) so every later PR is measured; pick workloads where design differences help (bulk insert batching, vector, graph); report losses honestly |
| 3 | Durability bugs (fsync ordering, torn writes, recovery) | Data loss, the worst outcome for a database | Fault-injecting file layer from M1; crash and power-loss tests in CI; checksums on every page and WAL frame |
| 4 | Zig is pre-1.0; std and build APIs change every release | Upgrade churn, broken builds | Pin one Zig version; isolate OS/std usage in `src/os`; upgrade in dedicated PRs |
| 5 | Unfair benchmark comparisons (different durability, page cache sizes, compile flags) | Misleading claims | Commit all pragmas and build flags; same machine; publish raw JSON; document methodology |
| 6 | C ABI churn once wrappers exist | Breaks Rust/C++/Python users | ABI version macro; committed symbol list checked in CI; deprecate before removing |
| 7 | SQLite compatibility leaking into core | Core complexity, violates the zero-compat-paths rule | Compat lives in its own module behind generic dialect hooks; a CI build with the module off checks that no compat symbols are linked |
| 8 | HNSW and graph engines need very different storage layouts from B+trees | Engine API too narrow or too leaky | Design the storage API in M1 with vector and graph needs listed; allow revision before M3 freezes it |
| 9 | Coverage target (85%) hard to reach for I/O error paths | Target missed | Fault injection makes error paths testable; measure coverage from M1 |
| 10 | CI cost and time (matrix × crash tests × bindings × benchmarks) | Slow feedback | Split fast PR checks from nightly heavy jobs; cache toolchains via mise |
| 11 | Licensing of third-party corpora (SQLite sqllogictest, TPC-C-like workloads) | Legal issues | SQLite's corpus is public domain; write our own TPC-C-like workload rather than copying the spec's text or kits |
| 12 | The storage engine decision comes after code above the pager depends on it | Rework in M2 and later | Run the study during M1; keep everything above the storage API engine-neutral; decide before M2 (open question 14) |
| 13 | Adopting LMDB drops properties the current design relies on (per-page checksums, page-level compression, the fault-injecting file layer, control of the format) | Weaker corruption detection; features rebuilt on top | The study lists each loss explicitly; the selection rule weighs them (open question 15) |
| 14 | Large-scale benchmarks (≥ 2 GB, 50 M keys) do not fit CI runners | Results not reproducible, or never rerun | Scripted setup on the benchmark machine (open question 9); environment captured in every result; a scaled-down smoke run in CI |
| 15 | Decompressors are attack surface for damaged or hostile files | Crashes or memory errors on bad input | Checksum before decompressing, exact length checks, a fuzz target per codec |
