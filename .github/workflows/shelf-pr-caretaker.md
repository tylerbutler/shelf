---
name: Shelf PR Caretaker
run-name: "Shelf caretaker #${{ inputs.pr_number }}"
on:
  workflow_call:
    inputs:
      pr_number:
        type: string
        required: true
      review_id:
        type: string
        required: true
      base_sha:
        type: string
        required: true
      head_sha:
        type: string
        required: true
    secrets:
      RELEASE_APP_ID:
        required: true
      RELEASE_APP_PRIVATE_KEY:
        required: true
  workflow_dispatch:
    inputs:
      pr_number:
        description: PR number
        type: string
        required: true
      review_id:
        description: Exact submitted review ID
        type: string
        required: true
      base_sha:
        description: Exact live PR base SHA
        type: string
        required: true
      head_sha:
        description: Exact live PR head SHA
        type: string
        required: true
  roles: [admin, maintainer, write]
  bots: ["tylerbutler-release-bot[bot]", copilot]
  reaction: none
  status-comment: false
  steps:
    - name: Bind the trusted caller and review
      id: caretaker
      if: >-
        github.repository == 'tylerbutler/shelf' && github.ref == 'refs/heads/main' &&
        github.run_attempt <= 2 &&
        steps.check_membership.outputs.is_team_member == 'true'
      env:
        CALLER: ${{ github.workflow_ref }}
        PR_NUMBER: ${{ inputs.pr_number }}
        REVIEW_ID: ${{ inputs.review_id }}
        BASE: ${{ inputs.base_sha }}
        HEAD: ${{ inputs.head_sha }}
      run: |
        own=false
        case "$CALLER:$GITHUB_EVENT_NAME" in
          "$GITHUB_REPOSITORY/.github/workflows/shelf-pr-review.lock.yml@refs/heads/main:pull_request_target"|\
          "$GITHUB_REPOSITORY/.github/workflows/shelf-pr-review.lock.yml@refs/heads/main:workflow_dispatch")
            own=true ;;
          "$GITHUB_REPOSITORY/.github/workflows/shelf-caretaker-scan.yml@refs/heads/main:schedule"|\
          "$GITHUB_REPOSITORY/.github/workflows/shelf-pr-caretaker.lock.yml@refs/heads/main:workflow_dispatch") ;;
          *) echo 'Caretaker requires a defined caller on main.' >&2; exit 1 ;;
        esac
        [[ "$PR_NUMBER" =~ ^[1-9][0-9]{0,14}$ && "$REVIEW_ID" =~ ^[1-9][0-9]{0,14}$ ]]
        [[ "$BASE" =~ ^[0-9a-f]{40}$ && "$HEAD" =~ ^[0-9a-f]{40}$ ]]
        printf 'base_sha=%s\nhead_sha=%s\nreview_id=%s\nown_review=%s\n' \
          "$BASE" "$HEAD" "$REVIEW_ID" "$own" >> "$GITHUB_OUTPUT"
if: >-
  github.repository == 'tylerbutler/shelf' && github.ref == 'refs/heads/main' &&
  needs.pre_activation.outputs.head_sha != ''
concurrency:
  group: shelf-caretaker-${{ inputs.pr_number }}
  cancel-in-progress: false
  job-discriminator: ${{ inputs.pr_number }}-${{ inputs.review_id }}
permissions:
  actions: read
  copilot-requests: write
  pull-requests: read
checkout: false
tools:
  github: false
imports:
  - shared/shelf-pr-intake.md
  - shared/shelf-safe-outputs.md
timeout-minutes: 20
engine:
  id: copilot
  model: gpt-6.2-sol
jobs:
  pre-activation:
    outputs:
      base_sha: ${{ steps.caretaker.outputs.base_sha }}
      head_sha: ${{ steps.caretaker.outputs.head_sha }}
      review_id: ${{ steps.caretaker.outputs.review_id }}
      own_review: ${{ steps.caretaker.outputs.own_review }}
  reserve:
    name: "Reserve Shelf review ${{ inputs.pr_number }}/${{ inputs.review_id }}@${{ inputs.head_sha }}"
    needs: [snapshot, pre_activation]
    if: needs.snapshot.outputs.artifact_id != ''
    runs-on: ubuntu-latest
    timeout-minutes: 5
    permissions:
      actions: read
      checks: write
      contents: read
      pull-requests: read
    outputs:
      admitted: ${{ steps.reserve.outputs.admitted }}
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
      - id: reserve
        env:
          GH_TOKEN: ${{ github.token }}
          OWN_REVIEW: ${{ needs.pre_activation.outputs.own_review }}
          INTAKE_DIGEST: ${{ needs.snapshot.outputs.sha256 }}
        run: python3 .github/scripts/shelf_pr_caretaker.py reserve "$RUNNER_TEMP/shelf-intake/intake.json" "$INTAKE_DIGEST"
  agent:
    needs: [snapshot, reserve]
    if: needs.reserve.outputs.admitted == 'true'
  verify_candidate:
    needs: [snapshot, agent, detection, stage_candidate]
    runs-on: ubuntu-latest
    timeout-minutes: 15
    permissions:
      contents: read
    outputs:
      verified: ${{ steps.verify.outputs.verified }}
      digest: ${{ steps.verify.outputs.verified_digest }}
      artifact_id: ${{ steps.upload.outputs.artifact-id }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          ref: ${{ github.sha }}
          persist-credentials: false
      - uses: actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333 # v8.0.2
        with:
          artifact-ids: ${{ needs.snapshot.outputs.artifact_id }}
          path: ${{ runner.temp }}/shelf-intake
      - uses: actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333 # v8.0.2
        with:
          name: shelf-candidate-${{ inputs.pr_number }}-${{ inputs.review_id }}-${{ github.run_attempt }}
          path: ${{ runner.temp }}/shelf-candidate
      - id: verify
        env:
          INTAKE_DIGEST: ${{ needs.snapshot.outputs.sha256 }}
        run: |
          python3 .github/scripts/shelf_pr_caretaker.py verify "$RUNNER_TEMP/shelf-intake/intake.json" \
            "$INTAKE_DIGEST" "$RUNNER_TEMP/shelf-candidate/candidate.json" "$RUNNER_TEMP/verified.json"
      - id: upload
        if: steps.verify.outputs.verified == 'true'
        uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2
        with:
          name: shelf-verified-${{ inputs.pr_number }}-${{ inputs.review_id }}-${{ github.run_attempt }}
          path: ${{ runner.temp }}/verified.json
          if-no-files-found: error
  publish_fix:
    needs: [pre_activation, activation, snapshot, agent, detection, verify_candidate]
    if: needs.verify_candidate.outputs.verified == 'true'
    runs-on: ubuntu-latest
    timeout-minutes: 5
    permissions:
      contents: read
      pull-requests: read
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
          artifact-ids: ${{ needs.verify_candidate.outputs.artifact_id }}
          path: ${{ runner.temp }}/shelf-verified
      - id: app_token
        uses: actions/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510 # v3.3.0
        with:
          client-id: ${{ secrets.RELEASE_APP_ID }}
          private-key: ${{ secrets.RELEASE_APP_PRIVATE_KEY }}
          owner: tylerbutler
          repositories: shelf
          permission-contents: write
      - env:
          GH_TOKEN: ${{ github.token }}
          SHELF_COMMIT_TOKEN: ${{ steps.app_token.outputs.token }}
          OWN_REVIEW: ${{ needs.pre_activation.outputs.own_review }}
          INTAKE_DIGEST: ${{ needs.snapshot.outputs.sha256 }}
          VERIFIED_DIGEST: ${{ needs.verify_candidate.outputs.digest }}
        run: |
          python3 .github/scripts/shelf_pr_caretaker.py publish "$RUNNER_TEMP/shelf-intake/intake.json" \
            "$INTAKE_DIGEST" "$RUNNER_TEMP/shelf-verified/verified.json" "$VERIFIED_DIGEST"
  report_caretaker:
    needs: [snapshot, reserve, agent, detection, verify_candidate, publish_fix]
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
          ADMITTED: ${{ needs.reserve.outputs.admitted }}
          HEAD_SHA: ${{ needs.snapshot.outputs.head_sha }}
          INTAKE_FAILED: ${{ needs.snapshot.result == 'failure' || needs.reserve.result == 'failure' }}
          OUTCOME: ${{ needs.publish_fix.result == 'success' && 'success' || needs.verify_candidate.result == 'success' && needs.publish_fix.result == 'skipped' && 'neutral' || 'action_required' }}
        run: |
          if [[ -n "$HEAD_SHA" && ( "$ADMITTED" == true || "$INTAKE_FAILED" == true ) ]]; then
            python3 .github/scripts/shelf_pr_publish_review.py check 'Shelf PR caretaker' "$HEAD_SHA" "$OUTCOME"
            if [[ "$OUTCOME" == action_required ]]; then exit 1; fi
          fi
safe-outputs:
  report-incomplete: false
  report-missing-data: false
  report-missing-tool: false
  report-failure-as-issue: false
  report-failed-jobs: false
  jobs:
    stage_candidate:
      description: Stage one bounded patch proposal as data for independent verification.
      runs-on: ubuntu-latest
      permissions: {}
      inputs:
        intake_sha256:
          type: string
          required: true
          max-length: 64
        check:
          type: choice
          required: true
          options: [format-check, check, test, check-examples, report-only]
        evidence:
          type: string
          required: true
          max-length: 160
        edits:
          type: string
          required: true
          max-length: 65536
      steps:
        - run: cp "$GH_AW_AGENT_OUTPUT" "$RUNNER_TEMP/candidate.json"
        - uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2
          with:
            name: shelf-candidate-${{ inputs.pr_number }}-${{ inputs.review_id }}-${{ github.run_attempt }}
            path: ${{ runner.temp }}/candidate.json
            if-no-files-found: error
---

Address only the admitted review in the staged input for #${{ inputs.pr_number }}.
Propose an ordinary, small source fix only if unchanged Shelf checks can
reproduce the specific problem. Leave security decisions, ambiguous requests,
and behavior without independent evidence report-only. Do not propose changes
to workflows, dependencies, configuration, publication controls, or tests.

Call `stage_candidate` exactly once on completion. Set `intake_sha256` to
`${{ needs.snapshot.outputs.sha256 }}`. Specify which unchanged Just check can
reproduce the problem and give the exact failure diagnostic in `evidence`.
For `edits`, give a JSON array of up to four `{ "path": "...", "before": "...",
"after": "..." }` entries. Each `before` must match exactly once in its file.
Keep the combined replacement text under 16 KiB.
If no verified fix is possible, use `report-only`, a concise reason, and `[]`.
Do not execute, commit, publish, reply, or resolve threads.

The initial-review publisher calls this workflow directly. The trusted-main scan
checks for external submissions every 15 minutes. A review must still be
actionable and on the current head when the publisher checks it. The verifier
uses main's test harness and only accepts edits to changed source files. A
successful commit does not close review threads; resolution requires a separate
judgment that the fix addresses the whole request.
