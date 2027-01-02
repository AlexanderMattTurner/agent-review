"""The environment `post-review-command` runs in, pinned.

A gate that finds `GH_TOKEN`, `GH_REPO`, `PR` or the head sha missing returns
without posting, so the required check stays stale.
"""

import re

import pytest

from tests._helpers import REPO_ROOT, workflow_jobs

WORKFLOW = REPO_ROOT / ".github" / "workflows" / "review.yaml"
GATE_STEP = "Re-evaluate the caller's merge gate"
REQUIRED = ("GH_TOKEN", "GH_REPO", "PR")


def _gate_steps() -> dict[str, dict]:
    """Every step that runs the caller's `post-review-command`, by job."""
    steps = {}
    for job, body in workflow_jobs(WORKFLOW).items():
        for step in body.get("steps", []):
            if GATE_STEP in step.get("name", ""):
                steps[job] = step
    return steps


def test_the_job_that_posts_the_review_re_evaluates_the_gate() -> None:
    """A review posted with the workflow GITHUB_TOKEN fires no workflow, so the job
    that posts one must run this step."""
    assert set(_gate_steps()) == {"post", "gate"}
    jobs = workflow_jobs(WORKFLOW)
    assert "needs.prepare.outputs.prepared == 'true'" in jobs["post"]["if"]
    assert "needs.prepare.outputs.skip == 'true'" in jobs["gate"]["if"]


def test_a_gate_only_run_cannot_cancel_a_findings_post() -> None:
    """GitHub cancels a PENDING job when another joins its concurrency group, so a
    shared group would let a re-post discard a read's findings."""
    jobs = workflow_jobs(WORKFLOW)
    groups = {job: jobs[job]["concurrency"]["group"] for job in ("post", "gate")}
    assert groups["post"] != groups["gate"], groups


@pytest.mark.parametrize("job", ["post", "gate"])
@pytest.mark.parametrize("name", REQUIRED)
def test_the_gate_command_is_handed_the_environment_it_reads(
    job: str, name: str
) -> None:
    step = _gate_steps()[job]
    assert name in step["env"], f"the {job} job runs the caller's gate without {name}"


@pytest.mark.parametrize("job", ["post", "gate"])
def test_the_gate_post_reads_the_head_live(job: str) -> None:
    """A push can move the head during the read, so a verdict on the event's sha
    strands the live head."""
    step = _gate_steps()[job]
    assert "REPORT_SHA" not in step["env"], "the head is read, not taken"
    assert re.search(r"headRefOid", step["run"]), "no live head read"
    assert "REPORT_SHA=" in step["run"] and "export REPORT_SHA" in step["run"]
    assert step["env"]["EVENT_HEAD_SHA"] == "${{ needs.decide.outputs.head_sha }}"
