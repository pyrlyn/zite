---
title: Storage layer
tags:
  - zite
  - reference
---

# Storage layer

Zite stores ordered key-value data through one interface,
src/storage/api.zig, with two interchangeable engines:

| Engine | Source | Role |
| --- | --- | --- |
| **LMDB Engine** | src/storage/lmdb.zig over liblmdb 0.9.36 | Primary engine (default) |
| **ZID Engine** | src/storage/zid.zig over src/pager (pager + WAL) | Fallback engine, Zite's own B+tree |

Code above the storage layer only uses Store, Txn and Cursor. Switching
engines is a config value; nothing else changes.

## How it works

    Store.open(Config) -> Store            union(EngineKind) { lmdb, zid }
    Store.begin(.read | .write) -> Txn
    Txn.get(key) -> ?[]const u8            Txn.put(key, value)
    Txn.delete(key) -> bool                Txn.cursor() -> Cursor
    Txn.checkIntegrity(allocator) -> u64   entries, or error.Corrupt
    Txn.commit()  /  Txn.abort()
    Cursor.first/last/seek(key >=)/next/prev -> ?Entry, Cursor.close()
    Range{ .cursor, .start, .end }.next()  half-open [start, end)

Store, Txn and Cursor are tagged unions; each call is a switch on the
engine tag, so there is no vtable and no allocation per call. Tables and
indexes are built on this interface as [[storage-rel|storage-rel trees]].

Contract shared by both engines (enforced by src/storage/conformance_test.zig):

- Keys: 1 to 511 bytes (max_key_len), ordered bytewise.
- One write transaction at a time; a second begin(.write) returns
  TransactionActive. Any number of read transactions may be open next to it
  (LMDB: up to 126). Each sees the last commit before its begin until it
  ends.
- Calls on one store must not overlap: the store takes no lock, so a program
  with several threads has to serialize them.
- Slices returned by get and cursor moves stay valid until the next call on
  the same transaction or cursor, or until the transaction ends.
- Close every cursor before commit or abort (commit returns CursorsOpen).
- A cursor in a write transaction keeps its place across put and delete.
- next/prev on a fresh cursor behave like first/last. After a move returns
  null, seek again before moving.
- DatabaseLocked means that another opener holds the lock (EAGAIN on every
  system). Deadlock is separate (EDEADLK, LMDB Engine only): waiting for the
  lock would never end.
- Durability.full: commit returns after the data is on stable storage.
  normal: atomic, recent commits may be lost on power loss. off: no syncs.

### LMDB Engine

One unnamed LMDB database per environment, opened with MDB_NOSUBDIR
(files: path and path-lock), MDB_NOTLS and MDB_NORDAHEAD. Durability maps
to LMDB flags: full = default, normal = MDB_NOMETASYNC, off = MDB_NOSYNC.
Config.map_size (default 64 GiB of address space) caps the database size.

LMDB is fetched by the Zig package manager from the official LMDB
repository mirror (github.com/LMDB/lmdb, tag LMDB_0.9.36), pinned by hash in
build.zig.zon, and compiled from C (mdb.c, midl.c). License: OpenLDAP
Public License 2.8 (permissive, MIT-compatible for distribution; its
notice must ship with binaries).

### ZID Engine

A B+tree built on the existing pager: pages, checksums, the write-ahead
log, atomic commits and crash recovery all come from src/pager. The tree
uses slotted pages (cell offsets at the front, cells growing from the
end), word-at-a-time key comparison, and an append-friendly split taken
from the benchmark prototype: a key added past the end of the rightmost
leaf starts a new page, so sequential loads produce full pages. Page 1
holds the root, height and entry count. Files: path and path-wal; close
checkpoints the log into the main file.

A delete that leaves a page less than a quarter full merges it with a
neighbour under the same parent if both fit on one page, and does the same
for the branches above. A leaf that becomes empty is always freed. Of two
merged pages the one nearer to the start of the file stays, and a checkpoint
cuts the free pages at the end of the file off. This is always on and has no
setting.

Speed features (round 2):

- Memory-mapped reads. Read transactions get pages straight from a
  read-only map of the main file (Pager.getSnapshot): no copy, no cache
  frame, no system call. Pages newer in the log and pages past the map go
  through the cache for snapshots. Write transactions always use the
  writer's cache. Turn it off with Config.mmap_reads = false.
- Verify once. A page's checksum is checked the first time it is read
  from the main file after open, not on every cache fill or map access. A
  checkpoint that rewrites a page clears its mark, so the new bytes are
  checked on their next read. Log frames are checked on every read.
- Buffered log writes. A transaction's frames are collected and written
  64 at a time; commit and sync flush. Checkpoints copy pages in page
  order with one write per run of consecutive pages, and run every 65 536
  frames by default (Config.autocheckpoint_frames).
- Page size. Config.page_size picks 512 B to 64 KiB at creation. 8 KiB
  pages measured fastest for 1 KiB values (more entries per page); 4 KiB
  stays the default. The cache is sized in bytes (64 MiB by default) so a
  larger page size does not grow memory.

Speed features (round 3):

- Interleaved CRC-32C. On ARMv8 with the CRC extension the page checksum
  runs three independent CRC32C instruction chains over consecutive
  256-byte blocks and joins them with compile-time shift tables (feeding
  zero bytes is linear in the CRC register). Same polynomial and same
  values as before: no file-format change. Other targets use the standard
  library's CRC-32C. Tests compare every length and split with the
  reference implementation.
- Map-backed cache fills. A cache miss inside a write transaction copies
  the page from the main-file map instead of calling pread. Costs resident
  memory: the touched part of the file counts toward RSS during a load
  (still well under LMDB's, which maps and dirties the whole file). With
  Config.mmap_reads = false there is no map and misses use pread.
- Cursors in read transactions no longer copy each key for a possible
  re-seek; only write transactions can change the tree under a cursor.

A put that fails after it has begun to change the tree (an I/O error in the
middle of a page split) spoils its write transaction: every later read,
write and check in it returns StorageFailure, and so does commit, which
rolls back. The committed data stays as it was. A put that fails before it
has changed anything, with ValueTooLarge for example, leaves the
transaction usable.

Store.openFiles opens a ZID database on vfs.File values the caller owns, in
place of a path. The crash tests run on in-memory files this way.

### Integrity check

Txn.checkIntegrity checks the whole store as the transaction sees it, in a
read or a write transaction, and returns the number of entries. It reads
every page and fails with error.Corrupt.

| Check | LMDB Engine | ZID Engine |
| --- | --- | --- |
| A forward and a backward scan find strictly ordered keys of a valid length | yes | yes |
| Both scans find as many entries as the engine counts | yes | yes |
| Checksum, page number and type of every page | no | yes |
| Cells of a node lie in its cell area, do not overlap and add up with the dead bytes | no | yes |
| Keys stay between the separators above them; all leaves are at one depth | no | yes |
| The freelist has the length in the header; every page is reachable exactly once | no | yes |

LMDB has no checksums and no public function that checks its pages, hence
the difference. On ZID, src/storage/zid_check.zig does the page checks with
its own reader of the nodes, which trusts nothing on a page;
Txn.checkStructure of the ZID Engine returns the exact problem
(zid_check.Problem) and page counts. A page this process has verified since
the open is not hashed again, so the check finds damage in the file most
reliably right after an open.

The check walks the tree by recursion and needs memory for one page per level,
and one bit per page of the file.

## Picking a backend

- Build time: -Dlmdb=false removes the LMDB Engine (no C code, no libc);
  -Ddefault-engine=lmdb|zid sets the default (lmdb unless LMDB is off).
- Open time: Config.engine = .lmdb or .zid. Opening an engine that is not
  compiled in returns EngineNotCompiled.
- A database file belongs to the engine that created it; the formats are
  different and there is no conversion yet.

## How to test

    mise run test                     # every unit test, both engines
    zig build test -Dlmdb=false       # ZID Engine only
    zig build bench && python3 bench/run_storage_bench.py --runs 3

The conformance suite runs every test against each compiled-in engine:
basic put/get/overwrite/delete, abort vs commit across reopen, a 20 000-key
model check (point reads, forward and backward scans, seeks, ranges, a
deleted third of the keys) with a 64-page ZID cache to force eviction, and
cursor stability across writes. Edge cases: unsigned byte order (`0x00`,
`0xff`, prefixes), empty values, the key length limit on every operation,
cursors on an empty store, fresh-cursor `next`/`prev`, seeks that hit,
fall between keys or run past the end, deletes ahead of a cursor, draining
a store while iterating, and twelve range bound shapes.

ZID reopen and crash checks (in src/storage/zid.zig): a meta page with an
unknown format version or magic, and a meta page garbled on disk, are
refused on reopen with error.Corrupt; a log whose last frame is torn (a
power loss during the last write, simulated by snapshotting the main file
and the log before close checkpoints, then cutting the log's tail) reopens
with every earlier commit, drops the torn transaction as a whole, accepts
new writes and survives a second reopen. The pager-level power-loss
scenarios with fault injection are in src/pager/recovery_test.zig, the same
kind of scenarios for whole trees in src/storage/rel/crash_test.zig
([[storage-rel#How to test]]). The crash tests of the storage layer end with
the integrity check; tests in src/storage/zid_check.zig damage a database in
every way the check knows and expect it to name the damage.

ZID space checks (in src/storage/zid.zig): random puts and deletes with keys
of very different lengths, at the smallest cache and with open cursors, while
a walk over the whole tree checks key order, separators, depth, the absence of
empty leaves, and that every page is either in the tree or on the freelist;
the file shrinks after deletes; an empty leaf that is an only child; and a
neighbour page that cannot be read.

## Limitations

- ZID: no overflow pages yet: key + value must fit a third of a page (about
  1.3 KiB at 4 KiB pages, 2.7 KiB at 8 KiB; see zid.maxEntrySize). Use a
  larger page size for bigger values.
- ZID gives space back only from the end of the file. A free page before the
  last page in use stays in the file for later writes, and a delete moves no
  entries unless a page is less than a quarter full and fits into a
  neighbour. A full rebuild (VACUUM) is planned separately.
- LMDB: the file never shrinks; freed pages are reused.
- ZID with memory-mapped reads: pages a read transaction touches count as
  resident memory, as with LMDB, so a full scan's peak RSS approaches the
  file size (still about half of LMDB's, since the file is about half the
  size). These are clean, reclaimable file pages. Set mmap_reads = false to
  keep RSS at the 64 MiB cache, at a lower scan speed. Pages read from
  the log, or with the map off, go to a second cache of up to the same size.
- ZID: single process, and one thread at a time (see the contract above). No
  checkpoint runs while a read transaction is open, so the log grows until a
  commit finds no reader; a program whose reads always overlap never
  checkpoints.
- LMDB: map size is fixed at open; values are limited only by the map.
- ZID fault injection at the storage level runs on in-memory files
  (MemFile); on real files there is one torn-log scenario. LMDB does its own
  I/O, so no faults are injected there.
- The integrity check is a library call; it is not wired to a tool or to SQL
  yet (open question 27 in the plan).
- The interface has no named sub-databases, duplicate keys or nested
  transactions yet; compression is a separate optional module (plan).
