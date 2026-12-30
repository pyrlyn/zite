# AGENTS.md

Before changes, read the current
[Pyrlyn organization policy](https://github.com/pyrlyn/.github/blob/main/docs/Home.md),
including the Markdown filename rule. Apply only
[engineering profiles](https://github.com/pyrlyn/.github/blob/main/docs/profiles/index.md)
relevant to this repository.

Follow more-specific project and nested agent instructions without silently waiving
mandatory organization safety or owner-approval rules. If applicable instructions conflict
or the canonical policy is unavailable for a policy-sensitive change, ask the maintainer.

If an AGENTS.md or CLAUDE.md exists higher in the tree, follow it too; on conflict, ask the creator.

## What this repo is

Zite is an embedded database engine written in Zig, built as a static library and a Zig
module. The file layer, page format, page cache, pager, write-ahead log and a key-value
storage layer with two engines (LMDB Engine and ZID Engine) exist; there is no SQL yet.
The toolchain is pinned with mise, and the GitHub Actions workflows are generated from
CUE. Contribution rules are in `CONTRIBUTING.md`.

| Path | Role |
| --- | --- |
| `src/os/` | Virtual file layer |
| `src/pager/` | Page format, page cache, write-ahead log, pager |
| `src/storage/` | Key-value storage interface, LMDB Engine, ZID Engine |
| `bench/` | Storage benchmark and its results |
| `ci/cue/`, `ci/cue/gen.sh` | Sources and generator of `.github/workflows/` |
| `docs/` | Documentation notes, `plan.md`, `toolchain.md` |

## Documentation

The repository root is the Obsidian vault (`.obsidian/`); notes live in `docs/` and start
from `docs/Home.md`. This vault uses internal wiki-links and embeds; use
Markdown links for external URLs and source files.
Follow the [organization Markdown vault rules](https://github.com/pyrlyn/.github/blob/main/docs/markdown-vault.md).
