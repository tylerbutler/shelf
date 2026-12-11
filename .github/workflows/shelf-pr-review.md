---
name: Shelf Initial PR Review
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
      retry:
        description: Retry a failed review publication after inspecting the previous run
        default: false
        type: boolean
  roles: [admin, maintainer, write]
  bots: ["tylerbutler-release-bot[bot]"]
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
        RETRY: ${{ github.event_name == 'workflow_dispatch' && inputs.retry || false }}
      run: |
        [[ "$PR_NUMBER" =~ ^[1-9][0-9]*$ ]]
        pr=$(gh api "repos/$GITHUB_REPOSITORY/pulls/$PR_NUMBER")
        head=$(jq -er '.head.sha | strings | select(test("^[0-9a-f]{40}$"))' <<< "$pr")
        base=$(jq -er '.base.sha | strings | select(test("^[0-9a-f]{40}$"))' <<< "$pr")
        if ! jq -e --arg repo "$GITHUB_REPOSITORY" '.state == "open" and .draft == false and
          .base.ref == "main" and .head.repo.full_name == $repo' <<< "$pr" >/dev/null; then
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
          if [[ "$attempted" == true && "$RETRY" != true ]]; then
            echo "Initial review already attempted in run $run."
            exit 0
          fi
        done
        if [[ "$GITHUB_RUN_ATTEMPT" == 2 ]]; then
          succeeded=$(gh api --paginate "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/attempts/1/jobs?per_page=100" |
            jq -sr 'any([.[] | .jobs[]][]; .name == "publish_review" and .conclusion == "success")')
          if [[ "$succeeded" == true ]]; then
            exit 0
          fi
        fi
        echo "head_sha=$head" >> "$GITHUB_OUTPUT"
        echo "base_sha=$base" >> "$GITHUB_OUTPUT"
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
      base_sha: ${{ steps.initial_review.outputs.base_sha }}
      review_id: ''
      own_review: 'false'
  publish_review:
    needs: [snapshot, agent, detection, stage_findings]
    runs-on: ubuntu-latest
    permissions:
      contents: read
      pull-requests: write
    outputs:
      review_id: ${{ steps.publish.outputs.review_id }}
      pr_number: ${{ steps.publish.outputs.pr_number }}
      base_sha: ${{ steps.publish.outputs.base_sha }}
      head_sha: ${{ steps.publish.outputs.head_sha }}
      caretaker_eligible: ${{ steps.publish.outputs.caretaker_eligible }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          ref: ${{ github.sha }}
          sparse-checkout: .github/scripts
          persist-credentials: false
      - uses: actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333 # v8.0.2
        with:
          artifact-ids: ${{ needs.snapshot.outputs.artifact_id }}
          path: ${{ runner.temp }}/shelf-intake
      - uses: actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333 # v8.0.2
        with:
          name: shelf-review-findings-${{ github.run_attempt }}
          path: ${{ runner.temp }}/shelf-findings
      - id: publish
        env:
          GH_TOKEN: ${{ github.token }}
          INTAKE_DIGEST: ${{ needs.snapshot.outputs.sha256 }}
        run: |
          python3 .github/scripts/shelf_pr_publish_review.py \
            "$RUNNER_TEMP/shelf-intake/intake.json" "$RUNNER_TEMP/shelf-findings/findings.json" "$INTAKE_DIGEST"
  caretaker:
    needs: [publish_review]
    if: needs.publish_review.outputs.review_id != '' && needs.publish_review.outputs.caretaker_eligible == 'true'
    uses: ./.github/workflows/shelf-pr-caretaker.lock.yml
    permissions:
      actions: read
      checks: write
      contents: read
      copilot-requests: write
      pull-requests: read
    with:
      pr_number: ${{ needs.publish_review.outputs.pr_number }}
      review_id: ${{ needs.publish_review.outputs.review_id }}
      base_sha: ${{ needs.publish_review.outputs.base_sha }}
      head_sha: ${{ needs.publish_review.outputs.head_sha }}
    secrets:
      RELEASE_APP_ID: ${{ secrets.RELEASE_APP_ID }}
      RELEASE_APP_PRIVATE_KEY: ${{ secrets.RELEASE_APP_PRIVATE_KEY }}
  report_review:
    needs: [snapshot, agent, detection, publish_review]
    detection-gate: status-only
    if: always() && !cancelled()
    runs-on: ubuntu-latest
    timeout-minutes: 5
    permissions:
      contents: read
      checks: write
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          ref: ${{ github.sha }}
          sparse-checkout: .github/scripts
          persist-credentials: false
      - env:
          GH_TOKEN: ${{ github.token }}
          HEAD_SHA: ${{ needs.snapshot.outputs.head_sha }}
          OUTCOME: ${{ needs.publish_review.result == 'success' && 'success' || 'action_required' }}
        run: |
          if [[ -n "$HEAD_SHA" ]]; then
            python3 .github/scripts/shelf_pr_publish_review.py check 'Shelf PR review' "$HEAD_SHA" "$OUTCOME"
            if [[ "$OUTCOME" == action_required ]]; then exit 1; fi
          fi
concurrency:
  group: shelf-initial-review-${{ github.event.pull_request.number || inputs.pr_number }}
  cancel-in-progress: false
  job-discriminator: ${{ github.run_id }}
permissions:
  actions: read
  copilot-requests: write
  pull-requests: read
  checks: read
checkout: false
tools:
  github: false
timeout-minutes: 15
engine:
  id: copilot
  model: gpt-6.2-sol
imports:
  - shared/shelf-pr-intake.md
  - shared/shelf-safe-outputs.md
network: defaults
safe-outputs:
  report-incomplete: false
  report-missing-data: false
  report-missing-tool: false
  report-failure-as-issue: false
  report-failed-jobs: false
  jobs:
    stage_findings:
      description: Stage the review findings as data for a separate publisher.
      runs-on: ubuntu-latest
      permissions: {}
      inputs:
        intake_sha256:
          type: string
          required: true
          max-length: 64
        summary:
          type: string
          required: true
          max-length: 5000
        findings:
          type: string
          required: true
          max-length: 20000
      steps:
        - run: cp "$GH_AW_AGENT_OUTPUT" "$RUNNER_TEMP/findings.json"
        - uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2
          with:
            name: shelf-review-findings-${{ github.run_attempt }}
            path: ${{ runner.temp }}/findings.json
            if-no-files-found: error
---

Review Shelf PR #${{ github.event.pull_request.number || inputs.pr_number }} using
the staged diff for `${{ needs.pre_activation.outputs.head_sha }}`.

Look for correctness and regression risks, API compatibility, test gaps, defensive security concerns, and avoidable cost. Where relevant, check BEAM process ownership, lifecycle, mailbox behavior, and ETS/DETS persistence. For each actionable finding, give severity, file and line, and the consequence. Do not repeat lint findings.

Call `stage_findings` exactly once on a completed review. Set `intake_sha256`
to `${{ needs.snapshot.outputs.sha256 }}`. Give a concise `summary` and a
JSON array in `findings` with at most ten `{ "path": "...", "line": 1, "body":
"..." }` entries. Each line must be an addition in the staged diff. Put
other findings in the summary. If there are no actionable findings, say so
and pass `[]`. This job does not run tests or publish reviews.

The initial review is limited to eligible non-draft same-repository PRs. Manual dispatch with `pr_number` supports a missed review; set `retry: true` only after inspecting a failed publication. The actor gate admits collaborators with admin, maintainer, or write access and `tylerbutler-release-bot[bot]`. Publication uses `GITHUB_TOKEN`; a successful eligible review calls the Caretaker workflow directly instead of relying on a review event.

After a failed run, `shelf-agent-failure.yml` comments on the source PR with a link to the run attempt, including setup and incomplete-work failures.
