// Main CI workflow: formatting, generated-workflow drift, build and tests.
//
// Order: lint, then Linux, then macOS; a failed job stops the rest. A pull
// request starts CI once, when it is opened or marked ready for review. After
// that a `/ci` comment starts it (command.cue), and manual-result copies the
// result to the commit, because GitHub does not show such a run on the pull
// request.
package ci

import "list"

workflows: ci: #Workflow & {
	name: "CI"
	on: {
		pull_request: types: ["opened", "reopened", "ready_for_review"]
		push: branches:      ["main"]
		workflow_dispatch: {}
	}
	permissions: contents: "read"
	// A pull request and the manual runs on its branch share a group, so a new
	// run replaces the old one.
	concurrency: {
		group:                "ci-${{ github.event.pull_request.head.label || format('{0}:{1}', github.repository_owner, github.ref_name) }}"
		"cancel-in-progress": true
	}
	jobs: {
		lint: {
			name:              "Lint (format and generated CI)"
			if:                "github.event_name != 'pull_request' || !github.event.pull_request.draft"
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
		macos: {
			name:              "Build and test (\(_runners.macos))"
			needs:             "linux"
			"runs-on":         _runners.macos
			"timeout-minutes": _jobTimeoutMinutes
			steps:             list.Concat([_setupSteps, _testSteps])
		}
		"manual-result": {
			name:  "manual result"
			needs: ["lint", "linux", "macos"]
			if:    "always() && github.event_name == 'workflow_dispatch'"
			permissions: statuses: "write"
			uses: _reusable.report
			with: needs: "${{ toJSON(needs) }}"
		}
	}
}

// The build and test steps shared by every operating system.
_testSteps: [...#Step] & [
	{name: "Build", run: "mise run build"},
	{name: "Unit tests", run: "mise run test"},
	{name: "Unit tests, ZID Engine only (-Dlmdb=false)", run: "mise run test:zid"},
	{name: "Build the storage benchmark", run: "mise run bench:build"},
]
