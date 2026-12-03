---
name: Shelf Documentation Tender Preview
on:
  workflow_dispatch:
  roles: [admin, maintainer, write]
  reaction: none
  status-comment: false
if: github.repository == 'tylerbutler/shelf' && github.ref == 'refs/heads/main' && github.run_attempt <= 2
concurrency:
  group: shelf-docs-preview
  cancel-in-progress: false
  job-discriminator: ${{ github.run_id }}
env:
  SHELF_DOCS_REVISION: ${{ github.sha }}
permissions:
  contents: read
  copilot-requests: write
  pull-requests: read
checkout: false
timeout-minutes: 15
imports:
  - shared/shelf-preview.md
tools:
  github:
    toolsets: [repos, pull_requests]
---

Inspect Shelf documentation at `${{ env.SHELF_DOCS_REVISION }}`. Look for broken internal links, outdated examples, and claims that disagree with the public API or ETS/DETS behavior. Read generated pages only as evidence; locate the source to fix. Check for an open PR covering the same work.

Propose one small docs-only batch with file paths, evidence, and suggested changes. Name the existing validation that applies: `just docs`, `just check-examples`, or `just build-site`. This preview does not run those commands or verify external URLs. If none of the findings justify a patch, say so. Do not suggest a changelog entry for documentation-only work.
