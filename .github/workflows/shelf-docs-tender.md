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
engine:
  id: copilot
  model: gpt-6.2-sol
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
      - src/**
      - test/**
      - examples/src/**
      - examples/test/**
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

Make one small docs-only fix batch with file-level evidence. Read `PRODUCT.md` and `DESIGN.md` before website documentation work. Keep changes to READMEs, prose documentation, and comments in existing Gleam or Erlang source files under `src/`, `test/`, `examples/src/`, and `examples/test/`. Source comments include Gleam module documentation (`////`), public API documentation (`///`), ordinary comments (`//`), and Erlang `%` comments. Documentation examples must stay inside comments or documentation fences.

Source-file edits must change comments only. Do not change executable code, imports, attributes, types, function signatures, string literals, assertions, or example behavior. Do not create, delete, rename, or move source files. Do not change dependencies, configuration, workflows, agent instructions, or generated files. Do not add a changelog fragment. Inspect the final source diff and confirm that all non-comment content is unchanged; include this confirmation and the affected source paths in the PR.

Run the applicable existing validation: `just docs` for library/API documentation changes, `just format-check`, `just check`, and `just test` for source-comment changes, `just check-examples` for example documentation or comment changes, and `just build-site` for site changes. Do not claim external URL verification without evidence. If checks fail or required evidence is unavailable, report the blocker instead of requesting a PR.

Commit the patch on exactly `agent-docs/${{ env.SHELF_DOCS_REVISION }}` and request one `create_pull_request` against `main`. Include the findings addressed, source paths, and actual check results. If no finding justifies a patch or an open PR covers it, use the check-run report without creating an empty PR.

This workflow remains manual. Safe outputs publish a draft PR under gh-aw's default policy and request human review; no approval or merge is enabled.

The revision-scoped branch prevents duplicate publication for the same main revision. If a failed publication leaves that branch without a PR, inspect and recover it before retrying; the handler will not replace an existing branch.

After a failed run, `shelf-agent-failure.yml` opens a failure issue with a link to the run attempt, or comments on the existing open failure issue. It covers setup and incomplete-work failures without executing repository code or publishing agent-generated text. Close the failure issue after recovery; a later failure can open a new issue.
