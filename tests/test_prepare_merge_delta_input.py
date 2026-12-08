"""Behavioral tests for .github/scripts/prepare-merge-delta-input.mjs — the step
that fetches a PR head as data, renders its hand-authored merge deltas, and
sanitizes them for the merge-delta reviewer.

The real script runs in a real git checkout of the base branch, and fetches the
PR head from a real `origin` that carries `refs/pull/<n>/head`. The renderer and
the sanitizer are the real ones, so has_deltas reports what they found.
"""

import subprocess
from pathlib import Path

import pytest

from tests._helpers import REPO_ROOT, current_path, node_binary

SCRIPT = REPO_ROOT / ".github" / "scripts" / "prepare-merge-delta-input.mjs"
INTERPRETER = [node_binary()]
PR = "5"


def git(repo: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(repo), *args], capture_output=True, text=True, check=True
    ).stdout


def commit(repo: Path, path: str, text: str, message: str) -> str:
    (repo / path).write_text(text, encoding="utf-8")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", message)
    return git(repo, "rev-parse", "HEAD").strip()


@pytest.fixture
def checkout(tmp_path: Path) -> Path:
    """A base-branch checkout whose `origin` is a bare repository, holding one
    base commit on `main`."""
    origin = tmp_path / "origin.git"
    git(tmp_path, "init", "-q", "--bare", "-b", "main", str(origin))
    work = tmp_path / "work"
    work.mkdir()
    git(work, "init", "-q", "-b", "main")
    for key, value in (
        ("user.email", "t@t"),
        ("user.name", "t"),
        ("commit.gpgsign", "false"),
        ("core.hooksPath", "/dev/null"),
    ):
        git(work, "config", key, value)
    git(work, "remote", "add", "origin", str(origin))
    commit(work, "f.txt", "one\ntwo\nthree\n", "base")
    return work


def publish_pr_head(work: Path, ref: str) -> None:
    """Push REF as the PR's head ref and `main` as the base, then leave the
    checkout on `main`, as actions/checkout leaves the trusted base."""
    git(work, "push", "-q", "origin", f"{ref}:refs/pull/{PR}/head", "main:main")
    git(work, "checkout", "-q", "main")


def evil_merge(work: Path) -> None:
    """A PR branch that merges `main` and invents a line neither parent had."""
    git(work, "checkout", "-q", "-b", "side")
    commit(work, "f.txt", "one\nTHEIRS\nthree\n", "side change")
    git(work, "checkout", "-q", "main")
    commit(work, "f.txt", "one\nOURS\nthree\n", "main change")
    git(work, "checkout", "-q", "side")
    res = subprocess.run(
        ["git", "-C", str(work), "merge", "--no-edit", "main"],
        capture_output=True,
        text=True,
        check=False,
    )
    assert res.returncode != 0, "fixture must actually conflict"
    (work / "f.txt").write_text(
        "one\nOURS\nTHEIRS\nINVENTED\nthree\n", encoding="utf-8"
    )
    git(work, "add", "-A")
    git(work, "commit", "-q", "--no-edit")


def run(work: Path, tmp_path: Path) -> tuple[subprocess.CompletedProcess, Path, str]:
    """Run the script in WORK. Return (proc, PR_INPUT_DIR, GITHUB_OUTPUT text)."""
    # The script reads its renderer and sanitizer from beside itself, never from
    # the checkout it runs in, so WORK holds neither.
    pr_dir = tmp_path / "pr-input"
    output = tmp_path / "github_output"
    output.write_text("", encoding="utf-8")
    proc = subprocess.run(
        [*INTERPRETER, str(SCRIPT)],
        cwd=work,
        capture_output=True,
        text=True,
        check=False,
        env={
            "PATH": current_path(),
            "HOME": str(tmp_path),
            "GH_TOKEN": "fixture-token",
            "PR": PR,
            "PR_INPUT_DIR": str(pr_dir),
            "GITHUB_OUTPUT": str(output),
        },
    )
    return proc, pr_dir, output.read_text(encoding="utf-8")


def test_an_evil_merge_is_rendered_and_sanitized(checkout: Path, tmp_path: Path):
    evil_merge(checkout)
    publish_pr_head(checkout, "side")
    proc, pr_dir, output = run(checkout, tmp_path)
    assert proc.returncode == 0, proc.stderr
    assert output == "has_deltas=true\n"
    delta = (pr_dir / "merge-delta.txt").read_text(encoding="utf-8")
    assert "INVENTED" in delta
    assert (pr_dir / "merge-delta.report.txt").is_file()


def test_a_pr_with_no_merge_has_no_deltas(checkout: Path, tmp_path: Path):
    git(checkout, "checkout", "-q", "-b", "side")
    commit(checkout, "f.txt", "one\ntwo\nthree\nfour\n", "a plain change")
    publish_pr_head(checkout, "side")
    proc, pr_dir, output = run(checkout, tmp_path)
    assert proc.returncode == 0, proc.stderr
    assert output == "has_deltas=false\n"
    assert not (pr_dir / "merge-delta.txt").exists()
    assert pr_dir.is_dir()


def test_an_unfetchable_pr_head_fails_loud(checkout: Path, tmp_path: Path):
    """A PR always has refs/pull/N/head, so a failed fetch is a real problem,
    never "no merges"."""
    git(checkout, "push", "-q", "origin", "main:main")
    proc, _, output = run(checkout, tmp_path)
    assert proc.returncode == 1
    assert f"could not fetch refs/pull/{PR}/head" in proc.stderr
    assert output == ""


def test_a_renderer_refusal_fails_loud(checkout: Path, tmp_path: Path):
    """An octopus merge is one --remerge-diff cannot reconstruct. It must red
    the job, never read as has_deltas=false."""
    for name in ("a", "b"):
        git(checkout, "checkout", "-q", "-b", name, "main")
        commit(checkout, f"{name}.txt", f"{name}\n", f"branch {name}")
    git(checkout, "checkout", "-q", "-b", "side", "main")
    commit(checkout, "g.txt", "g\n", "side")
    git(checkout, "merge", "--no-edit", "-q", "a", "b")
    publish_pr_head(checkout, "side")
    proc, _, output = run(checkout, tmp_path)
    assert proc.returncode == 1
    assert "the merge-delta renderer refused or failed" in proc.stderr
    assert output == ""
