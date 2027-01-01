---
title: Using Zite
tags:
  - zite
  - guide
---

# Using Zite

Zite is a library. There is no command-line tool, no SQL and no driver yet; what can be
used today is the key-value storage layer, and below it the pager. See [[Overview]] for
the current state.

## Getting the library

[build.zig](../build.zig) produces:

- a Zig module named `zite`, rooted at [src/root.zig](../src/root.zig);
- a static library, installed by `zig build` into `zig-out/lib`.

With the LMDB Engine compiled in (the default), the module links libc and compiles
LMDB's `mdb.c` and `midl.c`. No release is published; the package version is `0.0.0`.

## Build options

| Option | Default | Effect |
| --- | --- | --- |
| `-Dlmdb=<bool>` | `true` | Compile in the LMDB Engine. With `false` there is no C code and no libc dependency |
| `-Ddefault-engine=<lmdb\|zid>` | `lmdb`, or `zid` with `-Dlmdb=false` | Engine used when `Config.engine` is not set |

Opening an engine that is not compiled in returns `error.EngineNotCompiled`.

## The storage API

The entry point is `zite.storage` ([src/storage/api.zig](../src/storage/api.zig)). The
example below follows the first test of
[src/storage/conformance_test.zig](../src/storage/conformance_test.zig); `allocator` and
`io` come from the caller.

```zig
const zite = @import("zite");
const storage = zite.storage;

const store = try storage.Store.open(.{
    .allocator = allocator,
    .io = io,
    .path = "app.db",
    .engine = .zid,
});
defer store.close();

const txn = try store.begin(.write);
try txn.put("k1", "one");
try txn.put("k2", "two");
_ = try txn.delete("k2"); // true: the key existed
try txn.commit();

const read = try store.begin(.read);
const value = try read.get("k1"); // ?[]const u8
_ = value;
const cursor = try read.cursor();
while (try cursor.next()) |entry| {
    _ = entry.key;
    _ = entry.value;
}
cursor.close();
read.abort();
```

`storage.Range{ .cursor = cursor, .start = a, .end = b }` iterates the keys in
`[a, b)`; either bound may be `null`.

Rules every engine follows (the full contract is in [[docs/storage#How it works]]):

- Keys are 1 to 511 bytes (`max_key_len`) and ordered bytewise. Other lengths return
  `error.InvalidKey`.
- One write transaction at a time; a second `begin(.write)` returns
  `error.TransactionActive`. Read transactions may be open next to it and keep seeing the
  last commit before their `begin`. Keep them short: the ZID Engine cannot empty its log
  while one is open.
- Calls on one store must not overlap between threads.
- Slices returned by `get` and by cursor moves stay valid until the next call on the
  same transaction or cursor, or until the transaction ends.
- Close every cursor before `commit` or `abort`; `commit` returns `error.CursorsOpen`
  otherwise.
- Writing in a read transaction returns `error.ReadOnly`.
- `next` and `prev` on a fresh cursor act like `first` and `last`. After a move returns
  `null`, seek again before moving.

`checkIntegrity(allocator)` on a transaction checks the whole store and returns the
number of entries, or `error.Corrupt`; see [[docs/storage#Integrity check]].

## Trees

`zite.rel` ([src/storage/rel/tree.zig](../src/storage/rel/tree.zig)) splits a store into
separate ordered trees, each picked by a number of your choice from 1 up. SQL tables and
indexes will be such trees. With the `store` from above:

```zig
const rel = zite.rel;

const txn = try store.begin(.write);
const people = try rel.Tree.init(txn, 1);
const by_name = try rel.Tree.init(txn, 2);
try people.insert("0001", "Ada"); // error.KeyExists if the key is taken
try by_name.insert("Ada", "0001");

var range = try people.range("0001", "0100");
while (try range.next()) |entry| {
    _ = entry.key; // without the tree id
}
range.close();
try txn.commit(); // both trees or neither
```

Do not mix trees with direct `txn.put` calls in one store: an entry outside every tree
fails `rel.checkIntegrity`. Keys of a tree are 1 to 507 bytes. The layout and all limits
are in [[storage-rel]].

## Configuration

`storage.Config` fields, from [src/storage/api.zig](../src/storage/api.zig):

| Field | Default | Meaning |
| --- | --- | --- |
| `allocator` | required | Allocator the store uses |
| `io` | required | `std.Io` instance |
| `path` | required | Database file path, relative or absolute, zero-terminated |
| `engine` | build-time default | `.lmdb` or `.zid` |
| `create` | `true` | Create the database if the file does not exist. ZID also finishes a creation that stopped before it committed (an empty file, or one with only its header page) |
| `durability` | `.full` | `.full`, `.normal` or `.off`; see below |
| `map_size` | 64 GiB | LMDB: maximum database size. ZID: address space reserved for memory-mapped reads |
| `mmap_reads` | `true` | ZID only: read transactions read clean pages from a memory map of the main file |
| `page_size` | 4096 | ZID only: page size of a new database, a power of two from 512 to 65536 |
| `cache_pages` | `0` | ZID only: page cache size in pages; `0` means 64 MiB worth of pages |
| `autocheckpoint_frames` | 65536 | ZID only: log frames that trigger an automatic checkpoint |

Durability:

| Level | Guarantee |
| --- | --- |
| `.full` | A commit that returned is on stable storage |
| `.normal` | Commits are atomic; a power loss can lose the most recent ones |
| `.off` | No syncs. A crash can lose recent commits, and with LMDB may corrupt the database |

## Files on disk

| Engine | Files |
| --- | --- |
| LMDB Engine | `<path>` and `<path>-lock` |
| ZID Engine | `<path>` and `<path>-wal`; closing the store checkpoints the log into the main file |

A database file belongs to the engine that created it. The formats differ and there is
no conversion.

## Limits to know

- ZID Engine: a key plus its value must fit about a third of a page
  (`storage.zid.maxEntrySize(page_size)`); larger entries return
  `error.ValueTooLarge`. Use a larger page size for bigger values.
- LMDB Engine: the map size is fixed at open and caps the database size
  (`error.MapFull`).
- Both engines: single process, one transaction at a time. There are no named
  sub-databases, duplicate keys or nested transactions.

- Trees: 4 bytes of every key go to the tree id, see [[storage-rel#Limits]].

The full list is in [[docs/storage#Limitations]].

## Using the pager directly

The pager is exported as `zite.pager` and the file layer as `zite.vfs`.
`Pager.create(allocator, file, wal_file, options)` and `Pager.open(...)` take
`vfs.File` values: `vfs.OsFile` for real files, `vfs.MemFile` for tests or in-memory
databases. The operations, options and defaults are described in
[[storage-format#Pager (`src/pager/pager.zig`)|Pager]] and
[[storage-format#How to enable or disable it]].
