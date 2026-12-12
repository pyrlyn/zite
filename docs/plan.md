# Zite plan

This is the roadmap for Zite up to v0.1: the milestones, the decisions still
open, and the risks. It changes by pull request like any other file; each
milestone PR updates its own section (status, scope changes, what slipped).

The architecture these milestones build is described in
[architecture.md](architecture.md).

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
| `m1/wal` | WAL frames, commit records, WAL index, checkpoint, recovery, atomic commits, crash tests | ◐ in review |
| `m1/storage-api` | `src/storage/api.zig` key-value storage interface; LMDB Engine (primary) and ZID Engine (fallback B+tree over the pager); conformance suite; storage benchmark (docs/storage.md); ZID speed round 2: memory-mapped reads, verify-once checksums, buffered log writes, coalesced checkpoints. Open: ZID overflow pages, page merge on delete, faster page checksums | ◐ in review |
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

## Decisions

| Date | Decision | Notes |
| --- | --- | --- |
| 2026-12-12 | License: MIT | Confirmed by the owner on PR #1. |
| 2026-12-12 | Storage: LMDB Engine is the primary key-value store; the ZID Engine (own B+tree over the pager and WAL) is the fallback, behind one interface | Owner decision after the LMDB vs own-engine study. LMDB 0.9.36 is the only new dependency. Benchmarks in bench/results. |
| 2026-12-12 | Concurrency: single writer, many snapshot readers over a shared WAL | Confirmed by the owner on PR #1. Row-level MVCC with concurrent writers stays possible later behind the same storage API. |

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
