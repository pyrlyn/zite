# AGENTS.md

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
| `ci/cue/`, `scripts/ci_gen.py` | Sources and generator of `.github/workflows/` |
| `docs/` | Documentation notes, `plan.md`, `toolchain.md` |

## Documentation

Docs and specs are kept in Obsidian format. The repository root is the vault (`.obsidian/`);
notes live in `docs/` and start from `docs/Home.md`.

- Every note starts with YAML frontmatter: `title` and `tags` (the repository name plus the note
  type: `moc`, `overview`, `architecture`, `module`, `guide`, `reference`, `spec`, `research` or
  `adr`).
- Link notes with wiki-links (`[[Note]]`, `[[Note#Heading]]`, `[[Note|text]]`) and embed with
  `![[file]]`. Use Markdown links only for URLs and for source files and folders.
- Every new note is linked from `docs/Home.md` or from a note it links to. No orphan notes and no
  broken wiki-links.
- `README.md`, `AGENTS.md`, `CONTRIBUTING.md`, the changelog and the plan files stay plain GitHub
  Markdown.
- A change that alters behavior a note describes updates that note in the same pull request.
