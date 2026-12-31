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
    Txn.commit()  /  Txn.abort()
    Cursor.first/last/seek(key >=)/next/prev -> ?Entry, Cursor.close()
    Range{ .cursor, .start, .end }.next()  half-open [start, end)

Store, Txn and Cursor are tagged unions; each call is a switch on the
engine tag, so there is no vtable and no allocation per call.

Contract shared by both engines (enforced by src/storage/conformance_test.zig):

- Keys: 1 to 511 bytes (max_key_len), ordered bytewise.
- One transaction at a time per store; a second begin returns
  TransactionActive.
- Slices returned by get and cursor moves stay valid until the next call on
  the same transaction or cursor, or until the transaction ends.
- Close every cursor before commit or abort (commit returns CursorsOpen).
- A cursor in a write transaction keeps its place across put and delete.
- next/prev on a fresh cursor behave like first/last. After a move returns
  null, seek again before moving.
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

- Memory-mapped reads. Read transactions get clean pages straight from a
  read-only map of the main file (Pager.getReadOnly): no copy, no cache
  frame, no system call. Pages newer in the log, dirty pages and pages
  past the map go through the cache as before. Write transactions always
  use the cache. Turn it off with Config.mmap_reads = false.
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
scenarios with fault injection are in src/pager/recovery_test.zig.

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
  keep RSS at the 64 MiB cache, at a lower scan speed. Single process, single transaction
  at a time; snapshot readers concurrent with a writer are not wired yet.
- LMDB: map size is fixed at open; values are limited only by the map.
- ZID crash coverage at the storage level is one torn-log scenario on real
  files; random fault injection runs only at the pager level (MemFile).
- The interface has no named sub-databases, duplicate keys or nested
  transactions yet; compression is a separate optional module (plan).
