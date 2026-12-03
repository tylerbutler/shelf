---
name: Shelf Issue Worker Preview
run-name: "Shelf issue preview #${{ github.event.issue.number || inputs.issue_number }}"
on:
  issues:
    types: [labeled]
  workflow_dispatch:
    inputs:
      issue_number:
        description: Open Shelf issue number
        required: true
        type: number
  roles: [admin, maintainer, write]
  reaction: none
  status-comment: false
  permissions:
    actions: read
  steps:
    - name: Admit one preview per issue and main revision
      id: issue_preview
      if: >-
        github.repository == 'tylerbutler/shelf' &&
        github.ref == 'refs/heads/main' &&
        github.run_attempt <= 2 &&
        steps.check_membership.outputs.is_team_member == 'true' &&
        (github.event_name == 'workflow_dispatch' ||
          (github.event.issue.state == 'open' &&
            (github.event.label.name == 'agent-fix' || github.event.label.name == 'bug')))
      env:
        GH_TOKEN: ${{ github.token }}
        ISSUE_NUMBER: ${{ github.event.issue.number || inputs.issue_number }}
      run: |
        [[ "$ISSUE_NUMBER" =~ ^[1-9][0-9]*$ ]]
        runs=$(gh api --paginate "repos/$GITHUB_REPOSITORY/actions/workflows/shelf-issue-worker.lock.yml/runs?head_sha=$GITHUB_SHA&status=completed&per_page=100" |
          jq -r --arg title "Shelf issue preview #$ISSUE_NUMBER" --arg self "$GITHUB_RUN_ID" \
            '.workflow_runs[] | select(.display_title == $title and (.id | tostring) != $self) | .id')
        for run in $runs; do
          attempted=$(gh api --paginate "repos/$GITHUB_REPOSITORY/actions/runs/$run/jobs?filter=all&per_page=100" |
            jq -sr 'any([.[] | .jobs[]][]; .name == "agent" and .started_at != null and .conclusion != "skipped")')
          if [[ "$attempted" == true ]]; then
            echo "Issue preview already attempted in run $run."
            exit 0
          fi
        done
        if [[ "$GITHUB_RUN_ATTEMPT" == 2 ]]; then
          succeeded=$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/attempts/1/jobs" |
            jq -r 'any([.jobs[]][]; .name == "agent" and .conclusion == "success")')
          if [[ "$succeeded" == true ]]; then
            exit 0
          fi
        fi
        echo "base_sha=$GITHUB_SHA" >> "$GITHUB_OUTPUT"
if: github.run_attempt <= 2 && needs.pre_activation.outputs.base_sha != ''
jobs:
  pre-activation:
    outputs:
      base_sha: ${{ steps.issue_preview.outputs.base_sha }}
concurrency:
  group: shelf-issue-preview-${{ github.event.issue.number || inputs.issue_number }}
  cancel-in-progress: false
  job-discriminator: ${{ github.run_id }}
permissions:
  contents: read
  copilot-requests: write
  issues: read
  pull-requests: read
checkout: false
timeout-minutes: 15
imports:
  - shared/shelf-preview.md
tools:
  github:
    toolsets: [repos, issues, pull_requests]
---

Assess Shelf issue #${{ github.event.issue.number || inputs.issue_number }} against revision `${{ needs.pre_activation.outputs.base_sha }}` of `main`. Stop if it is closed, is a pull request, or already has a plausible fix in an open PR. Look for duplicate issues. Escalate unclear acceptance criteria, product decisions, broad changes, and potential security reports. For security reports, do not develop or reproduce an exploit or publish details.

For a scoped issue, report the smallest proposed fix, affected files, acceptance criteria, and tests to run. Include a short patch sketch if it clarifies the change. Plan a linked draft PR and a Trellis fragment only for a user-facing change. Do not run checks or claim a verified fix in this preview.
