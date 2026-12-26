---
title: Continuous integration
tags:
  - zite
  - guide
---

# Continuous integration

## How it works

The GitHub Actions workflows in `.github/workflows/` are **generated** from
CUE sources in `ci/cue/`. Never edit the YAML by hand: every generated file
starts with a `DO NOT EDIT` header and CI fails if it drifts from the CUE.

| File | Role |
| --- | --- |
| `ci/cue/actions.cue` | Shared definitions: workflow/job/step schemas, pinned actions, runner names, timeouts, the common setup steps |
| `ci/cue/ci.cue` | The `CI` workflow |
| `ci/cue/command.cue` | The `CI command` workflow, which starts `CI` from a comment |
| `scripts/ci_gen.py` | Exports each entry of `workflows` with `cue export` and writes `.github/workflows/<name>.yml` |

`scripts/ci_gen.py` also deletes generated workflow files whose CUE entry was
removed, but never touches a workflow file without the generated header.

### The CI workflow

Runs on pushes to `main` and once per pull request, when it is opened,
reopened or marked ready for review. Drafts and later pushes start nothing. To
run it for the last commit, comment `/ci` or `run ci` on the pull request; the
result appears there as the status `run ci / ci.yml`.

The jobs run in this order, and a failed job stops the rest:

| Job | Runner | Steps |
| --- | --- | --- |
| Lint | Ubuntu 24.04 | `mise run fmt:check` (Zig and CUE formatting), `mise run ci:check` (workflow drift) |
| Build and test | Ubuntu 24.04 | `mise run build`, `mise run test`, `mise run test:zid`, `mise run bench:build`, `mise run fuzz` (bounded fuzzing) |
| Build and test | macOS 15 | The same without `mise run fuzz` |

Every job installs the toolchain through `jdx/mise-action`, so CI uses exactly
the versions pinned in `mise.toml`.

## How to change CI

1. Edit or add CUE under `ci/cue/`. A new workflow is a new field
   `workflows: <name>: #Workflow & {...}`.
2. Run `mise run ci:gen` to regenerate the YAML.
3. Run `mise run ci:check` to confirm it is up to date.
4. Commit both the CUE and the generated YAML.

To disable a job, remove it from the CUE and regenerate. To disable a whole
workflow, remove its `workflows` entry and regenerate; the YAML file is
deleted.

## How to test it

- `mise run ci` runs the lint checks and the unit tests locally (`fmt:check`,
  `ci:check`, `test`). CI also runs `test:zid`, `bench:build` and, on Linux,
  `fuzz`.
- `mise run ci:check` exits with status 1 if any generated file is stale or
  orphaned, and 2 if CUE is missing or fails to evaluate.

## Limitations

- There is no Windows job yet (an open question in
  [plan.md](plan.md)).
- Coverage, sqllogictest, crash, binding and benchmark jobs arrive with the
  milestones that add them.
- Security-scan workflows are deliberately not part of this repository.
