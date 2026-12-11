"""Stage an immutable Shelf PR input without checking out PR code."""

import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


REPOSITORY = "tylerbutler/shelf"
MAX_PATCH = 512 * 1024
MAX_FEEDBACK = 64 * 1024
MAX_FILES = 300
SHA = re.compile(r"[0-9a-f]{40}")
PATH = re.compile(r"[A-Za-z0-9_.@+ /-]{1,256}")
ELIGIBLE = re.compile(r"(?:src/.+|test/.+|examples/(?:src/.+|test/.+|README\.md)"
                      r"|README\.md|\.changes/unreleased/[^/]+\.toml)")
BOTS = {"tylerbutler-release-bot[bot]", "copilot[bot]", "copilot-swe-agent[bot]"}


class ApiError(ValueError):
    def __init__(self, status):
        self.status = status
        super().__init__(f"GitHub API request failed (HTTP {status})")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def run(args, limit=MAX_PATCH, data=None, env=None):
    with tempfile.TemporaryFile() as output, tempfile.TemporaryFile() as errors:
        result = subprocess.run(args, input=data, stdout=output, stderr=errors,
                                env=env, timeout=90, check=False)
        if result.returncode and args[:2] == ["gh", "api"]:
            errors.seek(0)
            match = re.search(rb"\(HTTP (\d{3})\)", errors.read(16384))
            if match:
                raise ApiError(int(match[1]))
        require(result.returncode == 0, f"{args[0]} {args[1]} failed ({result.returncode})")
        require(output.tell() <= limit, f"{args[0]} {args[1]} exceeded the output limit")
        output.seek(0)
        return output.read()


def api(endpoint, *, paginate=False, payload=None, method=None, token=None):
    args = ["gh", "api", endpoint]
    if paginate:
        args += ["--paginate", "--slurp"]
    if method:
        args += ["--method", method]
    if payload is not None:
        args += ["--input", "-"]
    env = {**os.environ, "GH_TOKEN": token} if token is not None else None
    return json.loads(run(args, limit=2 * MAX_PATCH, env=env, data=(
        json.dumps(payload).encode() if payload is not None else None)))


def number(value):
    require(re.fullmatch(r"[1-9][0-9]{0,14}", str(value)), "Invalid GitHub identifier")
    return int(value)


def oid(value):
    require(isinstance(value, str) and SHA.fullmatch(value), "Invalid commit SHA")
    return value


def current_pr(pr_number, *, caretaker=False):
    pr = api(f"repos/{REPOSITORY}/pulls/{number(pr_number)}")
    repository_id = number(os.environ["GITHUB_REPOSITORY_ID"])
    require(os.environ["GITHUB_REPOSITORY"] == REPOSITORY, "Wrong workflow repository")
    require(pr["base"]["repo"]["id"] == repository_id and
            (pr["head"]["repo"] or {}).get("id") == repository_id and
            pr["base"]["ref"] == "main" and pr["state"] == "open" and not pr["draft"],
            "PR is no longer an open, ready, same-repository PR to main")
    if caretaker:
        require(pr["head"]["ref"] not in {"main", "release/pending"}, "Excluded PR branch")
    return pr


def initial_review_marker(pr_number, base, head):
    return f"<!-- shelf-initial-review:{number(pr_number)}:{oid(base)}:{oid(head)} -->"


def read_review(pr_number, review_id, head, *, own_base=None):
    review = api(f"repos/{REPOSITORY}/pulls/{number(pr_number)}/reviews/{number(review_id)}")
    require(review["id"] == number(review_id) and review["commit_id"] == head and
            review.get("submitted_at") and review["state"] in {"COMMENTED", "CHANGES_REQUESTED"},
            "Review is not an actionable submission on the admitted head")
    author = review["user"]
    login = author["login"].lower()
    if own_base is not None:
        require(author["type"] == "Bot" and login == "github-actions[bot]" and
                review["state"] == "COMMENTED" and
                initial_review_marker(pr_number, own_base, head) in (review["body"] or ""),
                "Review is not the validated initial review")
    elif author["type"] == "Bot":
        require(login in BOTS, "Review bot is not on the Shelf allowlist")
    else:
        require(author["type"] == "User" and re.fullmatch(r"[a-z0-9-]{1,39}", login),
                "Invalid reviewer identity")
        access = api(f"repos/{REPOSITORY}/collaborators/{login}/permission")
        require(access["user"]["id"] == author["id"] and access["permission"] in
                {"admin", "maintain", "write"}, "Reviewer does not have write access")
    return review


def review_feedback(pr_number, review_id, head, *, own_base=None):
    review = read_review(pr_number, review_id, head, own_base=own_base)
    endpoint = f"repos/{REPOSITORY}/pulls/{pr_number}/reviews/{review_id}/comments?per_page=100"
    comments = api(endpoint)
    require(len(comments) < 100, "Review comment limit reached")
    feedback = {"id": review["id"], "author_id": review["user"]["id"], "body": review["body"],
                "comments": [{key: comment.get(key) for key in (
                    "id", "path", "line", "side", "body", "in_reply_to_id", "commit_id")}
                    for comment in comments if comment["pull_request_review_id"] == review["id"] and
                    comment["commit_id"] == head and comment.get("in_reply_to_id") is None]}
    require(len(json.dumps(feedback).encode()) <= MAX_FEEDBACK, "Review feedback is too large")
    return feedback


def bare_snapshot(directory, base, head, *, workflow=None):
    scratch = str(directory)
    env = {key: value for key, value in os.environ.items()
           if (not key.startswith("GIT_") or key == "GIT_EXEC_PATH")
           and key not in {"GH_TOKEN", "GITHUB_TOKEN"}}
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull, GIT_ATTR_NOSYSTEM="1",
               GIT_NO_REPLACE_OBJECTS="1", GIT_TERMINAL_PROMPT="0")
    git = ["git", f"--git-dir={scratch}", "--no-pager"]

    def command(*args, data=None, limit=MAX_PATCH):
        return run([*git, *args], env=env, data=data, limit=limit)

    command("init", "--bare", "--template=")
    revisions = [f"{base}:refs/shelf/base", f"{head}:refs/shelf/head"]
    if workflow is not None:
        revisions.append(f"{oid(workflow)}:refs/shelf/workflow")
    command("-c", "fetch.fsckObjects=true", "fetch", "--quiet", "--no-tags",
            "--no-recurse-submodules", f"https://github.com/{REPOSITORY}.git",
            *revisions)
    for name, expected in (("base", base), ("head", head)):
        actual = command("rev-parse", f"refs/shelf/{name}^{{commit}}").decode().strip()
        require(actual == expected, f"Fetched {name} does not match admitted commit")
    merge = oid(command("merge-base", "--all", base, head).decode().strip())
    empty = oid(command("mktree", data=b"").decode().strip())
    options = (f"--attr-source={empty}", "diff", "--no-ext-diff", "--no-textconv", "--no-color",
               "--diff-algorithm=myers", "--find-renames=50%", "-l1000")
    records = command(*options, "--name-status", "-z", merge, head, "--").decode().split("\0")
    require(records.pop() == "", "Unterminated diff file list")
    paths = []
    cursor = 0
    while cursor < len(records):
        status = records[cursor]
        count = 2 if status.startswith("R") else 1
        names = records[cursor + 1:cursor + 1 + count]
        require(len(names) == count and all(
            PATH.fullmatch(name) and not {".", "..", ""}.intersection(name.split("/"))
            for name in names), "Unsupported diff path")
        paths.append({"status": status, "paths": names})
        cursor += count + 1
    require(0 < len(paths) <= MAX_FILES, "PR diff has no files or exceeds the file limit")
    diff = command(*options, "--src-prefix=a/", "--dst-prefix=b/", merge, head, "--")
    require(b"\0" not in diff and not re.search(rb"^Binary files .* differ$", diff, re.M),
            "Binary PR changes are not supported by the text reviewer")
    return merge, paths, diff


def envelope(path, digest):
    raw = Path(path).read_bytes()
    require(len(raw) <= 2 * MAX_PATCH and hashlib.sha256(raw).hexdigest() == digest,
            "Intake artifact digest or size does not match")
    intake = json.loads(raw)
    require(all(intake[field] == number(os.environ[variable]) for field, variable in (
        ("repository_id", "GITHUB_REPOSITORY_ID"),
        ("run", "GITHUB_RUN_ID"), ("attempt", "GITHUB_RUN_ATTEMPT"))),
        "Intake artifact is from another repository or run attempt")
    return intake


def stage(output):
    pr_number = number(os.environ["PR_NUMBER"])
    review_id = os.environ.get("REVIEW_ID", "")
    base, head = oid(os.environ["BASE_SHA"]), oid(os.environ["HEAD_SHA"])
    pr = current_pr(pr_number, caretaker=bool(review_id))
    require((pr["base"]["sha"], pr["head"]["sha"]) == (base, head),
            "PR base or head changed before intake")
    with tempfile.TemporaryDirectory() as directory:
        merge, paths, diff = bare_snapshot(Path(directory), base, head)
    feedback = None
    if review_id:
        if not all(ELIGIBLE.fullmatch(path) for entry in paths for path in entry["paths"]):
            print("Not admitted: PR changes are outside the Caretaker file scope.")
            return
        own_base = base if os.environ.get("OWN_REVIEW") == "true" else None
        feedback = review_feedback(pr_number, review_id, head, own_base=own_base)
    pr = current_pr(pr_number, caretaker=bool(review_id))
    require((pr["base"]["sha"], pr["head"]["sha"]) == (base, head),
            "PR base or head changed during intake")
    record = {
        "repository_id": number(os.environ["GITHUB_REPOSITORY_ID"]), "pr": pr_number,
        "run": number(os.environ["GITHUB_RUN_ID"]), "attempt": number(os.environ["GITHUB_RUN_ATTEMPT"]),
        "base": base, "head": head, "merge_base": merge, "branch": pr["head"]["ref"],
        "paths": paths, "diff": diff.decode(), "feedback": feedback,
    }
    data = json.dumps(record, ensure_ascii=False, separators=(",", ":")).encode()
    require(len(data) <= 2 * MAX_PATCH, "Intake envelope exceeds the size limit")
    Path(output).write_bytes(data)
    with open(os.environ["GITHUB_OUTPUT"], "a") as outputs:
        print(f"sha256={hashlib.sha256(data).hexdigest()}", file=outputs)


if __name__ == "__main__":
    try:
        stage(sys.argv[1])
    except (ValueError, KeyError, OSError, subprocess.TimeoutExpired) as exc:
        sys.exit(f"Shelf PR intake blocked: {exc}")
