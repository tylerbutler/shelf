---
name: Shelf Initial PR Review Preview
run-name: "Shelf initial review #${{ github.event.pull_request.number || inputs.pr_number }}"
on:
  pull_request_target:
    branches: [main]
    types: [opened, ready_for_review]
    acknowledge-risk: true
  workflow_dispatch:
    inputs:
      pr_number:
        description: Open Shelf PR number (for PRs that missed their initial review)
        required: true
        type: number
  roles: [admin, maintainer, write]
  reaction: none
  status-comment: false
  permissions:
    actions: read
    pull-requests: read
  steps:
    - name: Admit the first review for this PR
      id: initial_review
      if: >-
        github.repository == 'tylerbutler/shelf' &&
        github.run_attempt <= 2 &&
        steps.check_membership.outputs.is_team_member == 'true' &&
        (github.event_name != 'workflow_dispatch' || github.ref == 'refs/heads/main') &&
        (github.event_name != 'pull_request_target' || github.event.pull_request.head.repo.id == github.repository_id) &&
        github.event.pull_request.draft != true
      env:
        GH_TOKEN: ${{ github.token }}
        PR_NUMBER: ${{ github.event.pull_request.number || inputs.pr_number }}
        EVENT_HEAD: ${{ github.event.pull_request.head.sha }}
      run: |
        [[ "$PR_NUMBER" =~ ^[1-9][0-9]*$ ]]
        pr=$(gh api "repos/$GITHUB_REPOSITORY/pulls/$PR_NUMBER")
        head=$(jq -er '.head.sha | strings | select(test("^[0-9a-f]{40}$"))' <<< "$pr")
        if ! jq -e '.state == "open" and .draft == false and .base.ref == "main"' <<< "$pr" >/dev/null; then
          exit 0
        fi
        if [[ -n "$EVENT_HEAD" && "$EVENT_HEAD" != "$head" ]]; then
          exit 0
        fi

        # A draft toggle or manual dispatch must not start a second review.
        runs=$(gh api --paginate "repos/$GITHUB_REPOSITORY/actions/workflows/shelf-pr-review.lock.yml/runs?per_page=100" |
          jq -r --arg title "Shelf initial review #$PR_NUMBER" --arg self "$GITHUB_RUN_ID" \
            '.workflow_runs[] | select(.display_title == $title and .status == "completed" and (.id | tostring) != $self) | .id')
        for run in $runs; do
          attempted=$(gh api --paginate "repos/$GITHUB_REPOSITORY/actions/runs/$run/jobs?filter=all&per_page=100" |
            jq -sr 'any([.[] | .jobs[]][]; .name == "agent" and .started_at != null and .conclusion != "skipped")')
          if [[ "$attempted" == true ]]; then
            echo "Initial review already attempted in run $run."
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
        echo "head_sha=$head" >> "$GITHUB_OUTPUT"
if: >-
  github.repository == 'tylerbutler/shelf' &&
  github.run_attempt <= 2 &&
  (github.event_name != 'workflow_dispatch' || github.ref == 'refs/heads/main') &&
  github.event.pull_request.draft != true &&
  needs.pre_activation.outputs.head_sha != ''
jobs:
  pre-activation:
    outputs:
      head_sha: ${{ steps.initial_review.outputs.head_sha }}
concurrency:
  group: shelf-initial-review-${{ github.event.pull_request.number || inputs.pr_number }}
  cancel-in-progress: false
  job-discriminator: ${{ github.run_id }}
permissions:
  actions: read
  contents: read
  copilot-requests: write
  pull-requests: read
  checks: read
checkout: false
timeout-minutes: 15
imports:
  - shared/shelf-preview.md
tools:
  github:
    toolsets: [repos, pull_requests, actions]
---

Do the initial review of Shelf PR #${{ github.event.pull_request.number || inputs.pr_number }} at `${{ needs.pre_activation.outputs.head_sha }}`. Read the diff and relevant surrounding code through read-only GitHub tools. If the PR head differs before or after you inspect the diff, report that the review is stale and omit a verdict. Do not check out the PR or execute its code.

Look for correctness and regression risks, API compatibility, test gaps, defensive security concerns, and avoidable cost. Where relevant, check BEAM process ownership, lifecycle, mailbox behavior, and ETS/DETS persistence. For each actionable finding, give severity, file and line, and the consequence. Report which existing checks you could verify at the reviewed revision. Do not repeat lint findings or add an approval.
