"""The sweep is the only path that re-derives reviewer state for a PR nothing
pushed to, because GitHub fires no workflow event when a review thread is resolved.

These tests observe which PRs it covers and what it hands each per-PR script.
"""

import json
import shutil
import subprocess
from pathlib import Path

from tests._helpers import REPO_ROOT

SCRIPT = REPO_ROOT / ".github" / "scripts" / "sweep-reviewer-holds.sh"
# Each per-PR script the sweep runs, relative to the sweep's own directory.
SIBLINGS = {
    "approve-if-reviewer-hold-clear.sh": "approve-if-reviewer-hold-clear.sh",
    "review-findings-gate.sh": "../reviewer/review-findings-gate.sh",
    "dispatch-delta-review.sh": "../reviewer/dispatch-delta-review.sh",
}


def run_sweep(
    tmp_path: Path, prs: list[dict], **env: str
) -> tuple[int, dict[str, list[str]]]:
    """Sweep `prs`; return the exit code and each per-PR script's `PR REPORT_SHA`
    lines, in call order.

    The siblings are recording stand-ins in a sandbox, and the `gh` stub answers
    only `gh pr list`, so a second API call would come back empty."""
    sandbox = tmp_path / "scripts"
    sandbox.mkdir()
    shutil.copy(SCRIPT, sandbox / SCRIPT.name)
    for name, rel in SIBLINGS.items():
        stub = (sandbox / rel).resolve()
        stub.parent.mkdir(parents=True, exist_ok=True)
        stub.write_text(
            "#!/usr/bin/env bash\n"
            f'printf "%s %s\\n" "$PR" "${{REPORT_SHA:-}}" >> "{tmp_path}/{name}.log"\n',
            encoding="utf-8",
        )
        stub.chmod(0o755)

    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    (tmp_path / "prs.json").write_text(json.dumps(prs), encoding="utf-8")
    (bin_dir / "gh").write_text(
        "#!/usr/bin/env bash\n"
        f'[[ "$1" == "pr" ]] && cat "{tmp_path}/prs.json"\nexit 0\n',
        encoding="utf-8",
    )
    (bin_dir / "gh").chmod(0o755)

    res = subprocess.run(
        ["bash", str(sandbox / SCRIPT.name)],
        capture_output=True,
        text=True,
        check=False,
        env={
            "PATH": f"{bin_dir}:/usr/bin:/bin:/usr/local/bin",
            "GH_REPO": "o/r",
            "GH_TOKEN": "t",
            **env,
        },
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
    return {
        "number": number,
        "isDraft": draft,
        "author": {"is_bot": bot},
        "headRefOid": head,
    }


def test_the_sweep_re_posts_the_gate_verdict_on_each_swept_head(tmp_path: Path) -> None:
    """Without this the required check stays red on findings already resolved."""
    code, calls = run_sweep(tmp_path, [pull_request(7, head="deadbeef")])
    assert code == 0
    assert calls["review-findings-gate.sh"] == ["7 deadbeef"]


def test_the_sweep_still_clears_the_reviewer_hold(tmp_path: Path) -> None:
    """A stale hold blocks the merge whatever the gate says."""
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
# The sweep SELECTS the PRs; every readiness question stays in
# dispatch-delta-review.sh.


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
    """A consumer that names no workflow gets no accumulated read, at no cost."""
    code, calls = run_sweep(tmp_path, [pull_request(11)])
    assert code == 0
    assert calls["dispatch-delta-review.sh"] == []
    # The two verdicts it does re-derive still run.
    assert calls["review-findings-gate.sh"] == ["11 sha1"]
