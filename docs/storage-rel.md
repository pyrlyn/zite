---
title: storage-rel trees
tags:
  - zite
  - spec
---

# storage-rel trees

storage-rel is the engine for SQL tables. Its base is the tree: an ordered
set of key-value pairs, one for each table and one for each index
([src/storage/rel/tree.zig](../src/storage/rel/tree.zig)). This note
describes how trees are stored, what they guarantee and where their limits
are. Rows, column types and the catalog come on top of trees in M2
([plan.md](plan.md)).

## How it works

All trees live in one store of the [[docs/storage|storage layer]]. A tree is
a key range of that store, so:

- one transaction changes any number of trees atomically;
- the B+tree itself, with its page splits, durability and crash recovery, is
  the storage engine's. The tree layer never names an engine and works the
  same over the LMDB Engine and the ZID Engine.

### Layout

| Part of the store key | Size | Meaning |
| --- | --- | --- |
| Tree id | 4 bytes, unsigned, big-endian | Which tree the entry belongs to |
| Tree key | 1 to 507 bytes | The key as the caller gave it |

The store value is the tree's value, unchanged.

The store orders keys bytewise. With a big-endian id in front, the entries of
one tree are next to each other, in the order of their tree keys, and the
trees follow each other in the order of their ids.

Tree id 0 (`reserved_tree_id`) is not a valid id. It is kept free until the
catalog needs one. An entry of the store that has id 0, or a key with nothing
after the id, belongs to no tree; the integrity check reports it as
corruption.

A tree is recorded nowhere: it exists while it has entries, and an empty tree
takes no space. Which ids are in use, and for what, is the catalog's to know.

The layout is provisional, like the rest of the file format before v1.0. The
choices behind it are open question 29 in [plan.md](plan.md#open-design-questions).

### Interface

    Tree.init(txn, id) -> Tree
    Tree.get(key) -> ?[]const u8
    Tree.insert(key, value)                error.KeyExists if the key is there
    Tree.put(key, value)                   insert or replace
    Tree.delete(key) -> bool
    Tree.cursor() -> Cursor                first/last/seek(key >=)/next/prev, close
    Tree.range(start, end) -> Range        half-open [start, end), next, close
    checkIntegrity(txn, allocator) -> Integrity{ entries, trees }

The rules of the storage layer hold ([[docs/storage#How it works]]): one
transaction at a time, slices valid until the next call, cursors closed before
the transaction ends. On top of them:

- A cursor or range sees only its own tree. It ends at the tree's last entry
  even if other trees follow.
- After a cursor has moved past either end, `next` and `prev` return null
  until `first`, `last` or `seek` places it again. (The storage layer leaves
  this case open.)
- A failed `insert` with `error.KeyExists` changes nothing.
- `range` keeps the bounds it is given and does not copy them.

[[Usage#Trees]] has an example.

### Integrity check

`checkIntegrity` checks the whole store as the transaction sees it, then that
every entry belongs to a tree. The first part is the storage layer's; what it
covers on each engine is in [[docs/storage#Integrity check]].

## How to enable or disable it

There is no switch: trees are part of the library and cost nothing until they
are used. The engine under them is picked with `Config.engine`, as described in
[[docs/storage#Picking a backend]].

## Limits

| Limit | Value | Error |
| --- | --- | --- |
| Key | 1 to 507 bytes (`max_key_len`: the storage layer's 511 minus the id) | `InvalidKey` |
| Key plus value, ZID Engine | `zid.maxEntrySize(page_size)` minus 4 | `ValueTooLarge` |
| Value, LMDB Engine | Only by the map size (`Config.map_size`) | `MapFull` |
| Trees in one store | 2^32 - 1 ids | `InvalidTreeId` for id 0 |

The ZID Engine keeps an entry in one page, so its limit follows the page size
(`Config.page_size`):

| Page size | Largest key plus value of a tree |
| --- | --- |
| 512 B | 148 bytes |
| 4 KiB (default) | 1343 bytes |
| 8 KiB | 2708 bytes |
| 64 KiB | 21 823 bytes |

With pages under 2 KiB this is also less than 507 bytes for the key.

Every entry pays 4 bytes for its tree id in each leaf, and separators in branch
pages carry it too. Neither engine compresses key prefixes.

## How to test

    zig build test                    # every test, both engines
    zig build test -Dlmdb=false       # ZID Engine only

- **Contract** ([src/storage/rel/tree_test.zig](../src/storage/rel/tree_test.zig)):
  insert, put, get and delete; neighbouring tree ids, the lowest and the
  highest included; range bounds; cursors across changes; every limit at its
  boundary.
- **Property tests** (same file): random inserts, puts, deletes, seeks,
  aborts and reopens over several trees, compared with a model. After every
  transaction, and inside it before it ends, all trees are scanned and the
  integrity check runs. Both run on the LMDB Engine and on the ZID Engine
  with 512-byte pages (deep trees, many splits) and 4 KiB pages.
- **Crash tests** ([src/storage/rel/crash_test.zig](../src/storage/rel/crash_test.zig)):
  on the ZID Engine, random transactions with an I/O error at a random write
  or sync, then a power loss that tears every unsynced write, for `full` and
  `normal` durability. The recovered trees must pass the integrity check and
  equal a committed state that the level allows; then they take new
  transactions and reopen. On the LMDB Engine, copies of the data file taken
  before, during and after a transaction are opened and checked.

A failing property or crash test prints its seed. To search further, raise
`property_seeds` or `scenarios_per_level` for a run.

## Limitations

- No overflow pages: on the ZID Engine a large value does not fit and fails
  with `ValueTooLarge` (open question 23).
- Keys and values are plain bytes. The order-preserving encoding of typed and
  composite keys, which non-unique indexes need, comes with the types in M2.
- No operation removes a whole tree. Deleting its entries one by one works;
  on the ZID Engine the emptied pages stay in the file, because pages do not
  merge on delete ([[docs/storage#Limitations]]).
- No I/O faults are injected into the LMDB Engine: LMDB does its own file
  I/O, below Zite's file layer.
