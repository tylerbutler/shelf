"""Publish one COMMENT from a validated initial-review output."""

import json
import os
from pathlib import Path
import re
import sys

from shelf_pr_intake import (ELIGIBLE, MAX_PATCH, REPOSITORY, api, current_pr,
                            envelope, initial_review_marker, number, oid, require)


def data_item(path, kind, digest):
    file = Path(path)
    require(file.stat().st_size <= 2 * MAX_PATCH, "Agent output exceeds the size limit")
    items = json.loads(file.read_bytes())["items"]
    selected = [item for item in items if item["type"] == kind]
    require(len(selected) == 1 and selected[0]["intake_sha256"] == digest and
            not any(item["type"] in {"report_incomplete", "report_missing_data", "report_missing_tool"}
                    for item in items),
            "Expected exactly one output bound to this intake")
    return selected[0]


def display_text(value, limit):
    require(isinstance(value, str) and 0 < len(value.encode()) <= limit and
            all(ord(char) >= 32 or char in "\n\t" for char in value), "Invalid review text")
    return value.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace("@", "@\u200b")


def addition_anchors(diff):
    path, line = None, None
    anchors = set()
    for row in diff.split("\n"):
        if row.startswith("diff --git "):
            path, line = None, None
        elif line is None and row.startswith("+++ b/"):
            path = row[6:].rstrip("\t")
        elif match := re.match(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@", row):
            line = int(match[1])
        elif path is not None and line is not None and row.startswith(("+", " ")):
            if row.startswith("+"):
                anchors.add((path, line))
            line += 1
    return anchors


def publish(intake, item):
    pr_number = intake["pr"]
    head = intake["head"]
    marker = initial_review_marker(pr_number, intake["base"], head)
    endpoint = f"repos/{REPOSITORY}/pulls/{pr_number}/reviews"
    summary = display_text(item["summary"], 5000)
    findings = json.loads(item["findings"])
    require(isinstance(findings, list) and len(findings) <= 10, "Invalid inline finding count")
    anchors = addition_anchors(intake["diff"])
    comments, seen = [], set()
    for finding in findings:
        require(isinstance(finding, dict) and set(finding) == {"path", "line", "body"},
                "Invalid inline finding")
        path, line = finding["path"], finding["line"]
        require(isinstance(path, str) and type(line) is int and (path, line) in anchors and
                (path, line) not in seen, "Finding does not uniquely match a staged addition")
        seen.add((path, line))
        comments.append({"path": path, "line": line, "side": "RIGHT",
                         "body": display_text(finding["body"], 1200)})
    pr = current_pr(pr_number)
    require((pr["base"]["sha"], pr["head"]["sha"]) == (intake["base"], head),
            "PR revision changed before review publication")
    prior = [review for page in api(f"{endpoint}?per_page=100", paginate=True) for review in page
             if (review.get("user") or {}).get("login") == "github-actions[bot]" and
             review["state"] == "COMMENTED" and review["commit_id"] == head and
             marker in (review["body"] or "")]
    require(len(prior) <= 1, "Multiple initial review receipts match the revision")
    if prior:
        review = prior[0]
    else:
        pr = current_pr(pr_number)
        require((pr["base"]["sha"], pr["head"]["sha"]) == (intake["base"], head),
                "PR revision changed before creating the review")
        review = api(endpoint, method="POST", payload={"event": "COMMENT", "commit_id": head,
                     "body": f"{summary}\n\nReviewed `{head}`.\n\n{marker}", "comments": comments})
    require(review["state"] == "COMMENTED" and review["commit_id"] == head and
            review["user"]["login"] == "github-actions[bot]" and marker in (review["body"] or ""),
            "Published review did not match the admitted head")
    pr = current_pr(pr_number)
    require((pr["base"]["sha"], pr["head"]["sha"]) == (intake["base"], head),
            "PR changed after publication; Caretaker was not admitted")
    with open(os.environ["GITHUB_OUTPUT"], "a") as outputs:
        print(f"review_id={number(review['id'])}", file=outputs)
        print(f"pr_number={pr_number}", file=outputs)
        print(f"base_sha={intake['base']}", file=outputs)
        print(f"head_sha={head}", file=outputs)
        eligible = intake["branch"] not in {"main", "release/pending"} and all(
            ELIGIBLE.fullmatch(path) for entry in intake["paths"] for path in entry["paths"])
        print(f"caretaker_eligible={str(eligible).lower()}", file=outputs)


def record_check(label, head, outcome):
    head = oid(head)
    require(outcome in {"success", "action_required", "neutral"}, "Invalid workflow outcome")
    url = f"https://github.com/{REPOSITORY}/actions/runs/{number(os.environ['GITHUB_RUN_ID'])}"
    api(f"repos/{REPOSITORY}/check-runs", method="POST", payload={
        "name": label, "head_sha": head, "status": "completed", "conclusion": outcome,
        "details_url": url, "output": {"title": label, "summary": {
            "success": "Published output passed the workflow gates.",
            "action_required": "Workflow could not publish a verified result; see the linked run.",
            "neutral": "No change was published; see the linked run.",
        }[outcome]},
    })


if __name__ == "__main__":
    try:
        if sys.argv[1] == "check":
            record_check(*sys.argv[2:])
        else:
            artifact, response, digest = sys.argv[1:]
            publish(envelope(artifact, digest), data_item(response, "stage_findings", digest))
    except (ValueError, KeyError, OSError, TypeError) as exc:
        sys.exit(f"Shelf review publication blocked: {exc}")
