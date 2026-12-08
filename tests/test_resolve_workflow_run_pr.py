"""Behavioral tests for .github/scripts/resolve-workflow-run-pr.sh, the one place
a privileged `workflow_run` run learns which pull request it is about.

Each case drives the real script against a `gh` stub on PATH. The stub answers
from a table keyed on the request path and its query fields, applies `--jq` with
the real `jq`, and refuses any request the table does not model, so a wrong path
or a wrong field fails the test instead of reading as "no pull request".
"""

# covers: .github/scripts/resolve-workflow-run-pr.sh

import json
import subprocess
from pathlib import Path

import pytest

from tests._helpers import REPO_ROOT

SCRIPT = REPO_ROOT / ".github" / "scripts" / "resolve-workflow-run-pr.sh"
HEAD = "a" * 40
NEWER = "b" * 40

STUB = r"""#!/usr/bin/env python3
import json, subprocess, sys
from pathlib import Path

here = Path(__file__).parent
table = json.loads((here / "table.json").read_text())
with (here / "calls.jsonl").open("a") as log:
    log.write(json.dumps(sys.argv[1:]) + "\n")
args = sys.argv[1:]
if not args or args[0] != "api":
    sys.exit(f"fake gh: unmodelled {args}")
path, fields, jq = None, {}, None
i = 1
while i < len(args):
    a = args[i]
    if a in ("-f", "-F"):
        k, _, v = args[i + 1].partition("=")
        fields[k] = v
        i += 2
    elif a == "--jq":
        jq = args[i + 1]
        i += 2
    elif a in ("-X",):
        i += 2
    elif a.startswith("-"):
        i += 1
    else:
        path = a
        i += 1
key = path + "".join(f"&{k}={fields[k]}" for k in sorted(fields))
if key not in table:
    sys.stderr.write(f"gh: Not Found (HTTP 404) {key}\n")
    sys.exit(1)
body = table[key]
if body == "FAIL":
    sys.stderr.write("gh: Server Error (HTTP 502)\n")
    sys.exit(1)
text = json.dumps(body)
if jq is not None:
    text = subprocess.run(["jq", "-r", jq], input=text, capture_output=True,
                          text=True, check=True).stdout
print(text, end="" if jq is not None else "\n")
"""


def pull(
    number: int,
    sha: str = HEAD,
    *,
    repo: str = "owner/repo",
    ref: str = "feature",
    state: str = "open",
    **extra: object,
) -> dict:
    return {
        "number": number,
        "state": state,
        "draft": False,
        "head": {"sha": sha, "ref": ref, "repo": {"full_name": repo}},
        "user": {"login": "someone", "type": "User"},
        "author_association": "CONTRIBUTOR",
        "labels": [{"name": "needs-auto-review"}],
        "closed_at": None,
        **extra,
    }


def list_key(head: str, state: str = "open") -> str:
    return f"repos/owner/repo/pulls&head={head}&per_page=100&state={state}"


def resolve(
    tmp_path: Path, table: dict[str, object], **env: str
) -> tuple[subprocess.CompletedProcess, dict[str, str], list[list[str]]]:
    bindir = tmp_path / "bin"
    bindir.mkdir(exist_ok=True)
    (bindir / "table.json").write_text(json.dumps(table), encoding="utf-8")
    (bindir / "calls.jsonl").write_text("", encoding="utf-8")
    gh = bindir / "gh"
    gh.write_text(STUB, encoding="utf-8")
    gh.chmod(0o755)
    output = tmp_path / "github_output"
    output.write_text("", encoding="utf-8")
    run_env = {
        "PATH": f"{bindir}:/usr/bin:/bin",
        "GH_TOKEN": "fake",
        "GITHUB_OUTPUT": str(output),
        "REPO": "owner/repo",
        "RETRY_BASE_DELAY": "0",
        "RETRY_MAX": "2",
        **env,
    }
    proc = subprocess.run(
        ["bash", str(SCRIPT)], capture_output=True, text=True, env=run_env
    )
    lines = output.read_text(encoding="utf-8").splitlines()
    keys = [ln.split("=", 1)[0] for ln in lines]
    assert len(keys) == len(set(keys)), f"an output was written twice: {lines}"
    outputs = dict(ln.split("=", 1) for ln in lines)
    calls = [
        json.loads(ln)
        for ln in (bindir / "calls.jsonl").read_text(encoding="utf-8").splitlines()
    ]
    return proc, outputs, calls


def from_run(head_repo: str = "owner/repo", branch: str = "feature") -> dict:
    return {
        "RUN_HEAD_SHA": HEAD,
        "RUN_HEAD_BRANCH": branch,
        "RUN_HEAD_REPO": head_repo,
    }


def test_a_same_repo_pull_request_is_found_from_the_api(tmp_path: Path) -> None:
    proc, out, _ = resolve(
        tmp_path, {list_key("owner:feature"): [pull(7)]}, **from_run()
    )
    assert proc.returncode == 0, proc.stderr
    assert out == {
        "found": "true",
        "pr": "7",
        "head_sha": HEAD,
        "head_ref": "feature",
        "head_repo": "owner/repo",
        "draft": "false",
        "author_type": "User",
        "author_association": "CONTRIBUTOR",
        "labels": '["needs-auto-review"]',
        "closed_at": "",
        "label_added_at": "",
        "label_added_by": "",
    }


def test_a_fork_pull_request_is_found_through_the_fork_owner(tmp_path: Path) -> None:
    """`workflow_run.pull_requests` is empty for a fork, so the lookup must name
    the FORK's owner in `head=`; the base owner would find nothing."""
    proc, out, calls = resolve(
        tmp_path,
        {list_key("stranger:patch-1"): [pull(9, repo="stranger/repo", ref="patch-1")]},
        **from_run("stranger/repo", "patch-1"),
    )
    assert proc.returncode == 0, proc.stderr
    assert (out["found"], out["pr"], out["head_repo"]) == ("true", "9", "stranger/repo")
    assert calls == [
        [
            "api",
            "-X",
            "GET",
            "repos/owner/repo/pulls",
            "-f",
            "state=open",
            "-f",
            "head=stranger:patch-1",
            "-f",
            "per_page=100",
        ]
    ]


def test_a_head_that_moved_is_stale_and_exits_clean(tmp_path: Path) -> None:
    proc, out, _ = resolve(
        tmp_path, {list_key("owner:feature"): [pull(7, NEWER)]}, **from_run()
    )
    assert proc.returncode == 0, proc.stderr
    assert out == {"found": "false", "labels": "[]"}
    assert f"at {NEWER}, not {HEAD}" in proc.stdout


def test_no_open_pull_request_exits_clean(tmp_path: Path) -> None:
    proc, out, _ = resolve(tmp_path, {list_key("owner:feature"): []}, **from_run())
    assert proc.returncode == 0, proc.stderr
    assert out == {"found": "false", "labels": "[]"}
    assert "no open pull request" in proc.stdout


def test_a_closed_pull_request_is_not_an_open_one(tmp_path: Path) -> None:
    """GitHub filters `state=open` itself; the closed pull request exists only
    under `state=closed`, which is what the cancel job asks for."""
    table = {
        list_key("owner:feature"): [],
        list_key("owner:feature", "closed"): [
            pull(7, state="closed", closed_at="2026-12-01T00:00:00Z")
        ],
    }
    proc, out, _ = resolve(tmp_path, table, **from_run())
    assert proc.returncode == 0, proc.stderr
    assert out["found"] == "false"
    proc, out, _ = resolve(tmp_path, table, PR_STATE="closed", **from_run())
    assert proc.returncode == 0, proc.stderr
    assert (out["found"], out["closed_at"]) == ("true", "2026-12-01T00:00:00Z")


def test_a_pull_request_from_another_repository_is_not_a_match(
    tmp_path: Path,
) -> None:
    """The head sha alone is not enough: the head repository must be the one
    the run came from too."""
    table = {list_key("owner:feature"): [pull(7, repo="owner/other")]}
    proc, out, _ = resolve(tmp_path, table, **from_run())
    assert proc.returncode == 0, proc.stderr
    assert out["found"] == "false"


def test_one_head_on_two_pull_requests_fails_loud(tmp_path: Path) -> None:
    table = {list_key("owner:feature"): [pull(7), pull(8)]}
    proc, out, _ = resolve(tmp_path, table, **from_run())
    assert proc.returncode == 1
    assert "heads #7, #8" in proc.stderr
    assert out == {}


def test_among_closed_pull_requests_the_latest_close_is_the_one(
    tmp_path: Path,
) -> None:
    """A branch closed as #7 and opened again as #8 at the same head is not an
    ambiguity once both are closed: the latest close is the event."""
    table = {
        list_key("owner:feature", "closed"): [
            pull(8, state="closed", closed_at="2026-12-03T00:00:00Z"),
            pull(7, state="closed", closed_at="2026-12-01T00:00:00Z"),
        ]
    }
    proc, out, _ = resolve(tmp_path, table, PR_STATE="closed", **from_run())
    assert proc.returncode == 0, proc.stderr
    assert (out["pr"], out["closed_at"]) == ("8", "2026-12-03T00:00:00Z")


def test_a_deleted_fork_has_nothing_to_read(tmp_path: Path) -> None:
    proc, out, calls = resolve(tmp_path, {}, **{**from_run(), "RUN_HEAD_REPO": ""})
    assert proc.returncode == 0, proc.stderr
    assert out == {"found": "false", "labels": "[]"}
    assert calls == []


def test_an_unreadable_api_fails_loud(tmp_path: Path) -> None:
    """An outage is not "no pull request": exiting 0 here would let a gate
    caller post nothing and look green."""
    proc, out, _ = resolve(tmp_path, {list_key("owner:feature"): "FAIL"}, **from_run())
    assert proc.returncode != 0
    assert out == {}


@pytest.mark.parametrize("sha", ["", "abc", HEAD.upper()])
def test_a_malformed_head_sha_is_refused(tmp_path: Path, sha: str) -> None:
    proc, out, calls = resolve(tmp_path, {}, **{**from_run(), "RUN_HEAD_SHA": sha})
    assert proc.returncode != 0
    assert (out, calls) == ({}, [])


def test_a_dispatch_reads_the_named_pull_request_live(tmp_path: Path) -> None:
    table = {"repos/owner/repo/pulls/7": pull(7, NEWER)}
    proc, out, _ = resolve(tmp_path, table, PR_NUMBER="7")
    assert proc.returncode == 0, proc.stderr
    assert (out["found"], out["head_sha"]) == ("true", NEWER)


def test_a_dispatch_for_a_closed_pull_request_finds_nothing(tmp_path: Path) -> None:
    table = {"repos/owner/repo/pulls/7": pull(7, state="closed")}
    proc, out, _ = resolve(tmp_path, table, PR_NUMBER="7")
    assert proc.returncode == 0, proc.stderr
    assert out == {"found": "false", "labels": "[]"}


def test_the_latest_add_of_a_present_label_is_reported(tmp_path: Path) -> None:
    """A label can be added, removed and added again; the latest add is the
    request a caller answers."""
    events = [
        {
            "event": "labeled",
            "label": {"name": "needs-auto-review"},
            "created_at": "2026-12-01T00:00:00Z",
            "actor": {"login": "first"},
        },
        {
            "event": "unlabeled",
            "label": {"name": "needs-auto-review"},
            "created_at": "2026-12-02T00:00:00Z",
            "actor": {"login": "first"},
        },
        {
            "event": "labeled",
            "label": {"name": "other"},
            "created_at": "2026-12-03T00:00:00Z",
            "actor": {"login": "x"},
        },
        {
            "event": "labeled",
            "label": {"name": "needs-auto-review"},
            "created_at": "2026-12-04T00:00:00Z",
            "actor": {"login": "maint"},
        },
    ]
    table = {
        list_key("owner:feature"): [pull(7)],
        "repos/owner/repo/issues/7/events?per_page=100": events,
    }
    proc, out, _ = resolve(tmp_path, table, LABEL="needs-auto-review", **from_run())
    assert proc.returncode == 0, proc.stderr
    assert (out["label_added_at"], out["label_added_by"]) == (
        "2026-12-04T00:00:00Z",
        "maint",
    )


def test_an_absent_label_reads_no_events(tmp_path: Path) -> None:
    proc, out, calls = resolve(
        tmp_path,
        {list_key("owner:feature"): [pull(7, labels=[])]},
        LABEL="needs-auto-review",
        **from_run(),
    )
    assert proc.returncode == 0, proc.stderr
    assert (out["labels"], out["label_added_at"]) == ("[]", "")
    assert len(calls) == 1, calls
