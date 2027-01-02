"""Every `*.test.mjs` in the tree must be matched by the `pnpm test` runner.

`node --test` takes an explicit list of glob patterns and never loads a suite that
no pattern reaches, yet the run still passes. This checks every test file that
exists, so a new suite needs no edit here.
"""

import json
import shlex
import subprocess
from glob import glob

from tests._helpers import REPO_ROOT

PACKAGE_JSON = REPO_ROOT / "package.json"


def _runner_patterns() -> list[str]:
    """The glob patterns `pnpm test` hands to `node --test`. Fails loudly when the
    command has no `--test` flag, so the assertion below cannot pass vacuously."""
    test_script = json.loads(PACKAGE_JSON.read_text())["scripts"]["test"]
    tokens = shlex.split(test_script)
    assert "--test" in tokens, (
        f"package.json scripts.test no longer invokes `node --test`: {test_script!r}. "
        "This guard derives the runner's file set from that flag — re-point it."
    )
    patterns = [
        t for t in tokens[tokens.index("--test") + 1 :] if not t.startswith("-")
    ]
    assert patterns, (
        f"`node --test` in scripts.test has no path/glob arguments: {test_script!r}. "
        "Bare `node --test` uses Node's own discovery, which this guard cannot model."
    )
    return patterns


def _tracked_js_test_files() -> set[str]:
    """Repo-relative paths of every tracked `*.test.mjs`. Reads git's index, so an
    untracked scratch file cannot fail the suite."""
    out = subprocess.run(
        ["git", "ls-files", "*.test.mjs"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    return {line for line in out.splitlines() if line}


def test_every_js_test_file_is_reached_by_the_runner() -> None:
    tracked = _tracked_js_test_files()
    assert tracked, (
        "No tracked *.test.mjs files found — this guard would pass vacuously. "
        "Check the git ls-files pattern."
    )

    covered: set[str] = set()
    for pattern in _runner_patterns():
        covered.update(glob(pattern, root_dir=REPO_ROOT, recursive=True))

    unreached = tracked - covered
    assert not unreached, (
        "These test suites exist but no `node --test` pattern in package.json "
        f"reaches them, so `pnpm test` never loads them: {sorted(unreached)}. "
        "Add a covering glob to scripts.test."
    )
