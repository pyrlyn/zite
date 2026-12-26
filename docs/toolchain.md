# Toolchain and dependencies

Every tool and dependency Zite uses is listed here with its pinned version
and the reason it is needed. Versions are pinned in [`mise.toml`](../mise.toml)
(tools) or in the CUE sources under [`ci/cue`](../ci/cue) (GitHub Actions).

Rule: a tool or dependency is added only by the PR that first needs it, and
that PR updates this file.

## Tools pinned with mise

| Tool | Version | Used for | Added in |
| --- | --- | --- | --- |
| Zig | 0.17.1 | Compiler, build system (`zig build`), unit tests, formatter | M0 |
| Python | 3.14.11 | Helper scripts in `scripts/` (CI generation now; test runners and bench reports later) | M0 |
| CUE | 0.18.0 | Source of truth for GitHub Actions workflows (`ci/cue`) | M0 |

Install them all with:

```sh
mise install
```

mise itself is the only prerequisite. Any recent mise release works; the
pins above are what matter.

### Planned additions (not installed yet)

These will be pinned by the milestone that needs them, not before:

| Tool | Expected use | Milestone |
| --- | --- | --- |
| SQLite (library and CLI) | Benchmark baseline, compat tests, sqllogictest corpus | M5, M8 |
| Rust (rustup toolchain) and bindgen | `zite-sys` and `zite` crates | M4 |
| CMake | Building and testing the C and C++ examples | M4 |
| kcov or Zig's own coverage support | Line coverage reports in CI | M1–M2 |
| sqlite-vec | Vector benchmark baseline (when available) | M6 |

## Zig package dependencies

| Package | Version | Source | License | Used for |
| --- | --- | --- | --- | --- |
| `lmdb` | 0.9.36 (tag `LMDB_0.9.36`) | https://github.com/LMDB/lmdb (official mirror of the OpenLDAP repository), pinned by hash in `build.zig.zon` | OpenLDAP Public License 2.8 | LMDB Engine (src/storage/lmdb.zig); compiled from C. Optional: `-Dlmdb=false` drops it |

The package is fetched into `zig-pkg/` (git-ignored) on first build.

## Python package dependencies

None. Scripts use the standard library only.

## GitHub Actions

Pinned to full commit SHAs in [pyrlyn/ci](https://github.com/pyrlyn/ci) (`steps`), at the commit
in [`ci/cue/revision`](../ci/cue/revision).

| Action | Tag | Commit | Used for |
| --- | --- | --- | --- |
| `actions/checkout` | v7.0.1 | `3d3c42e5aac5ba805825da76410c181273ba90b1` | Check out the repository |
| `jdx/mise-action` | v5.6.2 | `409a78585f16b1cb5a75497118d8054c35839b01` | Install the tools pinned in `mise.toml`, with caching |
| `pyrlyn/ci` workflows `ci-command.yml` and `ci-report.yml` | none (pyrlyn/ci#9) | `6ef9d2e4bb1b1e1bcd3b33fad962d0de7e29d106` | Start CI from a comment and report its result |

## Updating a pin

1. Change the version in `mise.toml` (tools), or run
   `bash ci/cue/gen.sh update` to take the pins of the newest pyrlyn/ci
   (actions).
2. Update the table in this file.
3. Run `mise install`, `mise run ci:gen` and `mise run ci`.
4. Open a PR that does only the update.
