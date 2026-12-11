import json
import os
from pathlib import Path
import subprocess
import tempfile
from textwrap import dedent
import unittest


WORKFLOWS = Path(__file__).resolve().parents[1] / ".github/workflows"
HEAD = "a" * 40
BASE = "c" * 40


class AgentWorkflowGateTest(unittest.TestCase):
    def run_gate(self, *, workflow="shelf-pr-review", draft=False, event_head=HEAD, attempt=1, prior=None,
                 jobs=None, retry=False, issue_state="OPEN", labels=("bug",), linked_pr=False,
                 branch_exists=False, fork=False, phase="admission"):
        source = (WORKFLOWS / f"{workflow}.md").read_text()
        if phase == "publication":
            gate = dedent(source.split("    pre-steps:\n", 1)[1].split("        run: |\n", 1)[1].split("\nconcurrency:", 1)[0])
        else:
            gate = dedent(source.split("      run: |\n", 1)[1].split("\nif:", 1)[0])
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            gh = path / "gh"
            gh.write_text(
                "#!/bin/bash\n"
                'if [[ "$2" == graphql ]]; then printf "%s\\n" "$ISSUE"; exit 0; fi\n'
                'case "${@: -1}" in\n'
                '  */pulls/7) printf "%s\\n" "$PR" ;;\n'
                '  */pulls/7/files\\?*) printf "%s\\n" \'[{"filename":"src/shelf.gleam"}]\' ;;\n'
                '  */shelf-issue-worker.lock.yml/runs\\?head_sha="$GITHUB_SHA"\\&*) printf "%s\\n" "$RUNS" ;;\n'
                '  */shelf-issue-worker.lock.yml/runs\\?*) exit 1 ;;\n'
                '  */runs\\?*) printf "%s\\n" "$RUNS" ;;\n'
                '  */jobs*) printf "%s\\n" "$JOBS" ;;\n'
                '  *) exit 1 ;;\n'
                "esac\n"
            )
            gh.chmod(0o700)
            output = path / "outputs"
            output.touch()
            env = {
                **os.environ,
                "PATH": f"{path}{os.pathsep}{os.environ['PATH']}",
                "PR_NUMBER": "7",
                "ISSUE_NUMBER": "7",
                "MANUAL": "false",
                "EVENT_HEAD": event_head,
                "GITHUB_SHA": HEAD,
                "GITHUB_REPOSITORY": "tylerbutler/shelf",
                "GITHUB_RUN_ID": "42",
                "GITHUB_RUN_ATTEMPT": str(attempt),
                "GITHUB_OUTPUT": str(output),
                "GITHUB_STEP_SUMMARY": str(path / "summary"),
                "RETRY": str(retry).lower(),
                "WORKER_BRANCH": f"agent-fix/issue-7-{HEAD}",
                "PR": json.dumps({
                    "state": "open", "draft": draft, "base": {"ref": "main", "sha": BASE},
                    "head": {"sha": HEAD, "ref": "fix/example", "repo": {"full_name": "other/shelf" if fork else "tylerbutler/shelf"}},
                }),
                "ISSUE": json.dumps({"data": {"repository": {
                    "issue": {
                        "state": issue_state,
                        "author": {"login": "reviewer"},
                        "labels": {"nodes": [{"name": label} for label in labels], "pageInfo": {"hasNextPage": False}},
                        "closedByPullRequestsReferences": {
                            "nodes": [{"number": 8, "state": "OPEN"}] if linked_pr else [],
                            "pageInfo": {"hasNextPage": False},
                        },
                    },
                    "ref": {"name": "worker"} if branch_exists else None,
                }}}),
                "RUNS": json.dumps({"workflow_runs": [prior] if prior else []}),
                "JOBS": json.dumps(jobs),
            }
            result = subprocess.run(
                ["bash", "-eo", "pipefail", "-s"], input=gate, text=True, env=env, capture_output=True
            )
            return result, output.read_text()

    def test_admits_ready_pr_but_not_draft_fork_or_stale_event(self):
        for kwargs, expected in [({}, HEAD), ({"draft": True}, ""), ({"fork": True}, ""), ({"event_head": "b" * 40}, "")]:
            with self.subTest(kwargs=kwargs):
                result, output = self.run_gate(**kwargs)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(output, f"head_sha={expected}\nbase_sha={BASE}\n" if expected else "")

    def test_prior_agent_attempt_blocks_a_second_dispatch(self):
        prior = {"display_title": "Shelf initial review #7", "status": "completed", "id": 41}
        job = {"name": "agent", "started_at": "2026-12-01T00:00:00Z", "conclusion": "success"}
        result, output = self.run_gate(prior=prior, jobs={"jobs": [job]})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(output, "")

        result, output = self.run_gate(prior=prior, jobs={"jobs": [job]}, retry=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(output, f"head_sha={HEAD}\nbase_sha={BASE}\n")

        result, output = self.run_gate(prior=prior)
        self.assertNotEqual(result.returncode, 0, "Missing job evidence must fail closed")
        self.assertEqual(output, "")

    def test_original_run_can_retry_after_analysis_succeeded_but_publication_failed(self):
        for conclusion, expected in [("failure", f"head_sha={HEAD}\nbase_sha={BASE}\n"), ("success", "")]:
            with self.subTest(conclusion=conclusion):
                result, output = self.run_gate(attempt=2, jobs={"jobs": [
                    {"name": "agent", "conclusion": "success"},
                    {"name": "publish_review", "conclusion": conclusion},
                ]})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(output, expected)

    def test_issue_labels_share_one_attempt_but_allow_explicit_retry(self):
        prior = {"display_title": "Shelf issue fix #7", "status": "completed", "id": 41}
        job = {"name": "agent", "started_at": "2026-12-01T00:00:00Z", "conclusion": "skipped"}
        admitted = f"base_sha={HEAD}\nbranch=agent-fix/issue-7-{HEAD}\nissue_author=reviewer\n"
        cases = [
            ({}, admitted),
            ({"prior": prior, "jobs": {"jobs": [job]}}, admitted),
            ({"prior": prior, "jobs": {"jobs": [{**job, "conclusion": "success"}]}}, ""),
            ({"prior": prior, "jobs": {"jobs": [{**job, "conclusion": "success"}]}, "retry": True}, admitted),
            ({"attempt": 2, "jobs": {"jobs": [
                {**job, "conclusion": "success"}, {"name": "safe_outputs", "conclusion": "failure"},
            ]}}, admitted),
        ]
        for kwargs, expected in cases:
            with self.subTest(kwargs=kwargs):
                result, output = self.run_gate(workflow="shelf-issue-worker", **kwargs)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(output, expected)

    def test_issue_retry_cannot_bypass_live_state_or_replace_a_branch(self):
        cases = [
            ({"issue_state": "CLOSED"}, 0),
            ({"labels": ()}, 0),
            ({"linked_pr": True}, 0),
            ({"branch_exists": True}, 1),
        ]
        for kwargs, expected_code in cases:
            with self.subTest(kwargs=kwargs):
                result, output = self.run_gate(workflow="shelf-issue-worker", retry=True, **kwargs)
                self.assertEqual(result.returncode, expected_code, result.stderr)
                self.assertEqual(output, "")

    def test_publication_rejects_lost_issue_eligibility(self):
        for kwargs, code in [({}, 0), ({"labels": ()}, 1), ({"linked_pr": True}, 1), ({"branch_exists": True}, 1)]:
            with self.subTest(kwargs=kwargs):
                result, _ = self.run_gate(workflow="shelf-issue-worker", phase="publication", **kwargs)
                self.assertEqual(result.returncode, code, result.stderr)


if __name__ == "__main__":
    unittest.main()
