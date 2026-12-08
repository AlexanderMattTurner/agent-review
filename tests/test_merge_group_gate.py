"""Behavioral tests for .github/reviewer/merge-group-gate.sh — the merge-queue leg
of the review gate.

The queue ref names only the LAST pull request of a batch. The script must judge
every pull request the batch carries and red on any red one. It runs the real
merge-group-gate.mjs and review-findings-gate.mjs against a localhost GitHub
(`FakeRepo`) holding the batch's compare, each commit's pull requests, the merge
queue and each pull request's threads, so the batch walk and the verdict are
exercised rather than re-implemented.
"""

# covers: .github/reviewer/merge-group-gate.sh

import subprocess
from pathlib import Path

import pytest

from tests._fake_github import FakeRepo
from tests._helpers import REPO_ROOT

SCRIPT = REPO_ROOT / ".github" / "reviewer" / "merge-group-gate.sh"
SEVERITIES = REPO_ROOT / "config" / "review-severities.json"

# The batch: the queue ref names #7, and the compare also carries #5's commit.
# Commit aaa is also on #9, a stacked draft that is NOT in the merge queue.
REF = "refs/heads/gh-readonly-queue/main/pr-7-abcdef1"
SHAS = {"aaa": [5, 9], "bbb": [7]}
# #7 is left OUT of the listing on purpose: the ref names it, so it is gated
# whatever the listing says.
QUEUED = [5, 12]


def _run(
    tmp_path: Path, red_prs: set[int], *, queue_fails: bool = False
) -> subprocess.CompletedProcess:
    with FakeRepo(tmp_path, repo="o/r", pr=7) as fake:
        fake.compares["main...abcdef1"] = {"commits": [{"sha": s} for s in SHAS]}
        fake.commit_pulls = dict(SHAS)
        fake.merge_queue = list(QUEUED)
        if queue_fails:
            fake.refuse("queue")
        for pr in (5, 7, 9):
            fake.add_review(pr=pr, submitted_at="2026-01-01T00:00:00Z")
            threads = []
            if pr in red_prs:
                body = "<!-- severity: blocking -->\nthis breaks"
                author = {"login": "github-actions"}
                threads = [
                    {
                        "isResolved": False,
                        "resolvedBy": None,
                        "path": "a.py",
                        "line": 1,
                        "comments": {"nodes": [{"body": body, "author": author}]},
                    }
                ]
            fake.set_threads(threads, pr=pr)
        return subprocess.run(
            ["bash", str(SCRIPT)],
            capture_output=True,
            text=True,
            check=False,
            env={
                **fake.env,
                "GH_REPO": "o/r",
                "MG_REF": REF,
                "MG_HEAD_SHA": "abcdef1",
                "MG_BASE_REF": "refs/heads/main",
                "SEVERITY_CONFIG": str(SEVERITIES),
                "RETRY_BASE_DELAY": "0",
            },
        )


@pytest.mark.parametrize(
    ("red_prs", "rc"), [(set(), 0), ({5}, 1), ({7}, 1), ({5, 7}, 1), ({9}, 0)]
)
def test_every_pull_request_in_the_batch_is_judged(
    tmp_path: Path, red_prs: set[int], rc: int
) -> None:
    """#5 is not the one the ref names, so a leg that read the ref alone would
    merge it past its open finding. Both are judged, and the log names each red
    one. #9 shares a commit but is not in the queue, so its finding must not
    eject the batch."""
    proc = _run(tmp_path, red_prs)
    assert proc.returncode == rc, proc.stderr
    assert proc.stderr.count("review-findings gate on o/r#") == 2, proc.stderr
    assert "o/r#9" not in proc.stderr, proc.stderr
    if rc:
        named = proc.stderr.split("red for pull request(s): ")[1].split()
        assert sorted(int(n) for n in named) == sorted(red_prs)


def test_an_unreadable_merge_queue_fails_closed(tmp_path: Path) -> None:
    """Without the queue's membership no batch can be judged, so the leg reds
    rather than gating a guessed set."""
    proc = _run(tmp_path, set(), queue_fails=True)
    assert proc.returncode == 1, proc.stderr
    assert "review-findings gate on" not in proc.stderr, proc.stderr
