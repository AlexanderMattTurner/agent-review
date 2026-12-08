"""Smoke tests: every new GitHub-glue script must exit non-zero (with a clear
message) when a required env var is unset. This catches the regression where
a workflow change silently drops an env var, leaving the script to misbehave
on an empty value."""

import subprocess
import sys
from pathlib import Path

import pytest

from tests._helpers import REPO_ROOT, node_binary

SCRIPTS = REPO_ROOT / ".github" / "scripts"
# The vendored first-pass reviewer, which the reusable review.yaml runs.
REVIEWER = REPO_ROOT / ".github" / "reviewer"

# (script, required env vars, vars to scrub from inherited environment)
CASES = [
    # check-token-scope.sh requires TOKEN and the name of the secret it came from
    ("check-token-scope.sh", ["TOKEN", "TOKEN_SECRET_NAME"]),
    # check-existing-security-pr.sh requires GH_TOKEN and DEFAULT_BRANCH
    ("check-existing-security-pr.sh", ["GH_TOKEN", "DEFAULT_BRANCH"]),
    # list-dependabot-prs.sh requires GH_TOKEN
    ("list-dependabot-prs.sh", ["GH_TOKEN"]),
    # fetch-security-report.sh requires GH_TOKEN and REPO
    ("fetch-security-report.sh", ["GH_TOKEN", "REPO"]),
    # template-sync.sh requires GITHUB_OUTPUT
    ("template-sync.sh", ["GITHUB_OUTPUT"]),
    # template-sync-marker-gate.sh requires BASE_SHA and GITHUB_TOKEN
    ("template-sync-marker-gate.sh", ["BASE_SHA", "GITHUB_TOKEN"]),
    # cancel-pr-runs.sh requires REPO, HEAD_REF, HEAD_SHA, CLOSED_AT, GH_TOKEN
    ("cancel-pr-runs.sh", ["REPO", "HEAD_REF", "HEAD_SHA", "CLOSED_AT", "GH_TOKEN"]),
    # PR-review suite. The first-pass reviewer's own scripts moved to
    # .github/reviewer/, where the reusable review.yaml runs them.
    ("auto-approve-skipped-pr.sh", ["PR", "GH_REPO"]),
    ("classify-review-skip.sh", ["PR", "GH_REPO", "PAYLOAD_SKIP"]),
    # The resolve credential is no longer an input: it is picked from the
    # GH_TOKEN_* ladder, so PR_INPUT_DIR is the only var this script demands.
    ("approve-if-reviewer-hold-clear.sh", ["GH_REPO", "PR"]),
    ("sweep-reviewer-holds.mjs", ["GH_REPO"]),
    (
        "dispatch-delta-review-for-sha.mjs",
        ["GH_REPO", "SHA", "REVIEW_WORKFLOW"],
    ),
    # merge-delta reviewer + remerge-diff report suite
    ("prepare-merge-delta-input.mjs", ["PR", "PR_INPUT_DIR"]),
    ("post-merge-delta-review.sh", ["PR", "GH_REPO", "PR_INPUT_DIR"]),
    ("remerge-diff-report.py", ["BASE_SHA", "HEAD_SHA"]),
    ("precommit-range-base.sh", ["GITHUB_REPOSITORY", "GITHUB_BASE_REF", "GH_TOKEN"]),
]

# The same smoke test over .github/reviewer/, whose scripts a consumer's
# reusable-workflow call runs with an environment this repository never builds.
REVIEWER_CASES = [
    ("prepare-pr-review-input.sh", ["PR", "PR_INPUT_DIR"]),
    ("post-pr-review.sh", ["PR", "GH_REPO", "PR_INPUT_DIR"]),
    ("report-reviewer-shortfall.mjs", ["GH_REPO", "PR", "HEAD_SHA", "RUN_URL"]),
]


def _assert_refuses_without_env(
    path: Path, script: str, required_vars: list[str], cwd: Path
) -> None:
    # Run with all required vars scrubbed so the script's `${VAR:?…}` guard (or,
    # for a Python script, its bare `os.environ[...]` lookup, or, for a Node
    # script, its requireEnv) fires.
    interpreters = {".py": [sys.executable], ".mjs": [node_binary()]}
    interpreter = interpreters.get(path.suffix, ["bash"])
    env = {"PATH": "/usr/bin:/bin"}
    result = subprocess.run(
        [*interpreter, str(path)],
        cwd=cwd,
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode != 0, (
        f"{script} should exit non-zero with no env vars set, got 0"
    )
    # The unset variable should appear in stderr (bash's `${VAR:?msg}` syntax
    # prints "VAR: msg" — at minimum one of the required names must be cited).
    err = result.stderr
    assert any(var in err for var in required_vars), (
        f"{script} stderr should mention one of {required_vars}: {err}"
    )


@pytest.mark.parametrize("script, required_vars", CASES, ids=[c[0] for c in CASES])
def test_script_exits_when_required_var_missing(
    tmp_path: Path, script: str, required_vars: list[str]
) -> None:
    _assert_refuses_without_env(SCRIPTS / script, script, required_vars, tmp_path)


@pytest.mark.parametrize(
    "script, required_vars", REVIEWER_CASES, ids=[c[0] for c in REVIEWER_CASES]
)
def test_reviewer_script_exits_when_required_var_missing(
    tmp_path: Path, script: str, required_vars: list[str]
) -> None:
    _assert_refuses_without_env(REVIEWER / script, script, required_vars, tmp_path)
