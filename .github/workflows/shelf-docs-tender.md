---
name: Shelf Documentation Tender
on:
  workflow_dispatch:
  roles: [admin, maintainer, write]
  reaction: none
  status-comment: false
if: github.repository == 'tylerbutler/shelf' && github.ref == 'refs/heads/main' && github.run_attempt <= 2
concurrency:
  group: shelf-docs-fix
  cancel-in-progress: false
  job-discriminator: ${{ github.run_id }}
env:
  SHELF_DOCS_REVISION: ${{ github.sha }}
permissions:
  contents: read
  copilot-requests: write
  pull-requests: read
checkout:
  pull-request: false
timeout-minutes: 30
imports:
  - shared/shelf-code.md
  - shared/shelf-safe-outputs.md
steps:
  - name: Install the pinned site toolchain
    uses: jdx/mise-action@5228313ee0372e111a38da051671ca30fc5a96db # ratchet:jdx/mise-action@v3
    with:
      install_args: node
    env:
      MISE_UPGRADE_AUTO_PRUNE: "false"
      MISE_CACHE_PRUNE_AGE: 0s
  - name: Prepare locked website dependencies from trusted main
    run: |
      corepack enable
      cd website || exit 1
      corepack install
      pnpm install --frozen-lockfile --ignore-scripts
tools:
  github:
    toolsets: [repos, pull_requests]
    allowed: [list_pull_requests, search_pull_requests, pull_request_read]
    allowed-repos: [tylerbutler/shelf]
    min-integrity: approved
safe-outputs:
  create-check-run:
    name: Shelf documentation tender
  create-pull-request:
    github-app:
      client-id: ${{ secrets.RELEASE_APP_ID }}
      private-key: ${{ secrets.RELEASE_APP_PRIVATE_KEY }}
      owner: tylerbutler
      repositories: [shelf]
    github-token-for-extra-empty-commit: none
    base-branch: main
    allowed-branches:
      - agent-docs/${{ github.sha }}
    preserve-branch-name: true
    stacked: false
    max: 1
    max-patch-files: 15
    max-patch-size: 256
    fallback-as-issue: false
    if-no-changes: error
    reviewers: [tylerbutler]
    allowed-files:
      - README.md
      - examples/README.md
      - website/src/content/docs/*.md
      - website/src/content/docs/*.mdx
      - website/src/content/docs/**/*.md
      - website/src/content/docs/**/*.mdx
    protected-files:
      policy: blocked
      exclude:
        - /README.md
        - /examples/README.md
---

Inspect the local trusted-main checkout at `${{ env.SHELF_DOCS_REVISION }}`. Look for broken internal links, outdated examples, and claims that disagree with the public API or ETS/DETS behavior. Read generated pages only as evidence; edit their source. Check open PRs for the same work and stop rather than duplicate one.

Make one small docs-only fix batch with file-level evidence. Read `PRODUCT.md` and `DESIGN.md` before website documentation work. Keep changes to READMEs and prose documentation, with examples only inside documentation fences. Do not change executable examples, public API documentation in source, dependencies, configuration, workflows, agent instructions, or generated files. Do not add a changelog fragment.

Run the applicable existing validation: `just docs`, `just check-examples`, and `just build-site` for site changes. Do not claim external URL verification without evidence. If checks fail or required evidence is unavailable, report the blocker instead of requesting a PR.

Commit the patch on exactly `agent-docs/${{ env.SHELF_DOCS_REVISION }}` and request one `create_pull_request` against `main`. Include the findings addressed, source paths, and actual check results. If no finding justifies a patch or an open PR covers it, use the check-run report without creating an empty PR.

This workflow remains manual. Safe outputs publish a draft PR under gh-aw's default policy and request human review; no approval or merge is enabled.

The revision-scoped branch prevents duplicate publication for the same main revision. If a failed publication leaves that branch without a PR, inspect and recover it before retrying; the handler will not replace an existing branch.

After a failed run, `shelf-agent-failure.yml` opens a failure issue with a link to the run attempt, or comments on the existing open failure issue. It covers setup and incomplete-work failures without executing repository code or publishing agent-generated text. Close the failure issue after recovery; a later failure can open a new issue.
