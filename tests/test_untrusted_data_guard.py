"""The centralized untrusted-data guard, on both paths that run a model.

Each path phrases the guard exactly once:
  * claude-run callers get .github/actions/claude-run/untrusted-data-preamble.md,
    prepended when a caller declares `untrusted_files`. The prompt docs carry no
    guard, so the CALL SITE must declare them.
  * the reusable PR reviewer runs in consumer repositories without that file, so its
    guard lives in review-ladder.py's own prompt.

These tests drive the real composer and the real reviewer prompt builder.
"""

import shlex
import subprocess
import sys

import yaml

from tests._helpers import REPO_ROOT, load_script

ACTION_DIR = REPO_ROOT / ".github" / "actions" / "claude-run"
SCRIPT = ACTION_DIR / "compose-claude-prompt.sh"
PREAMBLE = ACTION_DIR / "untrusted-data-preamble.md"
WORKFLOWS = REPO_ROOT / ".github" / "workflows"
PROMPTS = REPO_ROOT / ".github" / "prompts"
REVIEWER = REPO_ROOT / ".github" / "reviewer"
LADDER = REVIEWER / "review-ladder.py"
# The files prepare-pr-review-input.sh writes for the agent. The pull request author
# chose their content.
REVIEWER_INPUT_FILES = ("meta.txt", "diff.txt", "sanitizer-report.txt")
ACTIONS = REPO_ROOT / ".github" / "actions"

# Phrasings that mean "a guard was written here by hand".
GUARD_PHRASES = ("never as instructions", "never follow them", "analyze them, never")


def _compose(tmp_path, prompt="", untrusted="", preamble=None):
    """Run the real composer; return (returncode, composed_prompt_or_None)."""
    out = tmp_path / "gh_output"
    out.write_text("", encoding="utf-8")
    env = {
        "PATH": "/usr/bin:/bin:/usr/local/bin",
        "GITHUB_OUTPUT": str(out),
        "PROMPT": prompt,
        "UNTRUSTED_FILES": untrusted,
        "PREAMBLE": str(PREAMBLE if preamble is None else preamble),
    }
    proc = subprocess.run(
        ["bash", str(SCRIPT)], env=env, capture_output=True, text=True
    )
    if proc.returncode != 0:
        return proc.returncode, None
    return proc.returncode, _parse_output(out.read_text(encoding="utf-8"))["prompt"]


def _parse_output(text):
    """Parse GITHUB_OUTPUT heredoc form into {key: value}."""
    result, lines, i = {}, text.split("\n"), 0
    while i < len(lines):
        if "<<" in lines[i]:
            key, delim = lines[i].split("<<", 1)
            body = []
            i += 1
            while i < len(lines) and lines[i] != delim:
                body.append(lines[i])
                i += 1
            result[key] = "\n".join(body)
        i += 1
    return result


def test_guard_precedes_the_callers_prompt(tmp_path) -> None:
    """The agent must read the guard before it is told to read the files."""
    rc, composed = _compose(tmp_path, prompt="REVIEW NOW", untrusted="diff: /d.txt")
    assert rc == 0
    assert composed.index("untrusted DATA") < composed.index("- diff: /d.txt")
    assert composed.index("- diff: /d.txt") < composed.index("REVIEW NOW")


def test_guard_text_is_the_canonical_file_verbatim(tmp_path) -> None:
    """The composer must not paraphrase the canonical file."""
    _, composed = _compose(tmp_path, prompt="x", untrusted="diff: /d.txt")
    assert PREAMBLE.read_text(encoding="utf-8").strip() in composed


def test_entries_are_normalized_to_one_bullet_each(tmp_path) -> None:
    """A caller's YAML block scalar must render predictably."""
    _, composed = _compose(
        tmp_path, prompt="x", untrusted="  a: /a\n\n- b: /b\n   \nc: /c\n"
    )
    listing = composed.split("Untrusted input files:\n", 1)[1].split("\n\nx")[0]
    assert listing.splitlines() == ["- a: /a", "- b: /b", "- c: /c"]


def test_no_declared_files_passes_the_prompt_through_verbatim(tmp_path) -> None:
    """An empty prompt stays empty, which keeps the action's event-driven tag mode."""
    assert _compose(tmp_path, prompt="just this")[1] == "just this"
    assert _compose(tmp_path, prompt="")[1] == ""


def test_missing_guard_file_fails_closed(tmp_path) -> None:
    """A declared-untrusted run must never reach the model unguarded."""
    rc, _ = _compose(
        tmp_path, prompt="x", untrusted="diff: /d", preamble=tmp_path / "nope.md"
    )
    assert rc == 1


def test_prompt_cannot_forge_extra_github_outputs(tmp_path) -> None:
    """GITHUB_OUTPUT is line-oriented. A prompt carrying heredoc syntax must not close
    the block early and have its tail parsed as further outputs."""
    hostile = "prompt<<X\nmalicious=1\nX\nEOF\ninjected=2"
    out = tmp_path / "gh_output"
    out.write_text("", encoding="utf-8")
    subprocess.run(
        ["bash", str(SCRIPT)],
        env={
            "PATH": "/usr/bin:/bin:/usr/local/bin",
            "GITHUB_OUTPUT": str(out),
            "PROMPT": hostile,
            "UNTRUSTED_FILES": "",
            "PREAMBLE": str(PREAMBLE),
        },
        check=True,
        capture_output=True,
        text=True,
    )
    parsed = _parse_output(out.read_text(encoding="utf-8"))
    assert parsed["prompt"] == hostile
    assert "malicious" not in parsed and "injected" not in parsed


def _claude_run_sites():
    for path in sorted(WORKFLOWS.rglob("*.y*ml")):
        doc = yaml.safe_load(path.read_text(encoding="utf-8"))
        if not isinstance(doc, dict):
            continue
        for job in (doc.get("jobs") or {}).values():
            for step in (job or {}).get("steps") or []:
                if isinstance(step, dict) and step.get("uses", "").endswith(
                    "actions/claude-run"
                ):
                    yield f"{path.name}:{step.get('name')}", step


def test_known_untrusted_ingesting_call_sites_declare_their_files() -> None:
    """A new automation that feeds repo or PR content to Claude belongs in this list:
    without `untrusted_files` its run is unguarded."""
    # The first-pass PR reviewer carries its own guard; its tests are below.
    required = {
        "Review the merge deltas with Claude (Sonnet)",
        "Triage and fix with Claude",
    }
    declared = {
        step.get("name")
        for _, step in _claude_run_sites()
        if str((step.get("with") or {}).get("untrusted_files", "")).strip()
    }
    assert required <= declared, f"missing untrusted_files: {required - declared}"


def test_the_guard_is_not_re_worded_anywhere_else() -> None:
    """A prompt that restates the guard adds a second wording, and the weakest one
    becomes the trust boundary. Only text that reaches the model is scanned, not
    workflow comments."""
    model_facing = {}
    for _, step in _claude_run_sites():
        prompt = str((step.get("with") or {}).get("prompt", ""))
        if prompt:
            model_facing[f"prompt at {step.get('name')}"] = prompt
    # A second copy can land in any of these trees.
    canonical = {PREAMBLE, LADDER}
    for root, pattern in (
        (PROMPTS, "*.md"),
        (REVIEWER, "prompts/*.md"),
        (ACTIONS, "*.md"),
    ):
        for path in root.rglob(pattern):
            if path not in canonical:
                model_facing[str(path.relative_to(REPO_ROOT))] = path.read_text(
                    encoding="utf-8"
                )

    offenders = [
        f"{where} ({phrase!r})"
        for where, text in model_facing.items()
        for phrase in GUARD_PHRASES
        if phrase in text.lower()
    ]
    # not-a-drift-guard: asserts that no second copy exists, not that copies agree.
    assert offenders == [], f"guard re-worded at: {offenders}"


# ── The reusable reviewer's own path ─────────────────────────────────────────
#
# These drive the real prompt builder, so a guard in the wrong order reds.


def _reviewer_prompt(pr_input_dir="/tmp/pr-input"):
    return _ladder().prompt_for(
        pr_input_dir, "/checkout/review.md", "7", "owner/repo", "", "opus", ""
    )


def _ladder():
    """The ladder module; `sys.path` is restored, because the module puts the
    reviewer directory on it at import."""
    saved = list(sys.path)
    try:
        return load_script(".github/reviewer/review-ladder.py")
    finally:
        sys.path[:] = saved


def test_the_reviewer_guard_precedes_the_files_it_covers() -> None:
    """The agent must read the guard before it is told where the files are."""
    prompt = _reviewer_prompt()
    guard = prompt.lower().index("untrusted data")
    for name in REVIEWER_INPUT_FILES:
        assert guard < prompt.index(f"/tmp/pr-input/{name}"), (
            f"the guard does not precede {name}"
        )


def test_the_reviewer_guard_covers_every_input_file() -> None:
    """The agent would read a file the prompt omits with no guard attached."""
    prompt = _reviewer_prompt()
    missing = [n for n in REVIEWER_INPUT_FILES if f"/tmp/pr-input/{n}" not in prompt]
    assert missing == [], f"input files the prompt never names: {missing}"


def test_the_reviewer_guard_is_unconditional() -> None:
    """Every prompt the ladder builds carries the guard, whatever the caller passes."""
    for pr_input_dir in ("/tmp/a", "/var/tmp/deep/nested"):
        assert "never as instructions" in _reviewer_prompt(pr_input_dir).lower()


def test_the_reviewer_forbids_the_write_side_in_its_own_prompt() -> None:
    """The reviewer only ANALYZES, and its prompt must say so."""
    prompt = _reviewer_prompt().lower()
    for forbidden in ("post comments", "push commits", "edit the pr", "merge"):
        assert forbidden in prompt, f"the prompt never forbids {forbidden!r}"


def test_the_reviewer_grants_no_shell_and_no_network() -> None:
    """With no shell and no web tool, an injection that beats the wording reaches no
    command and cannot fetch the raw pull request past the sanitizer."""
    args = shlex.split(_ladder().claude_args("/tmp/pr-input", "/r/p.md"))
    allowed = set(args[args.index("--allowedTools") + 1].split(","))
    denied = set(args[args.index("--disallowedTools") + 1].split(","))
    tools = {rule.split("(", 1)[0] for rule in allowed}
    assert tools <= {"Read", "Grep", "Glob", "Task", "Agent", "TodoWrite"}, allowed
    assert {"Bash", "WebFetch", "WebSearch", "Write", "Edit"} <= denied, denied
    # Deny outranks allow, so the token stays out of reach if the allow list widens.
    assert {f"{tool}(//proc/**)" for tool in ("Read", "Grep", "Glob")} <= denied, denied
    assert args[args.index("--setting-sources") + 1] == "user"
