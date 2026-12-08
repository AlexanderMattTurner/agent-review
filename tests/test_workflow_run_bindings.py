"""The privileged pull request workflows listen for their triggers by NAME.

A `workflow_run` trigger names the workflows it follows by their `name:`, and
GitHub reports no error for a name that matches nothing. So a renamed trigger, or
a typo in the listener, leaves the privileged side silent: no review, no gate
verdict, no merge-conflict label, and nothing goes red. These tests read every
workflow in the repository with the real YAML parser.
"""

from pathlib import Path

import pytest
import yaml

from tests._helpers import REPO_ROOT

WORKFLOWS = sorted((REPO_ROOT / ".github" / "workflows").glob("*.y*ml"))

# Each privileged workflow that follows a pull request, and the trigger it must
# follow. Pinned, so a listener that drops its trigger reds here.
PRIVILEGED = {
    "claude-review.yaml": "PR review trigger",
    "review-gate.yaml": "PR review trigger",
    "pr-meta-privileged.yaml": "PR meta trigger",
    "merge-bot.yaml": "Merge bot trigger",
}


def _load(path: Path) -> dict:
    return yaml.safe_load(path.read_text(encoding="utf-8"))


def _events(doc: dict) -> dict:
    # `on` is YAML 1.1's boolean true, so the parsed key is True.
    events = doc.get(True, doc.get("on"))
    return events if isinstance(events, dict) else {}


def test_no_workflow_runs_on_pull_request_target() -> None:
    """A `pull_request_target` run holds the secrets in the run that a pull
    request event starts. The privileged side runs on `workflow_run` instead."""
    assert WORKFLOWS, "found no workflows to check"
    offenders = [
        p.name for p in WORKFLOWS if "pull_request_target" in _events(_load(p))
    ]
    assert offenders == []


def test_every_workflow_run_listener_names_a_workflow_that_exists() -> None:
    names = {_load(p).get("name") for p in WORKFLOWS}
    listeners = {
        p.name: _events(_load(p))["workflow_run"]["workflows"]
        for p in WORKFLOWS
        if "workflow_run" in _events(_load(p))
    }
    assert set(PRIVILEGED) <= set(listeners), listeners
    missing = {
        file: [n for n in followed if n not in names]
        for file, followed in listeners.items()
        if any(n not in names for n in followed)
    }
    assert missing == {}


@pytest.mark.parametrize(("listener", "trigger"), sorted(PRIVILEGED.items()))
def test_each_privileged_workflow_follows_an_unprivileged_trigger(
    listener: str, trigger: str
) -> None:
    """The trigger runs on the ordinary `pull_request` event, holds no token
    scope, and does nothing the privileged side could read."""
    events = _events(_load(REPO_ROOT / ".github" / "workflows" / listener))
    assert events["workflow_run"] == {"workflows": [trigger], "types": ["completed"]}
    (trigger_file,) = [p for p in WORKFLOWS if _load(p).get("name") == trigger]
    doc = _load(trigger_file)
    assert set(_events(doc)) <= {
        "pull_request",
        "pull_request_review",
        "pull_request_review_comment",
    }, trigger_file.name
    assert doc["permissions"] == {}, trigger_file.name
    for job in doc["jobs"].values():
        assert "permissions" not in job and "secrets" not in str(job), job
        assert all("uses" not in step for step in job["steps"]), job
