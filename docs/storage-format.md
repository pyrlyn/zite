---
title: Storage format, file layer, pager and WAL
tags:
  - zite
  - spec
---

# Storage format, file layer, pager and WAL

Status: M1. `m1/pager` (merged) added the file layer, page format, cache and
pager; `m1/wal` adds the write-ahead log, atomic commits, rollback,
checkpoints and crash recovery. The storage API and B+tree build on this in
later M1 PRs.

## How it works

### File layer (`src/os/vfs.zig`)

All I/O goes through `vfs.File`: positional `readAt`/`writeAt`, `sync`,
`length`, `setLength` and `random`. Errors are folded into one closed set
(`InputOutput`, `NoSpaceLeft`, `FileTooBig`, `AccessDenied`, `Canceled`,
`OutOfMemory`).

- **`OsFile`** opens a real file read-write with an **exclusive,
  non-blocking advisory lock**. A second opener, in this or another process,
  gets `error.DatabaseLocked`. One opener per file is the default until the
  multi-process question in [plan.md](plan.md) is decided.
- **`MemFile`** is an in-memory file for tests. It keeps the current image
  and the durable image (as of the last `sync`) and can:
  - simulate a power loss with `crash(mode)`: drop all unsynced writes,
    keep them all, or keep a random subset of sectors of each write (torn
    writes, default sector size 512 bytes);
  - inject I/O errors after N successful reads, writes or syncs (`faults`).

### File layout (`src/pager/format.zig`)

A database file is an array of pages of one fixed size, chosen at creation:
a power of two from 512 B to 64 KiB, default 4 KiB. Integers are
little-endian. Page `n` starts at byte `n × page_size`.

Every page starts with a 24-byte page header:

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 4 | CRC-32C of bytes [4, page_size) |
| 4 | 1 | page type |
| 5 | 1 | flags (reserved, 0) |
| 6 | 2 | reserved, 0 |
| 8 | 4 | page number |
| 12 | 4 | reserved, 0 |
| 16 | 8 | LSN, reserved for MVCC; always 0 for now |

Page types: `0` unused (a zeroed page; never valid), `1` header, `2`
freelist, `16` and above reserved for storage engines.

Page 0 is the header page. Its payload starts with the database header:

| Payload offset | Size | Field |
| --- | --- | --- |
| 0 | 16 | magic `"Zite database\0\0\x01"` |
| 16 | 4 | format version (currently 1) |
| 20 | 4 | page size |
| 24 | 4 | page count, including page 0 |
| 28 | 4 | freelist head (0 = empty) |
| 32 | 4 | freelist length |
| 36 | 4 | reserved, 0 |
| 40 | 8 | change counter, bumped on every commit |

A freelist page stores the number of the next free page in the first 4
bytes of its payload. The freelist is a singly linked chain from the header.

Why these choices:

- **Checksum on every page** detects torn writes and bit rot on read. CRC-32C
  is hardware-accelerated on x86-64 and cheap elsewhere.
- **Page number in every page** detects writes that landed at the wrong
  offset, which a checksum alone cannot.
- **Zeroed pages never verify**, so reading a page that was allocated but
  never written fails loudly.
- **No compatibility promise before v1.0**: any format version other than
  the current one is refused with `error.UnsupportedFormatVersion`.

### Page cache (`src/pager/cache.zig`)

A fixed number of frames in one buffer. Each frame has a pin count, a dirty
flag and a referenced bit. Eviction uses the clock algorithm and never
touches pinned frames; if every frame is pinned, the caller gets
`error.CacheFull`. The cache does no I/O itself.

### Write-ahead log (`src/pager/wal.zig`)

Every change reaches the main file through a log file next to it (by
convention `<database>-wal`). The log is a header followed by frames; each
frame is a 24-byte frame header plus one full page.

WAL header (32 bytes):

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 8 | magic `"ZiteWAL\x01"` |
| 8 | 4 | WAL format version (currently 1) |
| 12 | 4 | page size |
| 16 | 8 | salt: random for a new log, changed on every reset |
| 24 | 4 | reserved, 0 |
| 28 | 4 | CRC-32C of bytes [0, 28) |

Frame header (24 bytes, then the page):

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 4 | page number |
| 4 | 4 | page count after commit; 0 if not a commit frame |
| 8 | 8 | salt (must equal the WAL header's) |
| 16 | 4 | reserved, 0 |
| 20 | 4 | chained checksum |

The chained checksum of a frame is CRC-32C over the previous frame's
checksum (the header's for the first frame), the first 20 bytes of the frame
header, and the page. A transaction's last frame is a **commit frame**: it
holds the new header page (page 0) and the database page count.

**Recovery** (on `open`) walks frames from the start and stops at the first
frame whose salt or chained checksum does not match: a torn frame, a frame
from before the last reset, or the end of the file. Every transaction up to
the last valid commit frame is kept; anything after it is dropped. A log
with a missing or damaged header, or a header for another page size, means
the main file is authoritative: the log is reset. When the old salt cannot be
read, the new one is random (`vfs.File.random`), so no old frame can match it.

An in-memory **index** maps each page to its committed frames in order, so
lookups can be bounded by a snapshot (`findCommitted(page, snapshot)`), which
`Pager.getSnapshot` uses for readers.

**Checkpoint** copies the latest committed frame of each page into the main
file, then empties the log:

1. if the last page of the database is free, take all free pages at the end
   off the freelist, lower the page count, and commit both to the log;
2. sync the log (so the copy can be redone if it is torn);
3. write the pages into the main file and cut it to the page count;
4. sync the main file;
5. truncate the log, write a header with a new salt, sync it.

A crash at any step leaves either the old log (replayed again; copying is
idempotent) or an empty log over a fully synced main file. Step 1 is an
ordinary commit, so a crash leaves the old or the new page count, and the
main file is cut only when the log with the new one is durable. A file that
is longer than its page count says is valid; the next checkpoint cuts it.
A freelist that turns out to be damaged in step 1 is left as it is and the
checkpoint goes on. The new salt
rejects any old frame that a file system might resurrect after the
truncation.

### Pager (`src/pager/pager.zig`)

- `Pager.create(allocator, file, wal_file, options)` resets the log first
  (a log left over from an older database must never be replayed onto the
  new one), then writes and syncs the header page into the empty main file.
- `Pager.open(allocator, file, wal_file, options)` learns the page size from
  the main file (or from the log, if the main header was torn during a
  checkpoint), recovers the log, and reads the newest header page: from the
  log if it has one, otherwise from the main file.
- `get(n)` returns a pinned `Page`, read from the log if the page has a
  frame there, otherwise from the main file, and always verified (checksum,
  page number). `allocate(type)` reuses the freelist before growing the file
  and returns a zeroed, dirty page. `free(n)` pushes a page onto the
  freelist (it must not be pinned, and freeing a page that is already free
  fails with `error.PageAlreadyFree`). `allocate` checks the freelist link
  before using it and fails with `error.CorruptFreelist` if it points
  outside the file or the chain length disagrees with the header.
- A dirty page evicted from the cache before commit is appended to the log
  as an uncommitted frame; later reads in the same transaction find it there.
- `commit()` appends every remaining dirty page, then the header page as the
  commit frame, then syncs the log if `synchronous` is `full`. If an error
  happens before the commit frame is written, the transaction is rolled
  back. The log makes room in its in-memory index before it writes the
  commit frame, so running out of memory never fails a commit whose frame
  is already in the file. If only the final sync fails, the transaction is committed in memory
  but its durability is unknown; reopen to learn what survived.
- `rollback()` drops the open transaction: uncommitted frames are forgotten
  (the next frame overwrites them) and the whole cache is cleared, because a
  page read back from an uncommitted frame looks clean.
- `checkpoint()` runs the checkpoint above. After a commit, it runs
  automatically once the log holds `autocheckpoint_frames` frames. A failed
  automatic checkpoint does not fail the commit; it is reported in
  `last_checkpoint_error` and retried after the next commit.
- `commit`, `rollback` and `checkpoint` need every page of the writer released
  (`error.PagePinned`); `checkpoint` also needs no open changes
  (`error.TransactionActive`).
- `beginSnapshot()` fixes the last commit for a reader: the number of
  committed frames and the page count. `getSnapshot(snapshot, n)` returns the
  newest version of a page below that frame, or the one in the main file.
  Such versions never change, so they live in a cache of their own, keyed by
  log frame or page number: the writer changes its copy of a page while
  readers keep theirs pinned.
- Only `checkpoint` writes the main file and restarts the log, so it fails
  with `error.SnapshotActive` while a snapshot is open and with
  `error.PagePinned` while a page from a snapshot or from the memory map is
  in use. An automatic checkpoint waits for a commit with no reader instead.
- Page handles expose `payload()` (the bytes after the page header, which
  storage engines own), `markDirty()` and `release()`.

### Durability levels

| `Options.synchronous` | Log synced | A power loss can |
| --- | --- | --- |
| `full` (default) | on every commit | lose nothing that `commit` returned |
| `normal` | before each checkpoint | lose commits since the last checkpoint, never corrupt |
| `off` | never | lose commits and corrupt the database |

These mirror SQLite's `synchronous` in WAL mode, so benchmarks can compare
like with like.

Defaults: page size 4096, cache 1024 pages (4 MiB), `synchronous = full`,
automatic checkpoint at 1000 frames. All are `Options` fields.

## How to enable or disable it

The pager is part of the core and always built. Callers choose:

- the files: `vfs.OsFile` for real databases (the main file locked, the log
  opened with `.open_or_create` and no lock), `vfs.MemFile` for tests or
  temporary in-memory databases;
- `Options.page_size` (new databases only) and `Options.cache_pages`;
- `Options.synchronous` (`full`, `normal`, `off`);
- `Options.autocheckpoint_frames` (0 disables automatic checkpoints; call
  `checkpoint()` yourself).

## How to test it

```sh
mise run test    # unit, model, crash and fault tests
mise run fuzz    # short run of Zig's integrated fuzzer over the fuzz tests
```

What the tests cover:

| Area | Tests |
| --- | --- |
| Format | header round-trip at every page size, specific errors for bad magic, version, page size and inconsistent fields, torn/flipped/misdirected page detection |
| Fuzz | header decode and page verify never crash on arbitrary bytes; header encode/decode round-trips for arbitrary valid headers |
| File layer | `MemFile` durability model, torn writes are all-or-nothing per sector, fault injection; `OsFile` round-trip and lock conflict |
| Cache | empty frames first, pinned frames never evicted, `CacheFull`, clock second chance |
| WAL | header round-trip and damage, pending vs committed visibility, snapshot lookups, rollback overwrite, recovery drops the uncommitted tail, stops at a torn frame, rejects frames from before a reset, resets on a damaged or foreign header, a reset after a damaged header rejects the old frames |
| Fuzz (WAL) | recovery never crashes on a log with arbitrary bytes written anywhere |
| Fuzz corpus | every file in `src/pager/fuzz_corpus/` runs through its fuzz target in each test run and leads to the outcome in its name |
| Pager | create/commit/reopen on `MemFile` and on a real file, commits stay in the log until checkpoint, uncommitted changes vanish on reopen, rollback (including evicted pages and pages re-read from uncommitted frames), pinned-page and open-transaction checks, automatic checkpoints, failed automatic checkpoint, failed commit rolls back, freelist reuse, double free, corrupt freelist, range checks, header damage, a torn main header replaced from the log, free pages at the end cut off by a checkpoint (freelist relinked, file grows again, mapped file, I/O errors at each step, damaged freelist), corrupted and misdirected pages, I/O errors leave the pager usable, model test with 8 seeds × 400 random operations including commit, rollback, checkpoint and reopen |
| Crash (`recovery_test.zig`) | 150 scenarios each for `full` and `normal`: random transactions, a fault armed at a random point that fires during a commit, an eviction or a checkpoint, then a power loss that tears unsynced writes of both files at quarter-page granularity. Recovery must open, return exactly an allowed committed state (never a mix), and accept new transactions. After each reopen every page has a valid checksum and is live or on the freelist, never both |

The crash suite was checked by planting bugs one at a time; each of these
makes it fail: no log sync on a `full` commit, no log sync before the
checkpoint copy, no main-file sync before the log reset, recovery ignoring
the chained checksum, recovery keeping an uncommitted tail, a reset keeping
the old salt (caught by the WAL unit tests), and rollback keeping pages
re-read from uncommitted frames (caught by its regression test).

## Limitations

- Single-threaded: readers and the writer may be open at the same time, but
  nothing locks the shared state. Locks arrive with the transaction manager
  (M2).
- A checkpoint waits for every reader. Copying only the frames that the
  oldest reader no longer needs would bound the log under constant reads.
- `synchronous = off` gives no crash guarantees and is not crash-tested.
- Checkpoints are always full and run in the writer's thread; there are no
  passive or incremental checkpoints yet.
- Resetting the log truncates and syncs it every time. Reusing the file
  without truncation (as SQLite does) is a later performance pass.
- The log index lives in memory and is rebuilt by scanning the log on open;
  very large logs make open slower. Automatic checkpoints keep logs small.
- A transaction larger than the cache spills uncommitted frames into the
  log, so huge transactions grow the log until they commit.
- One opener per file (exclusive lock); no shared or read-only opening yet.
- The freelist uses one page per free page. A checkpoint gives back only the
  free pages at the end of the file, and reads the whole freelist to do it.
- `mise run fuzz` builds in ReleaseSafe: on x86-64, Debug builds use Zig's
  self-hosted backend, which produces no coverage data for the fuzzer
  (CI failed with "pcs_len was zero" before this was fixed).
- New files are not made durable at the directory level (`fsync` of the
  parent directory): Zig 0.17's `std.Io.Dir` has no sync call. A power loss
  right after creating a database can lose the new file's directory entry.
