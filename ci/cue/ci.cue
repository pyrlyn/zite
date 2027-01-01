// Main CI workflow: formatting, generated-workflow drift, build and tests.
//
// Order: lint, then Linux, then coverage and macOS side by side; a failed job
// stops the jobs after it. A pull request starts CI once, when it is opened or
// marked ready for review. After that a `/ci` comment starts it
// (ci-command.cue), and manual-result copies the result to the commit, because
// GitHub does not show such a run on the pull request.
package ci

import (
	"list"

	"github.com/pyrlyn/ci/pipeline"
	shared "github.com/pyrlyn/ci/steps"
)

workflows: ci: {
	name: "CI"
	on: {
		pull_request: types: pipeline.#PullRequestTypes
		push: branches:      ["main"]
		workflow_dispatch: {}
	}
	permissions: contents: "read"
	concurrency: pipeline.#Concurrency
	jobs: {
		lint: {
			name:              "Lint (format and generated CI)"
			if:                pipeline.#NotDraft
			"runs-on":         _runners.linux
			"timeout-minutes": _jobTimeoutMinutes
			steps: list.Concat([_setupSteps, [
				{name: "Check Zig and CUE formatting", run: "mise run fmt:check"},
				{name: "Check workflows match ci/cue", run: "mise run ci:check"},
			]])
		}
		linux: {
			name:              "Build and test (\(_runners.linux))"
			needs:             "lint"
			"runs-on":         _runners.linux
			"timeout-minutes": _jobTimeoutMinutes
			steps: list.Concat([_setupSteps, _testSteps, [
				{name: "Fuzz (bounded)", run: "mise run fuzz"},
			]])
		}
		coverage: {
			name:              "Line coverage (\(_runners.linux))"
			needs:             "linux"
			"runs-on":         _runners.linux
			"timeout-minutes": _jobTimeoutMinutes
			steps: list.Concat([_setupSteps, [
				{name: "Unit tests with line coverage", run: "mise run coverage"},
				{name: "Show the coverage on the run page", run: "cat zig-out/coverage/summary.md >> \"$GITHUB_STEP_SUMMARY\""},
			]])
		}
		macos: {
			name:              "Build and test (\(_runners.macos))"
			needs:             "linux"
			"runs-on":         _runners.macos
			"timeout-minutes": _jobTimeoutMinutes
			steps:             list.Concat([_setupSteps, _testSteps])
		}
		"manual-result": pipeline.#ManualResult & {needs: ["lint", "linux", "coverage", "macos"]}
	}
}

// The build and test steps shared by every operating system.
_testSteps: [
	{name: "Build", run: "mise run build"},
	{name: "Unit tests", run: "mise run test"},
	{name: "Unit tests, ZID Engine only (-Dlmdb=false)", run: "mise run test:zid"},
	{name: "Build the storage benchmark", run: "mise run bench:build"},
]

// Runners used by CI. Linux and macOS are covered from M0; Windows is an
// open question in docs/plan.md.
_runners: {
	linux: "ubuntu-24.04"
	macos: "macos-15"
}

// Upper bound for any single job, so a hung test cannot burn runner time.
_jobTimeoutMinutes: 20

// Common prologue: check out the repo and install every tool pinned in
// mise.toml (Zig, Python, CUE) with caching.
_setupSteps: [
	{name: "Check out", uses: shared.#Actions.checkout.ref},
	{name: "Install pinned toolchain", uses: shared.#Actions.mise.ref, with: cache: true},
]
