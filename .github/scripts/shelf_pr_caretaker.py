"""Discover, verify, and publish Caretaker work in separate jobs."""

import base64
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

from shelf_pr_intake import (ApiError, BOTS, MAX_PATCH, PATH, REPOSITORY, api, bare_snapshot,
                            current_pr, envelope, number, oid, read_review, require,
                            review_feedback, run)
from shelf_pr_publish_review import data_item


RECEIPT = "Shelf Caretaker admission"
CHECKS = ("format-check", "check", "test", "check-examples")
SOURCE_PREFIXES = ("src/", "examples/src/")
MAX_EDIT_BYTES = 16 * 1024
GL_SRC = "ghcr.io/gleam-lang/gleam@sha256:139094cdd413d540687d213e11367fafc4c797481a7967ab212f4e4bc082ebb9"
OTP_SRC = "erlang@sha256:74a82cae9775f3e87c58178b2c8b876c50348473905da593d780548e39840938"
JUST_SHA = "409044617b6f06517c1035e55ca38c8c856ff8b650e41bc2aa1ef82d5903a23e"


def write_outputs(**values):
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        for name, value in values.items():
            print(f"{name}={value}", file=output)


def review_key(pr_number, review_id, head):
    return f"shelf-caretaker:{number(pr_number)}:{number(review_id)}:{oid(head)}"


def prior_admission(pr_number, review_id, head):
    key = review_key(pr_number, review_id, head)
    endpoint = f"repos/{REPOSITORY}/commits/{head}/check-runs"
    checks = api(f"{endpoint}?check_name=Shelf%20Caretaker%20admission&filter=all&per_page=100")
    require(checks["total_count"] < 100, "Too many Caretaker receipts to verify")
    failures = set()
    for check in checks["check_runs"]:
        if check["external_id"] != key or check["app"]["slug"] != "github-actions":
            continue
        match = re.fullmatch(rf"https://github\.com/{REPOSITORY}/actions/runs/(\d+)/attempts/(\d+)",
                             check.get("details_url") or "")
        if not match:
            continue
        run_id, attempt = map(number, match.groups())
        workflow = api(f"repos/{REPOSITORY}/actions/runs/{run_id}/attempts/{attempt}")
        trusted = {
            (".github/workflows/shelf-pr-review.lock.yml", "pull_request_target"),
            (".github/workflows/shelf-pr-review.lock.yml", "workflow_dispatch"),
            (".github/workflows/shelf-caretaker-scan.yml", "schedule"),
            (".github/workflows/shelf-pr-caretaker.lock.yml", "workflow_dispatch"),
        }
        if (workflow["path"].split("@")[0], workflow["event"]) not in trusted:
            continue
        if workflow["event"] != "pull_request_target" and workflow["head_branch"] != "main":
            continue
        suffix = f"Reserve Shelf review {pr_number}/{review_id}@{head}"
        jobs = api(f"repos/{REPOSITORY}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100")
        require(jobs["total_count"] < 100, "Too many jobs to verify the admission receipt")
        reserve_job = next((job for job in jobs["jobs"]
                            if job["name"].endswith(suffix) and job["started_at"] and
                            job["conclusion"] in {None, "success", "failure", "cancelled", "timed_out"}), None)
        if reserve_job is None:
            continue
        if workflow["status"] != "completed" or workflow["conclusion"] == "success":
            return True
        prefix = reserve_job["name"].removesuffix(suffix)
        results = {job["name"]: job["conclusion"] for job in jobs["jobs"]}
        if results.get(prefix + "publish_fix") == "success" or (
                results.get(prefix + "verify_candidate") == "success" and
                results.get(prefix + "publish_fix") == "skipped" and
                results.get(prefix + "report_caretaker") == "success"):
            return True
        failures.add((run_id, attempt))
    return len(failures) >= 2


def discover():
    prs = api(f"repos/{REPOSITORY}/pulls?state=open&base=main&per_page=100")
    require(len(prs) <= 50, "More than 50 open PRs to main; scan stopped without truncating")
    cutover = os.environ["SHELF_CARETAKER_SINCE"]
    require(re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", cutover), "Invalid review cutover")
    eligible = []
    for pr in prs:
        if pr["draft"] or pr["head"]["ref"] in {"main", "release/pending"} or \
                (pr["head"]["repo"] or {}).get("id") != pr["base"]["repo"]["id"]:
            continue
        endpoint = f"repos/{REPOSITORY}/pulls/{pr['number']}/reviews?per_page=100"
        reviews = api(f"{endpoint}&page=1")
        if len(reviews) == 100:
            extra = api(f"{endpoint}&page=2")
            if len(extra) == 100:
                print(f"::warning::Review cap reached for PR #{number(pr['number'])}")
                continue
            reviews += extra
        for review in reviews:
            author = review.get("user") or {}
            if review["state"] not in {"COMMENTED", "CHANGES_REQUESTED"} or \
                    review["commit_id"] != pr["head"]["sha"] or \
                    (review.get("submitted_at") or "") < cutover or \
                    author.get("type") not in {"Bot", "User"} or \
                    (author.get("type") == "Bot" and author["login"].lower() not in BOTS):
                continue
            eligible.append((review["submitted_at"], pr["number"], review["id"],
                             pr["base"]["sha"], pr["head"]["sha"]))
    candidates = sorted(eligible)
    targets, counted = [], set()
    if candidates:
        start = ((number(os.environ["GITHUB_RUN_NUMBER"]) - 1) * 4) % len(candidates)
        candidates = candidates[start:] + candidates[:start]
    if len(candidates) > 25:
        print(f"::warning::Review candidate cap reached; scanning 25 of {len(candidates)}")
        candidates = candidates[:25]
    for _, pr_number, review_id, base, head in candidates:
        if pr_number in counted or prior_admission(pr_number, review_id, head):
            continue
        try:
            read_review(pr_number, review_id, head)
        except ApiError as exc:
            if exc.status != 404:
                raise
            continue
        except ValueError as exc:
            if str(exc) not in {"Review is not an actionable submission on the admitted head",
                                "Reviewer does not have write access", "Invalid reviewer identity"}:
                raise
            continue
        targets.append({"pr": number(pr_number), "review": number(review_id),
                        "base": oid(base), "head": oid(head)})
        counted.add(pr_number)
        if len(targets) == 4:
            break
    write_outputs(has_candidates=str(bool(targets)).lower(), targets=json.dumps(targets, separators=(",", ":")))


def live_intake(intake, own):
    pr = current_pr(intake["pr"], caretaker=True)
    require((pr["base"]["sha"], pr["head"]["sha"], pr["head"]["ref"]) ==
            (intake["base"], intake["head"], intake["branch"]), "Caretaker admission is stale")
    require(review_feedback(intake["pr"], intake["feedback"]["id"], intake["head"],
                            own_base=intake["base"] if own else None) ==
            intake["feedback"], "Authorized review feedback changed after intake")


def reserve(intake, own):
    live_intake(intake, own)
    pr, review, head = intake["pr"], intake["feedback"]["id"], intake["head"]
    if prior_admission(pr, review, head):
        write_outputs(admitted="false")
        return
    url = f"https://github.com/{REPOSITORY}/actions/runs/{intake['run']}/attempts/{intake['attempt']}"
    receipt = api(f"repos/{REPOSITORY}/check-runs", method="POST",
                  payload={"name": RECEIPT, "head_sha": head, "external_id": review_key(pr, review, head),
                           "details_url": url, "status": "completed", "conclusion": "neutral",
                           "output": {"title": "Review admitted",
                                      "summary": "Admission receipt only. See the linked run for the result."}})
    write_outputs(admitted="true", check_id=number(receipt["id"]))


def changes(intake, item, repo):
    edits = json.loads(item["edits"])
    require(isinstance(edits, list) and 0 < len(edits) <= 4, "Invalid candidate edit count")
    allowed = {path for entry in intake["paths"] for path in entry["paths"]}
    result = {}
    edit_bytes = 0
    git = ["git", f"--git-dir={repo}", "--no-pager"]
    for edit in edits:
        require(isinstance(edit, dict) and set(edit) == {"path", "before", "after"}, "Invalid edit")
        path, before, after = (edit[key] for key in ("path", "before", "after"))
        require(all(isinstance(value, str) for value in (path, before, after)) and path in allowed and
                path not in result and path.startswith(SOURCE_PREFIXES) and PATH.fullmatch(path) and
                before and before != after and "\0" not in before + after, "Invalid edit path or content")
        edit_bytes += len(before.encode()) + len(after.encode())
        require(edit_bytes <= MAX_EDIT_BYTES, "Candidate exceeds replacement byte budget")
        mode = run([*git, "ls-tree", intake["head"], "--", path]).split(b" ", 1)[0]
        require(mode == b"100644", "Candidate must edit an existing regular file")
        origin = run([*git, "show", f"{intake['head']}:{path}"]).decode()
        require(origin.count(before) == 1, "Edit does not uniquely match the admitted head")
        result[path] = origin.replace(before, after, 1).encode()
    require(sum(map(len, result.values())) <= MAX_PATCH, "Candidate exceeds byte budget")
    return result


def expected_tree(repo, head, replacements):
    git = ["git", f"--git-dir={repo}", "--no-pager"]
    run([*git, "read-tree", head])
    for path, content in replacements.items():
        blob = oid(run([*git, "hash-object", "-w", "--stdin"], data=content).decode().strip())
        run([*git, "update-index", "--cacheinfo", f"100644,{blob},{path}"])
    return oid(run([*git, "write-tree"]).decode().strip())


def setup_verifier(build):
    for path in ("gleam.toml", "manifest.toml", "justfile", "examples/gleam.toml", "examples/manifest.toml"):
        target = build / path
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, target)
    (build / "Dockerfile").write_text(f"""FROM {GL_SRC} AS gleam
FROM {OTP_SRC}
COPY --from=gleam /bin/gleam /usr/local/bin/gleam
COPY just /usr/local/bin/just
WORKDIR /deps
COPY gleam.toml manifest.toml ./
COPY examples/ examples/
RUN gleam deps download && cd examples && gleam deps download && chmod -R a+rX /deps
""")
    asset = "just-1.59.0-x86_64-unknown-linux-musl.tar.gz"
    archive = subprocess.check_output(["curl", "--fail", "--silent", "--show-error", "--location",
                                       "--max-time", "30", f"https://github.com/casey/just/releases/download/1.59.0/{asset}"])
    require(hashlib.sha256(archive).hexdigest() == JUST_SHA, "Pinned Just download digest mismatch")
    (build / "just").write_bytes(run(["tar", "-xzOf", "-", "just"], limit=16 * MAX_PATCH, data=archive))
    (build / "just").chmod(0o755)
    subprocess.run(["docker", "build", "-q", "-t", "shelf-verifier", str(build)], check=True, timeout=300)


def prepare_tree(root, repo, intake):
    git = ["git", f"--git-dir={repo}", "--no-pager"]
    for path in ("gleam.toml", "manifest.toml", "justfile", "examples/gleam.toml", "examples/manifest.toml"):
        target = root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, target)
    total = 0
    for source, revision in (("src", intake["head"]), ("examples/src", intake["head"]),
                             ("test", os.environ["GITHUB_SHA"]),
                             ("examples/test", os.environ["GITHUB_SHA"])):
        raw = run([*git, "ls-tree", "-rz", revision, "--", source], limit=2 * MAX_PATCH)
        for entry in raw.rstrip(b"\0").split(b"\0") if raw else ():
            metadata, filename = entry.decode().split("\t", 1)
            mode, kind, identity = metadata.split()
            require(mode in {"100644", "100755"} and kind == "blob" and PATH.fullmatch(filename) and
                    not {".", "..", ""}.intersection(filename.split("/")), "Unsupported verifier input")
            contents = run([*git, "cat-file", "blob", oid(identity)])
            total += len(contents)
            require(total <= 4 * MAX_PATCH, "Source and test tree exceeds verifier size limit")
            path = root / filename
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(contents)
    (root / "build").mkdir()
    (root / "examples/build").mkdir()


def check(root, command):
    require(command in CHECKS, "Unknown verification command")
    with tempfile.TemporaryFile() as output:
        result = subprocess.run([
            "docker", "run", "--rm", "--pull=never", "--network", "none", "--read-only",
            "--cap-drop", "ALL", "--security-opt", "no-new-privileges", "--pids-limit", "256",
            "--memory", "2g", "--cpus", "2", "--user", "65534:65534",
            "--tmpfs", "/tmp:rw,mode=1777,size=128m",
            "--tmpfs", "/input/build:rw,mode=1777,size=256m",
            "--tmpfs", "/input/examples/build:rw,mode=1777,size=128m",
            "--mount", f"type=bind,source={root},target=/input,readonly", "-e", "HOME=/tmp",
            "-e", "ERL_AFLAGS=+S 4:4", "--workdir", "/input", "--entrypoint", "/bin/sh",
            "shelf-verifier", "-euc",
            'cp -R /deps/build/. build/; cp -R /deps/examples/build/. examples/build/; exec just "$1"',
            "shelf-verifier", command], stdout=output, stderr=subprocess.STDOUT, timeout=120)
        require(output.tell() <= MAX_PATCH, "Verification output limit exceeded")
        output.seek(0)
        return result.returncode, output.read().decode(errors="replace")


def verify(intake, item, output):
    if item["check"] == "report-only":
        require(json.loads(item["edits"]) == [] and 0 < len(item["evidence"]) <= 160,
                "Report-only output must explain the blocker and propose no edits")
        print("No independently verifiable candidate; nothing will be published.")
        write_outputs(verified="false")
        return
    command, evidence = item["check"], item["evidence"]
    require(command in CHECKS and isinstance(evidence, str) and 12 <= len(evidence) <= 160 and
            "\n" not in evidence, "Expected one concrete failing assertion or diagnostic")
    with tempfile.TemporaryDirectory() as directory:
        scratch = Path(directory)
        bare = scratch / "bare"
        merge, _, diff = bare_snapshot(bare, intake["base"], intake["head"], workflow=os.environ["GITHUB_SHA"])
        require(merge == intake["merge_base"] and diff.decode() == intake["diff"], "Verifier input changed")
        replacements = changes(intake, item, bare)
        tree, build = scratch / "tree", scratch / "build"
        tree.mkdir(mode=0o755)
        prepare_tree(tree, bare, intake)
        setup_verifier(build)
        tree_oid = expected_tree(bare, intake["head"], replacements)
        failed, before = check(tree, command)
        require(failed == 1 and evidence in before, "Independent baseline did not reproduce the reported failure")
        for path, content in replacements.items():
            target = tree / path
            require(target.is_file(), "Verified replacement is not in the staged tree")
            target.write_bytes(content)
        for check_name in CHECKS:
            code, after = check(tree, check_name)
            require(code == 0 and (check_name != command or evidence not in after),
                    f"Candidate failed independent {check_name}")
    record = {"admission": hashlib.sha256(json.dumps(intake, sort_keys=True).encode()).hexdigest(),
              "files": [{"path": path, "contents": base64.b64encode(data).decode()}
                        for path, data in sorted(replacements.items())],
              "check": command, "tree": tree_oid}
    raw = json.dumps(record, separators=(",", ":")).encode()
    Path(output).write_bytes(raw)
    write_outputs(verified="true", verified_digest=hashlib.sha256(raw).hexdigest())


def publish(intake, path, digest, own):
    raw = Path(path).read_bytes()
    require(len(raw) <= 2 * MAX_PATCH and hashlib.sha256(raw).hexdigest() == digest,
            "Verified artifact digest mismatch")
    verified = json.loads(raw)
    require(verified["admission"] == hashlib.sha256(json.dumps(intake, sort_keys=True).encode()).hexdigest()
            and verified["check"] in CHECKS, "Verification was for another admission")
    tree = oid(verified["tree"])
    files = verified["files"]
    allowed = {path for entry in intake["paths"] for path in entry["paths"]}
    require(0 < len(files) <= 4 and len({file["path"] for file in files}) == len(files) and
            all(set(file) == {"path", "contents"} and file["path"] in allowed and
                file["path"].startswith(SOURCE_PREFIXES) for file in files) and
            sum(len(base64.b64decode(file["contents"], validate=True)) for file in files) <= MAX_PATCH,
            "Invalid verified file changes")
    live_intake(intake, own)
    message = {"headline": "fix: address verified Shelf review feedback",
               "body": f"Verified {verified['check']} for review {intake['feedback']['id']}.\n\n"
                       f"Shelf caretaker run: {intake['run']}/{intake['attempt']}"}
    payload = {"head": intake["head"], "branch": {"repositoryNameWithOwner": REPOSITORY,
               "branchName": intake["branch"]}, "changes": {"additions": files},
               "message": message}
    query = """mutation($head: GitObjectID!, $branch: CommittableBranch!,
                         $changes: FileChanges!, $message: CommitMessage!) {
      createCommitOnBranch(input:{branch:$branch, expectedHeadOid:$head,
                                   fileChanges:$changes, message:$message}) {
        commit { oid tree { oid } parents(first:2) { nodes { oid } } signature { isValid } }
      }
    }"""
    token = os.environ["SHELF_COMMIT_TOKEN"]
    try:
        result = api("graphql", method="POST", payload={"query": query, "variables": payload}, token=token)
        commit = result["data"]["createCommitOnBranch"]["commit"]
    except (ValueError, KeyError, TypeError, subprocess.TimeoutExpired) as exc:
        # Never reissue the mutation if the response is missing.
        tip = oid(current_pr(intake["pr"], caretaker=True)["head"]["sha"])
        commit = api(f"repos/{REPOSITORY}/git/commits/{tip}")
        require(commit["message"].rstrip("\n") == f"{message['headline']}\n\n{message['body']}" and
                commit["tree"]["sha"] == tree and
                [parent["sha"] for parent in commit["parents"]] == [intake["head"]] and
                commit["verification"]["verified"],
                f"Publication could not be confirmed; inspect the PR before retrying ({type(exc).__name__})")
        write_outputs(commit=tip)
    else:
        require(commit["parents"]["nodes"] == [{"oid": intake["head"]}] and
                commit["tree"]["oid"] == tree and commit["signature"]["isValid"],
                "GitHub did not return the expected signed commit and tree; inspect the PR before retrying")
        write_outputs(commit=oid(commit["oid"]))


def main():
    action, *args = sys.argv[1:]
    if action == "discover":
        discover()
        return
    artifact, digest, *args = args
    intake = envelope(artifact, digest)
    own = os.environ.get("OWN_REVIEW") == "true"
    if action == "reserve":
        reserve(intake, own)
    elif action == "verify":
        response, output = args
        verify(intake, data_item(response, "stage_candidate", digest), output)
    elif action == "publish":
        path, verified_digest = args
        publish(intake, path, verified_digest, own)
    else:
        raise ValueError("Unknown Caretaker operation")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, TypeError, subprocess.SubprocessError) as exc:
        sys.exit(f"Shelf Caretaker blocked: {exc}")
