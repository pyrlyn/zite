// Main CI workflow: formatting, generated-workflow drift, build and tests.
package ci

import "list"

workflows: ci: #Workflow & {
	name: "CI"
	on: {
		pull_request: {}
		push: branches: ["main"]
	}
	permissions: contents: "read"
	concurrency: {
		group:                "ci-${{ github.ref }}"
		"cancel-in-progress": true
	}
	jobs: {
		sonar: {
			name:              "SonarQube Cloud"
			if:                "github.repository == 'pyrlyn/zite' && github.actor != 'dependabot[bot]' && (github.event_name == 'push' && github.ref == 'refs/heads/main' || (github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name == github.repository && github.event.pull_request.user.login != 'dependabot[bot]'))"
			"runs-on":         "ubuntu-24.04"
			"timeout-minutes": 15
			steps: [
				{name: "Check out", uses: _actions.checkout, with: {"fetch-depth": 0, "persist-credentials": false}},
				{
					name: "SonarQube Cloud analysis"
					uses: _actions.sonar
					env: SONAR_TOKEN: "${{ secrets.SONAR_TOKEN }}"
				},
			]
		}
		lint: {
			name:              "Lint (format and generated CI)"
			"runs-on":         _runners.linux
			"timeout-minutes": _jobTimeoutMinutes
			steps: list.Concat([_setupSteps, [
				{name: "Check Zig and CUE formatting", run: "mise run fmt:check"},
				{name: "Check workflows match ci/cue", run: "mise run ci:check"},
			]])
		}
		test: {
			name:      "Build and test (${{ matrix.os }})"
			"runs-on": "${{ matrix.os }}"
			strategy: {
				"fail-fast": false
				matrix: os: [_runners.linux, _runners.macos]
			}
			"timeout-minutes": _jobTimeoutMinutes
			steps: list.Concat([_setupSteps, [
				{name: "Build", run: "mise run build"},
				{name: "Unit tests", run: "mise run test"},
				{name: "Unit tests, ZID Engine only (-Dlmdb=false)", run: "mise run test:zid"},
				{name: "Build the storage benchmark", run: "mise run bench:build"},
				{
					name: "Fuzz (bounded)"
					if:   "runner.os == 'Linux'"
					run:  "mise run fuzz"
				},
			]])
		}
	}
}
