# Contributing to Zite

## Language

Everything in the repository is English: code, comments, docs, commit
messages and PR descriptions.

## Branches and pull requests

- Never push to `main`. Every change lands through a pull request.
- One branch and one PR per milestone (or per focused piece of a milestone).
  Keep PRs small enough to review in one sitting.
- Branch names: `m<N>/<topic>`, for example `m1/pager`.
- A PR is merged only with the owner's approval.

## Rules every PR follows

1. **Toolchain through mise.** Any tool the build, tests, CI or scripts use
   is pinned in `mise.toml` and listed in [docs/toolchain.md](docs/toolchain.md).
   Add a tool or dependency only when the PR needs it, and say why in that file.
2. **Helper scripts are Python**, not shell scripts, and live in `scripts/`.
3. **No magic numbers.** Use named constants or enums. `0`, `1` and `-1`, and
   one-off values inside test assertions, are the only exceptions.
4. **Bugs come with regression tests.** A bug found while working on a PR is
   fixed in that PR, with a test that fails without the fix.
5. **Docs come with the change.** Each PR adds or updates English docs that
   say how the feature works, how to enable or disable it, how to test it,
   and what its limitations are.
6. **CI is generated.** Never edit `.github/workflows/*.yml` by hand. Edit
   `ci/cue/` and run `mise run ci:gen`; see [docs/ci.md](docs/ci.md).
   Security-scan workflows are out of scope for this repository.

## Before opening a PR

```sh
mise run fmt   # format Zig and CUE sources
mise run ci    # format check, workflow drift check, unit tests
```
