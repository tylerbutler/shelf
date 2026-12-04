---
safe-outputs:
  staged: false
  create-issue: false
  report-failure-as-issue: false
  report-failed-jobs: false
  report-incomplete: false
  report-missing-data: false
  report-missing-tool: false
  threat-detection:
    model: gpt-6.2-sol
    report-as-issue: false
    continue-on-error: false
---

Use the configured check-run output once to report the target, revision, checks and their results, or the exact blocker. Distinguish missing evidence from a passing check and a publication request from a published result. Do not report a proposed patch as a verified fix.
