// Comment `/ci`, `run ci` or `запусти ci` on a pull request to run the CI
// workflow for its last commit. It needs write access to the repository.
// GitHub starts this workflow from the default branch, and the shared
// workflow never runs code of the pull request.
package ci

workflows: "ci-command": #Workflow & {
	name: "CI command"
	on: issue_comment: types: ["created"]
	permissions: {}
	// One group per comment, so that a later comment never drops the command.
	concurrency: {
		group:                "ci-command-${{ github.event.comment.id }}"
		"cancel-in-progress": true
	}
	jobs: command: {
		permissions: {
			actions:         "write"
			contents:        "read"
			"pull-requests": "write"
			statuses:        "write"
		}
		uses: _reusable.command
	}
}
