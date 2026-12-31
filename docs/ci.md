---
title: Continuous integration
tags:
  - zite
  - guide
---

# Continuous integration

## How it works

The GitHub Actions workflows in `.github/workflows/` are **generated** from
CUE sources in `ci/cue/`. The rules that every pyrlyn repository shares (when
CI starts, concurrency, the `/ci` command, action pins) come from
[pyrlyn/ci](https://github.com/pyrlyn/ci). Never edit the YAML by hand: every generated file
starts with a `DO NOT EDIT` header and CI fails if it drifts from the CUE.

| File | Role |
| --- | --- |
| `ci/cue/ci.cue` | The `CI` workflow, runner names, timeouts and the common setup steps |
| `ci/cue/ci-command.cue` | The `CI command` workflow, which starts `CI` from a comment |
| `ci/cue/revision` | The commit of pyrlyn/ci in use |
| `ci/cue/gen.sh` | Fetches pyrlyn/ci at that commit, exports each entry of `workflows` with `cue export` and writes `.github/workflows/<name>.yml` |

### The CI workflow

Runs on pushes to `main` and once per pull request, when it is opened,
reopened or marked ready for review. Drafts and later pushes start nothing. To
run it for the last commit, comment `/ci` or `run ci` on the pull request; the
result appears there as the status `run ci / ci.yml`.

The jobs run in this order, the last two side by side. A failed job stops the jobs
after it:

| Job | Runner | Steps |
| --- | --- | --- |
| Lint | Ubuntu 24.04 | `mise run fmt:check` (Zig and CUE formatting), `mise run ci:check` (workflow drift) |
| Build and test | Ubuntu 24.04 | `mise run build`, `mise run test`, `mise run test:zid`, `mise run bench:build`, `mise run fuzz` (bounded fuzzing) |
| Line coverage | Ubuntu 24.04 | `mise run coverage` (fails below 85 %), then the summary goes to the page of the run |
| Build and test | macOS 15 | The same as on Ubuntu without `mise run fuzz` |

Every job installs the toolchain through `jdx/mise-action`, so CI uses exactly
the versions pinned in `mise.toml`.

## How to change CI

1. Edit or add CUE under `ci/cue/`. A new workflow is a new field
   `workflows: <name>: {...}`.
2. Run `mise run ci:gen` to regenerate the YAML.
3. Run `mise run ci:check` to confirm it is up to date.
4. Commit both the CUE and the generated YAML.

`bash ci/cue/gen.sh update` takes the newest pyrlyn/ci and regenerates the YAML.

To disable a job, remove it from the CUE and regenerate. To disable a whole
workflow, remove its `workflows` entry and its YAML file.

## How to test it

- `mise run ci` runs the lint checks and the unit tests locally (`fmt:check`,
  `ci:check`, `test`). CI also runs `test:zid`, `bench:build` and, on Linux,
  `fuzz` and `coverage`.
- `mise run ci:check` fails if the CUE does not evaluate or any generated file
  is stale.

## Limitations

- There is no Windows job yet (an open question in
  [plan.md](plan.md)).
- Sqllogictest, crash, binding and benchmark jobs arrive with the
  milestones that add them.
- Security-scan workflows are deliberately not part of this repository.
