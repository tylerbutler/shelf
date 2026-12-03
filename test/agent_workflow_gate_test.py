import json
import os
from pathlib import Path
import subprocess
import tempfile
from textwrap import dedent
import unittest


WORKFLOWS = Path(__file__).resolve().parents[1] / ".github/workflows"
HEAD = "a" * 40


class AgentWorkflowGateTest(unittest.TestCase):
    def run_gate(self, *, workflow="shelf-pr-review", draft=False, event_head=HEAD, attempt=1, prior=None, jobs=None):
        source = (WORKFLOWS / f"{workflow}.md").read_text()
        gate = dedent(source.split("      run: |\n", 1)[1].split("\nif:", 1)[0])
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            gh = path / "gh"
            gh.write_text(
                "#!/bin/bash\n"
                'case "${@: -1}" in\n'
                '  */pulls/7) printf "%s\\n" "$PR" ;;\n'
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
                "EVENT_HEAD": event_head,
                "GITHUB_SHA": HEAD,
                "GITHUB_REPOSITORY": "tylerbutler/shelf",
                "GITHUB_RUN_ID": "42",
                "GITHUB_RUN_ATTEMPT": str(attempt),
                "GITHUB_OUTPUT": str(output),
                "PR": json.dumps({"state": "open", "draft": draft, "base": {"ref": "main"}, "head": {"sha": HEAD}}),
                "RUNS": json.dumps({"workflow_runs": [prior] if prior else []}),
                "JOBS": json.dumps(jobs),
            }
            result = subprocess.run(
                ["bash", "-eo", "pipefail", "-s"], input=gate, text=True, env=env, capture_output=True
            )
            return result, output.read_text()

    def test_admits_ready_pr_but_not_draft_or_stale_event(self):
        for draft, head, expected in [(False, HEAD, HEAD), (True, HEAD, ""), (False, "b" * 40, "")]:
            with self.subTest(draft=draft, head=head):
                result, output = self.run_gate(draft=draft, event_head=head)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(output, f"head_sha={expected}\n" if expected else "")

    def test_prior_agent_attempt_blocks_a_second_dispatch(self):
        prior = {"display_title": "Shelf initial review #7", "status": "completed", "id": 41}
        job = {"name": "agent", "started_at": "2026-12-01T00:00:00Z", "conclusion": "success"}
        result, output = self.run_gate(prior=prior, jobs={"jobs": [job]})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(output, "")

        result, output = self.run_gate(prior=prior)
        self.assertNotEqual(result.returncode, 0, "Missing job evidence must fail closed")
        self.assertEqual(output, "")

    def test_original_run_can_retry_only_if_the_agent_did_not_succeed(self):
        for conclusion, expected in [("failure", f"head_sha={HEAD}\n"), ("success", "")]:
            with self.subTest(conclusion=conclusion):
                result, output = self.run_gate(attempt=2, jobs={"jobs": [{"name": "agent", "conclusion": conclusion}]})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(output, expected)

    def test_issue_labels_share_one_preview_per_revision(self):
        prior = {"display_title": "Shelf issue preview #7", "status": "completed", "id": 41}
        job = {"name": "agent", "started_at": "2026-12-01T00:00:00Z", "conclusion": "skipped"}
        cases = [
            ({}, f"base_sha={HEAD}\n"),
            ({"prior": prior, "jobs": {"jobs": [job]}}, f"base_sha={HEAD}\n"),
            ({"prior": prior, "jobs": {"jobs": [{**job, "conclusion": "success"}]}}, ""),
        ]
        for kwargs, expected in cases:
            with self.subTest(kwargs=kwargs):
                result, output = self.run_gate(workflow="shelf-issue-worker", **kwargs)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(output, expected)


if __name__ == "__main__":
    unittest.main()
