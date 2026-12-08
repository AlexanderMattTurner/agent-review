"""Behavioral tests for .github/scripts/merge-bot-arm.sh, which arms a pull
request's merge as the merge-bot App.

merge-bot.yaml runs on `workflow_run`, so the script decides from the pull
request's STATE and never from the event: who armed auto-merge, and who added
the `merge-bot` label last. Each case drives the real script against a `gh` stub
that keeps the pull request in a JSON file and logs every call.
"""

# covers: .github/scripts/merge-bot-arm.sh

import json
import subprocess
from pathlib import Path

import pytest

from tests._helpers import REPO_ROOT

SCRIPT = REPO_ROOT / ".github" / "scripts" / "merge-bot-arm.sh"
BOT = "merge-bot[bot]"

STUB = r"""#!/usr/bin/env python3
import json, sys
from pathlib import Path

here = Path(__file__).parent
state = json.loads((here / "state.json").read_text())
args = sys.argv[1:]
with (here / "calls.jsonl").open("a") as log:
    log.write(json.dumps(args) + "\n")
pr = state["pr"]
if args[:1] == ["api"] and args[1].endswith("/permission"):
    login = args[1].split("/")[-2]
    print(json.dumps({"permission": state["permissions"].get(login, "none")}))
elif args[:1] == ["api"]:
    print(json.dumps(pr))
elif args[:2] == ["pr", "merge"] and "--disable-auto" in args:
    pr["auto_merge"] = None
elif args[:2] == ["pr", "merge"]:
    pr["auto_merge"] = {"enabled_by": {"login": state["bot"], "type": "Bot"}}
elif args[:2] == ["repo", "view"]:
    print(json.dumps({"mergeCommitAllowed": False, "squashMergeAllowed": True,
                      "rebaseMergeAllowed": False}))
else:
    sys.exit(f"fake gh: unmodelled {args}")
(here / "state.json").write_text(json.dumps(state))
"""


def armed(login: str, type_: str = "User") -> dict:
    return {
        "enabled_by": {"login": login, "type": type_},
        "merge_method": "rebase",
        "commit_title": None,
        "commit_message": None,
    }


def run(
    tmp_path: Path,
    *,
    auto_merge: dict | None = None,
    label_adder: str = "",
    permissions: dict[str, str] | None = None,
) -> tuple[subprocess.CompletedProcess, list[list[str]]]:
    gh = tmp_path / "gh"
    gh.write_text(STUB, encoding="utf-8")
    gh.chmod(0o755)
    state = {
        "bot": BOT,
        "permissions": permissions or {},
        "pr": {"state": "open", "merged": False, "auto_merge": auto_merge},
    }
    (tmp_path / "state.json").write_text(json.dumps(state), encoding="utf-8")
    (tmp_path / "calls.jsonl").write_text("", encoding="utf-8")
    proc = subprocess.run(
        ["bash", str(SCRIPT)],
        capture_output=True,
        text=True,
        env={
            "PATH": f"{tmp_path}:/usr/bin:/bin",
            "GH_TOKEN": "fake",
            "GH_REPO": "owner/repo",
            "PR_NUMBER": "7",
            "BOT_LOGIN": BOT,
            "LABEL_ADDER": label_adder,
        },
    )
    calls = [
        json.loads(ln)
        for ln in (tmp_path / "calls.jsonl").read_text(encoding="utf-8").splitlines()
    ]
    return proc, calls


def merges(calls: list[list[str]]) -> list[list[str]]:
    return [c for c in calls if c[:2] == ["pr", "merge"]]


def test_a_person_s_arming_is_taken_over_with_its_method(tmp_path: Path) -> None:
    proc, calls = run(tmp_path, auto_merge=armed("maint"))
    assert proc.returncode == 0, proc.stderr
    assert merges(calls) == [
        ["pr", "merge", "7", "--disable-auto"],
        ["pr", "merge", "7", "--auto", "--rebase"],
    ]


@pytest.mark.parametrize(
    "auto_merge",
    [armed(BOT, "Bot"), armed("other-app[bot]", "Bot")],
    ids=["the App's own arming", "another bot's arming"],
)
def test_an_arming_no_person_made_is_left_alone(
    tmp_path: Path, auto_merge: dict
) -> None:
    """The App's own re-arm starts this workflow again; reading the state ends
    that loop. Another bot's arming is not a person's request to hand over."""
    proc, calls = run(tmp_path, auto_merge=auto_merge, label_adder="maint")
    assert proc.returncode == 0, proc.stderr
    assert merges(calls) == []


def test_the_label_arms_from_scratch_for_a_person_who_may_merge(
    tmp_path: Path,
) -> None:
    proc, calls = run(tmp_path, label_adder="maint", permissions={"maint": "write"})
    assert proc.returncode == 0, proc.stderr
    assert merges(calls) == [["pr", "merge", "7", "--auto", "--squash"]]


def test_the_label_from_a_person_who_may_not_merge_fails_loud(
    tmp_path: Path,
) -> None:
    """A triage-role user may add a label, and that role may not merge."""
    proc, calls = run(
        tmp_path, label_adder="triager", permissions={"triager": "triage"}
    )
    assert proc.returncode == 1
    assert "cannot merge" in proc.stdout
    assert merges(calls) == []


def test_no_arming_and_no_label_is_nothing_to_do(tmp_path: Path) -> None:
    """Any label add starts the trigger; without the merge-bot label and with
    auto-merge off, the run arms nothing."""
    proc, calls = run(tmp_path)
    assert proc.returncode == 0, proc.stderr
    assert merges(calls) == []
    assert "nothing to arm" in proc.stdout
