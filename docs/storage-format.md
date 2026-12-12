# Storage format, file layer and pager

Status: M1, first step (`m1/pager`). The WAL, storage API and B+tree build
on this in later M1 PRs.

## How it works

### File layer (`src/os/vfs.zig`)

All I/O goes through `vfs.File`: positional `readAt`/`writeAt`, `sync`,
`length` and `setLength`. Errors are folded into one closed set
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
| 16 | 8 | LSN of the last change (0 until the WAL lands) |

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
| 40 | 8 | change counter, bumped on every flush that changes the header |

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

### Pager (`src/pager/pager.zig`)

- `Pager.create(allocator, file, options)` writes and syncs a new header in
  an empty file. `Pager.open` reads the first bytes to learn the page size,
  then verifies the whole header page and checks the file is long enough.
- `get(n)` returns a pinned `Page`; pages read from disk are verified
  (checksum, page number). `allocate(type)` reuses the freelist before
  growing the file and returns a zeroed, dirty page. `free(n)` pushes a page
  onto the freelist (it must not be pinned, and freeing a page that is
  already free fails with `error.PageAlreadyFree`). `allocate` checks the
  freelist link before using it and fails with `error.CorruptFreelist` if it
  points outside the file or the chain length disagrees with the header.
- `flush()` writes every dirty page, then the header page, then syncs.
- Page handles expose `payload()` (the bytes after the page header, which
  storage engines own), `markDirty()` and `release()`.

Defaults: page size 4096, cache 1024 pages (4 MiB). Both are `Options`
fields.

## How to enable or disable it

The pager is part of the core and always built. Callers choose:

- the file: `vfs.OsFile` for real databases, `vfs.MemFile` for tests or
  temporary in-memory databases;
- `Options.page_size` (new databases only) and `Options.cache_pages`.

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
| Pager | create/open/reopen on `MemFile` and on a real file, freelist reuse, double free, corrupt freelist, range checks, header damage and truncation, corrupted and misdirected data pages, I/O errors leave the pager usable, model test with 8 seeds × 400 random operations and a minimal cache to force evictions |
| Crash | crash after flush keeps every page; a failed flush followed by a torn crash yields only old pages, new pages or `ChecksumMismatch`, never mixed data |

## Limitations

- **Flush is durable but not atomic.** A crash during `flush`, or a dirty
  page evicted before `flush`, can leave some pages old and some new, or a
  torn header page that makes `open` fail. Damage is always detected, never
  returned as data. The WAL (next M1 PR) fixes this: commits become atomic
  and the main file is only written at checkpoint.
- Single-threaded: the transaction manager will serialize access.
- One opener per file (exclusive lock); no shared or read-only opening yet.
- The freelist uses one page per free page and never shrinks the file.
- The fuzz targets have no committed corpus yet; the fuzzer starts from
  empty input each run.
- `mise run fuzz` builds in ReleaseSafe: on x86-64, Debug builds use Zig's
  self-hosted backend, which produces no coverage data for the fuzzer
  (CI failed with "pcs_len was zero" before this was fixed).
- The file size is not synced at the directory level after creation
  (`fsync` of the parent directory); this lands with the WAL.
