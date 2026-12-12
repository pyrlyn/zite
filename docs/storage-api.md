# Storage API

Status: M1, third step (`m1/storage-api`). Defines the interface; the
B+tree store that implements it over the pager and WAL is the next PR
(`m1/btree`).

## How it works

`src/storage/api.zig` defines a **transactional, ordered key-value store
with named collections**. It is the boundary the plan's storage engine
study needs: everything above it (table engines, SQL, drivers) is written
against this interface only, so a Zite B+tree over the pager and WAL, or
LMDB, can sit behind it unchanged.

### Layers

```
 table engines (rel, graph, vector) + catalog      ← M2/M3, on top of the API
 ──────────────────────────────────────────────
 storage API: Store / Transaction / Cursor         ← this PR
 ──────────────────────────────────────────────
 Zite B+tree over pager + WAL (m1/btree)  │  LMDB (engine study)  │  memory (reference)
```

Tables, secondary indexes and engine-specific structures (graph adjacency
lists, HNSW graphs) all map onto collections. The table-engine layer
(`CREATE TABLE ... USING graph`, row encoding, index maintenance) is built
on top of this API when its first user exists (M2), so it can depend on SQL
types without the storage layer depending on them.

### Objects

| Object | What it is |
| --- | --- |
| `Store` | A database's storage: describes itself (`Descriptor`), reports `Limits`, starts transactions |
| `Transaction` | A read snapshot or the single write transaction; owns collection and key operations |
| `Collection` | A handle to a named key space; valid across transactions until the collection is dropped |
| `Cursor` | Ordered, bidirectional iteration over one collection in one transaction |
| `Range` | A bounded scan (inclusive or exclusive bounds, forward or backward) built from cursor primitives, so it behaves identically on every store |

### Semantics

- **Transactions**: one write transaction at a time (`error.WriterBusy` for
  a second), any number of read transactions. A read transaction sees the
  last commit before it started, for its whole life. The writer sees its own
  changes. `commit` publishes; `abort` discards. Cursors are closed before
  their transaction ends.
- **Collections**: created and dropped inside write transactions, so one
  transaction can change several collections atomically. Names are
  non-empty and at most `Limits.max_name_len` bytes. A dropped collection's
  handle fails with `error.CollectionNotFound`, even if a new collection
  with the same name is created.
- **Keys and values** are byte strings. Keys are non-empty and ordered by
  unsigned byte comparison (`std.mem.order`). Values may be empty.
  `put` takes a mode: `insert` (fails on an existing key), `update` (fails
  on a missing key) or `upsert`.
- **Slices** returned by `get` and by cursors are valid until the next write
  in the same transaction, a cursor move, or the end of the transaction.
- **Errors** form one closed set (`api.Error`); stores fold their own
  errors into it (for example a checksum failure becomes `error.Corrupt`).

### Cursor contract

1. A cursor is *before the first* entry, *on* an entry, or *after the last*
   entry. A new cursor is before the first.
2. Every move returns true if the cursor is on an entry afterwards.
   - `first` / `last`: smallest / largest key.
   - `seek(key, .exact)`: that key; `seek(key, .at_least)`: the smallest key
     ≥ `key`. No match leaves the cursor after the last entry.
   - `next` from before the first is `first`; from after the last it stays
     there. `prev` mirrors it.
3. `key` and `value` are only called while on an entry.
4. Writes in the cursor's own transaction do not invalidate it: it keeps
   the key it was on, and `next` / `prev` continue from that key (whether or
   not it still exists), seeing entries inserted in the meantime.
5. A cursor in a read transaction sees that snapshot only.

### Mapping onto LMDB (for the engine study)

| Storage API | LMDB |
| --- | --- |
| `beginRead` / `beginWrite` | `mdb_txn_begin` with / without `MDB_RDONLY` |
| collection | named database (`mdb_dbi_open`, `MDB_CREATE`); `dropCollection` is `mdb_drop(…, 1)` |
| `put` modes | `MDB_NOOVERWRITE` (insert); get-then-put (update); plain `mdb_put` (upsert) |
| cursor moves | `MDB_FIRST`, `MDB_LAST`, `MDB_SET_KEY`, `MDB_SET_RANGE`, `MDB_NEXT`, `MDB_PREV` |
| cursor across writes | LMDB keeps cursors of the writing transaction valid; the before-first / after-last states and "continue from the deleted key" need a thin wrapper |
| `Limits.max_key_len` | `mdb_env_get_maxkeysize` (511 by default) |
| `stats` | `mdb_stat` gives entry counts; byte totals need a counter kept by the wrapper |

### Versioning

`api.version` is 0.1.0. The same major version is required; a minor bump
only adds optional vtable entries (with a `null` default), so a store built
against minor *n* works with any host at minor *n* or later
(`api.isCompatible`). Each store reports the version it was built against
in its `Descriptor`; the module registry (M3) checks it at open time.

Planned additions, each a minor bump: savepoints (nested transactions, M2),
hot copy from a read snapshot (M2), and engine-specific extensions.

## The reference store (`src/storage/memory.zig`)

`MemoryStore` keeps each collection as a sorted array. Versions share
collections copy-on-write: a read transaction holds a reference to the
state it started on; the writer works on a new state that copies a
collection the first time it writes to it; commit swaps the states. It
pins down the semantics, serves as a test double for code above the API,
and is not built for speed.

Default limits: keys up to 1024 bytes (about a quarter of a 4 KiB page
payload, the plan's proposed key limit), values up to 1 GiB, collection
names up to 255 bytes.

## How to enable or disable it

The API is part of the core and always built. A store is chosen by
constructing it (`MemoryStore.init(allocator, limits)` today; the B+tree
store next). Selecting stores by name at open time arrives with the module
system (M3).

## How to test it

```sh
mise run test
```

`src/storage/conformance.zig` is the executable contract. Every store calls
`conformance.run(&factory, limits)` from its tests; the factory opens a
fresh store per case. Cases:

| Case | Checks |
| --- | --- |
| descriptor | name present, API version compatible |
| collections | create, duplicate, open, drop, missing names, invalid names, independent key spaces, handles invalid after drop (also after re-creation), handles valid across transactions, read-only errors |
| collections and transactions | collections created or dropped in an aborted transaction |
| put, get, delete | all three put modes, empty values, delete results, read-only errors |
| key order | unsigned byte order including `0x00`, `0xff` and prefixes |
| limits | longest name, key and value accepted; one byte more refused; empty keys refused |
| isolation | writer sees its changes, readers keep their snapshot before, during and after a commit, `WriterBusy`, abort discards |
| cursor on an empty collection | every move returns false |
| cursor moves | the three states and every transition, seeks that hit, miss and run past the end |
| cursor stable across writes | delete the current or next entry, insert ahead of and behind the cursor, update the current value, drain a collection while iterating |
| cursor snapshot | a reader's cursor ignores later commits |
| ranges | 13 bound combinations (inclusive, exclusive, open, between keys, inverted, empty), forward and backward |
| stats | counts after inserts and deletes |
| random against model | 60 rounds of random insert/update/upsert/delete on two collections, commit or abort, compared with a model after every round, including a snapshot reader started before the round and seeks at every key |

The suite was checked by planting bugs in the reference store and the
range helper one at a time. Each of these makes it fail: cursors ignoring
writes when moving forward or backward, the writer sharing data with
readers, abort publishing changes, `insert` overwriting, `prev` failing
from after the last entry, a failed exact seek leaving the cursor on the
next key, ranges ignoring an exclusive lower or an inclusive upper bound,
no `WriterBusy`, wrong stats, and collection ids reused after a drop.

## Limitations

- No savepoints (nested transactions) yet; planned as a minor version bump
  in M2.
- Statistics are exact counts only (entries, key bytes, value bytes); no
  distinct-value estimates or histograms yet.
- The writer is single-threaded and `beginWrite` fails rather than waits
  when the writer is busy.
- No listing of collection names yet; the catalog (M2) will need it.
- `MemoryStore` copies a whole collection on its first write in each
  transaction and does not persist anything.
