> [!WARNING]
> **In development.** This project has no stable release yet.

<h1><picture><source media="(prefers-color-scheme: dark)" srcset="assets/logo-dark.svg"><img src="assets/logo.svg" width="32" height="32" align="absmiddle" alt=""></picture> Zite</h1>

Zite is an embedded, single-file-friendly database engine written in Zig.
It aims to be an alternative to SQLite with:

- a PostgreSQL-inspired type system (numeric, uuid, timestamptz, interval,
  json/jsonb, arrays, enums, composite types, ranges, inet/cidr, vector(n));
- pluggable storage engines: a B+tree row store for SQL tables, a graph
  engine and a vector engine (HNSW), attachable side by side in one database;
- a module system: engines, type packs, SQL dialects and an optional
  SQLite-compatibility layer are selected at build time and enabled at open
  time;
- a native Zig driver, a stable C ABI and wrappers for C++, Rust and more;
- a large test suite and published benchmarks against stock SQLite.

> **Status: M1 in progress.** The file layer, page format, page cache,
> pager, write-ahead log (atomic commits, rollback, checkpoints, crash
> recovery), the storage layer (LMDB Engine and ZID Engine behind one
> key-value interface) and the storage-rel trees for tables and indexes exist. There is no SQL yet. See [docs/plan.md](docs/plan.md) for the milestones.

## Quick start

Zite pins its whole toolchain with [mise](https://mise.jdx.dev).

```sh
mise install        # installs the pinned Zig, Python and CUE
mise run build      # builds zig-out/lib/libzite.a
mise run test       # runs the unit tests
mise run ci         # runs every check CI runs
```

Plain `zig build` and `zig build test` also work if the pinned Zig version
is on your `PATH`.

## Documentation

| Document | Contents |
| --- | --- |
| [docs/Home.md](docs/Home.md) | Map of the documentation (an Obsidian vault rooted at the repository) |
| [docs/architecture.md](docs/architecture.md) | Components, layering and key design choices |
| [docs/plan.md](docs/plan.md) | Milestones, open design questions, risks |
| [docs/storage-format.md](docs/storage-format.md) | File layer, page format, page cache, pager and WAL |
| [docs/storage.md](docs/storage.md) | Storage layer: key-value interface, LMDB Engine, ZID Engine, benchmarks |
| [docs/toolchain.md](docs/toolchain.md) | Every pinned tool and dependency, and why |
| [docs/ci.md](docs/ci.md) | How CI is generated from CUE and how to change it |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Branch, PR, testing and documentation rules |

## License

MIT; see [LICENSE](LICENSE).
