"""Drift guard: tool version pins must agree across every file that pins them.

A mismatch makes local hooks behave differently from CI. The pinned tools:

  ruff            session-setup.sh, .pre-commit-config.yaml
  zizmor          session-setup.sh, .pre-commit-config.yaml, zizmor.yaml
  python          .python-version, .pre-commit-config.yaml, pre-commit.yaml
  ci-truth-serum  .pre-commit-config.yaml, sync-required-checks.yaml

The python pin is the interpreter pre-commit's Python-based hooks run under. A
ci-truth-serum mismatch means the lint that classifies required-check annotations
and the tool that applies them to the branch ruleset parse differently.
"""

import re
import subprocess
from pathlib import Path

import pytest

from tests._helpers import REPO_ROOT

# The pins live in bash, YAML, and a plain version file, with no shared runtime
# source to hoist the value into, so this guard has to stay.
pytestmark = pytest.mark.drift_guard(
    "pins live in bash, YAML, and workflow files — no shared runtime source"
)

SESSION_SETUP = REPO_ROOT / ".claude" / "hooks" / "session-setup.sh"
PRE_COMMIT_CFG = REPO_ROOT / ".pre-commit-config.yaml"
ZIZMOR_WORKFLOW = REPO_ROOT / ".github" / "workflows" / "zizmor.yaml"
PYTHON_VERSION_FILE = REPO_ROOT / ".python-version"
PRE_COMMIT_WORKFLOW = REPO_ROOT / ".github" / "workflows" / "pre-commit.yaml"
SYNC_REQUIRED_CHECKS_WORKFLOW = (
    REPO_ROOT / ".github" / "workflows" / "sync-required-checks.yaml"
)


def _search(
    pattern: str, path: Path, *, flags: int = 0, group: int | tuple[int, ...] = 1
) -> str:
    """Return the named capture group(s) of *pattern* in *path*, joined with `@`.

    Fails when the pattern matches nothing, so a moved pin cannot pass vacuously."""
    m = re.search(pattern, path.read_text(), flags)
    assert m, f"Pattern {pattern!r} matched nothing in {path}"
    if isinstance(group, int):
        return m.group(group)
    return "@".join(m.group(n) for n in group)


def _session_setup_pin(tool: str) -> str:
    """Version pinned for *tool* by an uv_install_if_missing call in session-setup.sh."""
    return _search(
        rf'uv_install_if_missing\s+{re.escape(tool)}\s+"[^"]*?==([^"]+)"',
        SESSION_SETUP,
    )


def _precommit_ruff_pin() -> str:
    scripts = REPO_ROOT / ".github" / "scripts"
    run = subprocess.run(
        [
            "bash",
            scripts / "run-with-pyyaml.sh",
            scripts / "ruff_pin.py",
            PRE_COMMIT_CFG,
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    assert run.stdout.strip(), f"ruff_pin.py found no ruff pin in {PRE_COMMIT_CFG}"
    return run.stdout.strip()


def _ruff_pins() -> dict[str, str]:
    # rev: sits on the line directly under the repo:, so no DOTALL — keeping the
    # match line-local prevents .* from skipping across to another repo's rev:.
    return {
        "session-setup.sh": _session_setup_pin("ruff"),
        ".pre-commit-config.yaml": _precommit_ruff_pin(),
    }


def _zizmor_pins() -> dict[str, str]:
    return {
        "session-setup.sh": _session_setup_pin("zizmor"),
        ".pre-commit-config.yaml": _search(r'zizmor==([^"\]]+)"', PRE_COMMIT_CFG),
        "zizmor.yaml": _search(r"uvx zizmor==(\S+)", ZIZMOR_WORKFLOW),
    }


def _python_pins() -> dict[str, str]:
    return {
        ".python-version": PYTHON_VERSION_FILE.read_text().strip(),
        ".pre-commit-config.yaml": _search(
            r"default_language_version:\s*\n\s*python:\s*python(\S+)", PRE_COMMIT_CFG
        ),
        "pre-commit.yaml": _search(
            r'python-version:\s*"?(\S+?)"?\s*$', PRE_COMMIT_WORKFLOW, flags=re.MULTILINE
        ),
    }


def _ci_truth_serum_pins() -> dict[str, str]:
    return {
        # The OWNER is captured with the sha: a fork or a rename moves one file
        # and not the other, and two files pinning the same sha under different
        # owners are still two different tools.
        ".pre-commit-config.yaml": _search(
            r"github\.com/(\S+/ci-truth-serum)\s+rev:\s+(\S+)",
            PRE_COMMIT_CFG,
            group=(1, 2),
        ),
        "sync-required-checks.yaml": _search(
            r"ci-truth-serum @ git\+https://github\.com/(\S+/ci-truth-serum)@([^\"\s]+)",
            SYNC_REQUIRED_CHECKS_WORKFLOW,
            group=(1, 2),
        ),
    }


@pytest.mark.parametrize(
    "pins_fn",
    [_ruff_pins, _zizmor_pins, _python_pins, _ci_truth_serum_pins],
    ids=["ruff", "zizmor", "python", "ci-truth-serum"],
)
def test_version_pins_agree(pins_fn) -> None:
    pins = pins_fn()
    unique = set(pins.values())
    assert len(unique) == 1, (
        f"Version pins disagree across files: {pins}. Update them together."
    )
