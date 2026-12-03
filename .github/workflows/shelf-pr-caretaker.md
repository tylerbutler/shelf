---
name: Shelf PR Caretaker Preview
run-name: "Shelf caretaker preview #${{ inputs.pr_number }}"
on:
  workflow_dispatch:
    inputs:
      pr_number:
        description: Open Shelf PR number
        required: true
        type: number
  roles: [admin, maintainer, write]
  reaction: none
  status-comment: false
if: github.repository == 'tylerbutler/shelf' && github.ref == 'refs/heads/main' && github.run_attempt <= 2
concurrency:
  group: shelf-caretaker-preview-${{ inputs.pr_number }}
  cancel-in-progress: false
  job-discriminator: ${{ github.run_id }}
permissions:
  actions: read
  contents: read
  copilot-requests: write
  issues: read
  pull-requests: read
  checks: read
checkout: false
timeout-minutes: 15
imports:
  - shared/shelf-preview.md
tools:
  github:
    toolsets: [repos, issues, pull_requests, actions]
---

Inspect feedback on Shelf PR #${{ inputs.pr_number }}. Record its live head SHA and whether its source is a fork. Stop on closed or draft PRs. Read the unresolved review feedback, the diff, and available CI evidence. Distinguish direct human requests from bot suggestions. Do not infer current write access from an author association.

Suggest a focused fix and validation for each actionable thread. Include thread links without copying unnecessary comment text. Flag conflicting requests, failed or missing required checks, and changes outside the PR scope. On a fork, give suggestions only.

For later merge automation, flag whether the diff is limited to documentation prose. Exclude release PRs, workflows, permissions, dependencies, executable examples, and site configuration. Any other change would need independent human approval on the exact head. This preview does not authorize anything.
