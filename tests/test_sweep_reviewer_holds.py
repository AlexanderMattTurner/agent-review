"""The sweep is the only path that re-derives reviewer state for a PR nothing
pushed to: GitHub fires no workflow event when a review thread is resolved, so an
author who resolves every finding and pushes nothing would sit behind a red
`Automated review posted` check until their next push.

What the sweep itself decides is which PRs it covers and what it hands each
per-PR script, so that is what these tests observe.
"""

import shutil
import subprocess
from pathlib import Path

from graphql import parse

from tests._fake_github import _LocalGitHub, _operations
from tests._helpers import REPO_ROOT, node_binary

SCRIPT = REPO_ROOT / ".github" / "scripts" / "sweep-reviewer-holds.mjs"
# The GitHub client the sweep imports, at the path it imports it from.
CLIENT = REPO_ROOT / ".github" / "reviewer" / "lib-github.mjs"
CLIENT_REL = "../reviewer/lib-github.mjs"
# Each per-PR script the sweep runs, at the path it runs it from — relative to
# the sweep's own directory, because that is how the sweep resolves them.
SIBLINGS = {
    "approve-if-reviewer-hold-clear.sh": "approve-if-reviewer-hold-clear.sh",
    "review-findings-gate.sh": "../reviewer/review-findings-gate.sh",
    "dispatch-delta-review.sh": "../reviewer/dispatch-delta-review.sh",
}


class _OpenPullRequests(_LocalGitHub):
    """A GitHub that answers only the open-PR listing, so a sweep that grew a
    second API call meets the unmodelled 404 rather than a silently satisfied
    answer."""

    def __init__(self, tmp_path: Path, nodes: list[dict]):
        self.nodes = nodes
        super().__init__(tmp_path)

    def resolve(self, method: str, path: str, body: dict) -> tuple[int, object] | None:
        if method != "POST" or path != "/api/graphql":
            return None
        [operation] = _operations(parse(body.get("query", "")))
        assert operation.name and operation.name.value == "PullRequestList"
        connection = {
            "nodes": self.nodes,
            "pageInfo": {"hasNextPage": False, "endCursor": None},
        }
        return 200, {"data": {"repository": {"pullRequests": connection}}}


def run_sweep(
    tmp_path: Path, prs: list[dict], **env: str
) -> tuple[int, dict[str, list[str]]]:
    """Sweep `prs`; return the exit code and each per-PR script's `PR REPORT_SHA`
    lines, in call order.

    The sweep runs its siblings by path, so it runs here out of a sandbox holding
    recording stands-in for them. They stand in for scripts that would each spend
    real GitHub API calls; the sweep's own contract is which PRs reach them and
    with what, which is what the recordings carry. The PR listing is a live API
    read, so it goes to a localhost GitHub.
    """
    sandbox = tmp_path / "scripts"
    sandbox.mkdir()
    shutil.copy(SCRIPT, sandbox / SCRIPT.name)
    client = (sandbox / CLIENT_REL).resolve()
    client.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy(CLIENT, client)
    for name, rel in SIBLINGS.items():
        stub = (sandbox / rel).resolve()
        stub.parent.mkdir(parents=True, exist_ok=True)
        stub.write_text(
            "#!/usr/bin/env bash\n"
            f'printf "%s %s\\n" "$PR" "${{REPORT_SHA:-}}" >> "{tmp_path}/{name}.log"\n',
            encoding="utf-8",
        )
        stub.chmod(0o755)

    with _OpenPullRequests(tmp_path, prs) as github:
        res = subprocess.run(
            [node_binary(), str(sandbox / SCRIPT.name)],
            capture_output=True,
            text=True,
            check=False,
            env={**github.env, "GH_REPO": "o/r", **env},
        )
    calls = {}
    for name in SIBLINGS:
        log = tmp_path / f"{name}.log"
        calls[name] = (
            log.read_text(encoding="utf-8").splitlines() if log.exists() else []
        )
    return res.returncode, calls


def pull_request(
    number: int, *, head: str = "sha1", draft: bool = False, bot: bool = False
) -> dict:
    """One node of the open-PR listing, as GraphQL returns it."""
    return {
        "number": number,
        "isDraft": draft,
        "author": {"login": "someone", "__typename": "Bot" if bot else "User"},
        "headRefOid": head,
    }


def test_the_sweep_re_posts_the_gate_verdict_on_each_swept_head(tmp_path: Path) -> None:
    """Without this the gate never re-runs for a PR whose findings were resolved
    with no follow-up push, and the required check stays red on handled work."""
    code, calls = run_sweep(tmp_path, [pull_request(7, head="deadbeef")])
    assert code == 0
    assert calls["review-findings-gate.sh"] == ["7 deadbeef"]


def test_the_sweep_still_clears_the_reviewer_hold(tmp_path: Path) -> None:
    """The gate re-post is added work, not a replacement: a stale hold blocks the
    merge whatever the gate says."""
    code, calls = run_sweep(tmp_path, [pull_request(7)])
    assert code == 0
    assert calls["approve-if-reviewer-hold-clear.sh"] == ["7 "]


def test_draft_and_bot_pull_requests_are_not_swept(tmp_path: Path) -> None:
    """The reviewer never reads them, so a verdict here would be about a review
    that is not coming."""
    code, calls = run_sweep(
        tmp_path,
        [
            pull_request(1, draft=True),
            pull_request(2, bot=True),
            pull_request(3, head="cafe"),
        ],
    )
    assert code == 0
    assert calls["review-findings-gate.sh"] == ["3 cafe"]
    assert calls["approve-if-reviewer-hold-clear.sh"] == ["3 "]


def test_a_pr_with_no_readable_head_gets_no_verdict_and_reds_the_sweep(
    tmp_path: Path,
) -> None:
    """A status posted on the wrong sha is worse than one not posted: it satisfies
    the required context on a commit nobody reviewed. So the gate is skipped for
    that PR, the rest of the sweep still runs, and the run goes red."""
    code, calls = run_sweep(
        tmp_path, [pull_request(9, head=""), pull_request(10, head="beef")]
    )
    assert code != 0
    assert calls["review-findings-gate.sh"] == ["10 beef"]
    assert calls["approve-if-reviewer-hold-clear.sh"] == ["9 ", "10 "]


# ── The accumulated review ───────────────────────────────────────────────────
#
# The sweep is also the only clock the accumulated read has: nothing else asks,
# twice an hour, whether a PR has stopped moving. It SELECTS the PRs; every
# readiness question stays in dispatch-delta-review.sh.


def test_every_swept_pr_is_offered_for_an_accumulated_review(tmp_path: Path) -> None:
    """A PR whose author pushed after the review and then stopped has no event
    left to fire. Without this offer nothing ever reads those pushes."""
    code, calls = run_sweep(
        tmp_path,
        [pull_request(11), pull_request(12)],
        REVIEW_WORKFLOW="claude-review.yaml",
        MAX_DELTA_REVIEWS_PER_PR="1",
    )
    assert code == 0
    assert calls["dispatch-delta-review.sh"] == ["11 ", "12 "]


def test_a_repo_that_names_no_reviewer_workflow_asks_for_none(
    tmp_path: Path,
) -> None:
    """A consumer keeps the one-read-per-PR behaviour it had by naming no
    workflow, and pays nothing per sweep per PR for the choice."""
    code, calls = run_sweep(tmp_path, [pull_request(11)])
    assert code == 0
    assert calls["dispatch-delta-review.sh"] == []
    # The two verdicts it does re-derive still run.
    assert calls["review-findings-gate.sh"] == ["11 sha1"]
