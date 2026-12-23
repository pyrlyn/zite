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
	...
}

#Workflow: {
	name: string
	on:   _
	permissions: [string]: "read" | "write" | "none"
	concurrency?: _
	jobs: [string]: #Job
}

_actions: {
	// SonarSource/sonarqube-scan-action v9.0.0
	sonar: "SonarSource/sonarqube-scan-action@df8fcbf68e4d0aa897a60b23717c13dec6bfe079"
	// actions/checkout v7.0.1
	checkout: "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1"
	// jdx/mise-action v5.6.0
	mise: "jdx/mise-action@138657d3802327733c2c415677eb495ff96a46ca"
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
