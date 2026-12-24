// Shared building blocks for the GitHub Actions workflows.
// Actions are pinned to full commit SHAs; the tag is kept in a comment
// and every action is listed in docs/toolchain.md.
package ci

#Step: {
	name?: string
	uses?: string
	run?:  string
	with?: [string]: string | bool | int
	...
}

#Job: {
	name:              string
	"runs-on":         string
	strategy?:         _
	"timeout-minutes": int & >0
	steps:             [...#Step]
	uses?:             _|_
	...
}

// A job that calls a reusable workflow; it has no runner or steps of its own.
// The `_|_` fields let CUE tell the two kinds of job apart.
#CallJob: {
	name?: string
	uses:  string
	with?: [string]: string | bool | int
	"runs-on"?: _|_
	...
}

#Workflow: {
	name: string
	on:   _
	permissions: [string]: "read" | "write" | "none"
	concurrency?: _
	jobs: [string]: #Job | #CallJob
}

_actions: {
	// actions/checkout v7.0.1
	checkout: "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1"
	// jdx/mise-action v5.6.0
	mise: "jdx/mise-action@138657d3802327733c2c415677eb495ff96a46ca"
}

// Reusable workflows of pyrlyn/ci (its pull request #9): the comment command
// and the report of a manual run.
_reusable: {
	command: "pyrlyn/ci/.github/workflows/ci-command.yml@6ef9d2e4bb1b1e1bcd3b33fad962d0de7e29d106"
	report:  "pyrlyn/ci/.github/workflows/ci-report.yml@6ef9d2e4bb1b1e1bcd3b33fad962d0de7e29d106"
}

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
_setupSteps: [...#Step] & [
	{name: "Check out", uses: _actions.checkout},
	{name: "Install pinned toolchain", uses: _actions.mise, with: cache: true},
]
