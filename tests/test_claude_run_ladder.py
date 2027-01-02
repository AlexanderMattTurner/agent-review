"""Behavioral tests for the credential ladder in .github/actions/claude-run.

The model guard: an EMPTY `model` renders a `--model` flag with no value, and
claude-code-action then silently runs on its own default. The guard step refuses
that before any rung runs.

The ladder: which rungs fire, given which tokens are configured and which work.
An unset middle tier must not stop the tiers below it. One extra attempt repeats
the LAST rung's credential, only when that rung's failure billed nothing.

The tests execute the action's real shell bodies and evaluate its real `if:`
expressions against a simulated step context.

# covers: .github/actions/claude-run/action.yaml
"""

import re
import subprocess
import time
from pathlib import Path
from typing import Any

import pytest
import yaml

from tests._helpers import REPO_ROOT

ACTION = REPO_ROOT / ".github" / "actions" / "claude-run" / "action.yaml"
GUARD_STEP = "Refuse an unpinned model"


def _action() -> dict[str, Any]:
    return yaml.safe_load(ACTION.read_text(encoding="utf-8"))


def _steps() -> list[dict[str, Any]]:
    return _action()["runs"]["steps"]


def _token_inputs() -> tuple[str, ...]:
    """The credential inputs in ladder order, read off the action's own inputs, so
    a new tier is covered as soon as it is declared."""
    return tuple(
        name
        for name in _action()["inputs"]
        if name == "oauth_token" or name.startswith("fallback_oauth_token")
    )


TOKEN_INPUTS = _token_inputs()
RUNGS = range(1, len(TOKEN_INPUTS) + 1)
# The free same-credential retry, and the rung it repeats. It sits on the LAST
# rung: a caller with a single token puts it there and has no next credential.
RETRY_ATTEMPT = next(
    step_id
    for step in _steps()
    if (step_id := str(step.get("id", ""))).startswith("a") and step_id.endswith("r")
)
RETRY_RUNG = int(RETRY_ATTEMPT[1:-1])

_ATTEMPT_ID = re.compile(r"^a\d+r?$")
_CHECK_ID = re.compile(r"^c\d+r?$")
_STATE_ID = re.compile(r"^s\d+r?$")
_CREDENTIAL_RUNG_ID = re.compile(r"^a\d+$")
_CLAUDE_CODE_ACTION = "anthropics/claude-code-action@"


def _attempt_ids() -> list[str]:
    return [str(s["id"]) for s in _steps() if _ATTEMPT_ID.match(str(s.get("id", "")))]


def test_every_credential_input_has_a_rung_that_can_spend_it() -> None:
    """A token input with no attempt step is a secret the ladder never reaches."""
    tiers = [i for i in _attempt_ids() if _CREDENTIAL_RUNG_ID.match(i)]
    assert tiers == [f"a{rung}" for rung in RUNGS]


def test_the_free_retry_spends_its_own_rungs_credential_and_no_other() -> None:
    """A retry wired to any other token input would spend another secret, and a
    zero-cost proof about one credential says nothing about another's bill. The
    simulation below cannot see the `with:` block, so this compares it against
    the repeated rung's own expression."""
    by_id = {str(s.get("id", "")): s for s in _steps()}
    assert RETRY_ATTEMPT in by_id, (
        f"no {RETRY_ATTEMPT} step — a zero-billed failure on a single-token setup "
        "would get no retry at all"
    )
    repeated = by_id[f"a{RETRY_RUNG}"]["with"]["claude_code_oauth_token"]
    assert by_id[RETRY_ATTEMPT]["with"]["claude_code_oauth_token"] == repeated


def test_the_retry_sits_on_the_last_rung_the_ladder_can_reach() -> None:
    """A single-token caller's token fills the LAST rung, so it never reaches a
    retry on an earlier one."""
    assert RETRY_RUNG == max(RUNGS)


def _guard_body() -> str:
    """The guard step's real `run:` body, read from the action definition."""
    guard = next((s for s in _steps() if s.get("name") == GUARD_STEP), None)
    assert guard is not None, (
        f"no {GUARD_STEP!r} step — an empty model would reach claude-code-action "
        "and it would run on its own default"
    )
    assert guard["env"]["MODEL"] == "${{ inputs.model }}"
    return guard["run"]


def _run_guard(model: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["bash", "-c", _guard_body()],
        env={"PATH": "/usr/bin:/bin", "MODEL": model},
        capture_output=True,
        text=True,
        check=False,
    )


def test_the_guard_runs_before_any_credential_attempt() -> None:
    """A guard after the first attempt would refuse only once the run was spent."""
    names = [str(s.get("name", "")) for s in _steps()]
    first_attempt = next(
        i
        for i, s in enumerate(_steps())
        if str(s.get("uses", "")).startswith(_CLAUDE_CODE_ACTION)
    )
    assert names.index(GUARD_STEP) < first_attempt


@pytest.mark.parametrize("model", ["", " ", "\t", "\n", "   \n  "])
def test_an_empty_model_is_refused(model: str) -> None:
    """An unset action input arrives as the empty string, and `--model` followed
    by blanks renders the same valueless flag."""
    proc = _run_guard(model)
    assert proc.returncode == 1, proc.stdout + proc.stderr
    assert "model input is empty" in proc.stderr


@pytest.mark.parametrize("model", ["opus", "claude-haiku-4-5"])
def test_a_pinned_model_passes(model: str) -> None:
    """The pair: the guard must accept a real model."""
    proc = _run_guard(model)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert proc.stderr == ""


# --- The ladder ------------------------------------------------------------
#
# Only the attempts are stubbed: a credential works or it does not. Every
# decision between them runs the action's own `if:` and state-step shell.

_EXPR = re.compile(r"^\$\{\{(?P<body>.*)\}\}$", re.DOTALL)
_TERM = re.compile(
    r"^(?P<lhs>steps\.[A-Za-z0-9_]+\.outputs\.[A-Za-z0-9_]+|inputs\.[A-Za-z0-9_]+)"
    r"\s*(?P<op>==|!=)\s*'(?P<rhs>[^']*)'$"
)


def _read(reference: str, ctx: dict[str, Any]) -> str:
    """Resolve one `steps.<id>.outputs.<name>` / `inputs.<name>` reference.

    Like the runner, a skipped step's outputs resolve to the empty string.
    """
    parts = reference.split(".")
    if parts[0] == "inputs":
        return str(ctx["inputs"].get(parts[1], ""))
    return str(ctx["steps"].get(parts[1], {}).get(parts[3], ""))


def _evaluate_condition(condition: str, ctx: dict[str, Any]) -> bool:
    """Evaluate an `if:` that is a conjunction of comparisons against string
    literals. Anything richer raises, so an unverifiable gate fails this suite."""
    result = True
    for raw in condition.split("&&"):
        term = _TERM.match(raw.strip())
        assert term is not None, f"unsupported expression term: {raw.strip()!r}"
        actual = _read(term["lhs"], ctx)
        matches = actual == term["rhs"]
        result = result and (matches if term["op"] == "==" else not matches)
    return result


def _resolve_value(value: str, ctx: dict[str, Any]) -> str:
    """Resolve a step `env:` value: a literal, or one `${{ … }}` reference."""
    expr = _EXPR.match(str(value))
    if expr is None:
        return str(value)
    return _read(expr["body"].strip(), ctx)


def _resolve_coalesce(value: str, ctx: dict[str, Any]) -> str:
    """Resolve a `${{ a || b || … }}` chain: first non-empty reference wins."""
    expr = _EXPR.match(value.strip())
    assert expr is not None, f"not an expression: {value!r}"
    for alternative in expr["body"].split("||"):
        resolved = _read(alternative.strip(), ctx)
        if resolved:
            return resolved
    return ""


def _run_state_step(
    step: dict[str, Any], ctx: dict[str, Any], out: Path
) -> dict[str, str]:
    """Execute a ladder-state step's real `run:` body and collect its outputs."""
    env = {
        "PATH": "/usr/bin:/bin",
        "GITHUB_OUTPUT": str(out),
        **{k: _resolve_value(v, ctx) for k, v in step.get("env", {}).items()},
    }
    out.write_text("", encoding="utf-8")
    proc = subprocess.run(
        ["bash", "-c", step["run"]],
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode == 0, proc.stdout + proc.stderr
    written = out.read_text(encoding="utf-8").strip().splitlines()
    return dict(line.split("=", 1) for line in written if line)


class LadderRun:
    """Which attempts the ladder spent, and what it reported back."""

    def __init__(self) -> None:
        self.attempts: list[str] = []
        self.backoffs: list[int] = []
        self.errored = ""
        self.execution_file = ""


def _simulate(
    tmp_path: Path,
    *,
    configured: set[int],
    working: set[int] = frozenset(),
    zero_billed: bool = False,
    retry_works: bool = False,
) -> LadderRun:
    """Run the ladder with `configured` tokens present and `working` ones alive.

    `zero_billed` is what claude-run-errored.sh reports for every attempt: true
    for a failure that never reached inference, false for one that billed.
    `retry_works` is independent of `working`: a credential can fail once and
    serve the next request."""
    inputs = dict.fromkeys(TOKEN_INPUTS, "")
    for rung in configured:
        inputs[TOKEN_INPUTS[rung - 1]] = f"token-{rung}"
    inputs |= {
        "model": "sonnet",
        "prompt": "p",
        "claude_args": "",
        "github_token": "t",
        "gate_execution": "false",
    }
    ctx: dict[str, Any] = {"inputs": inputs, "steps": {}}
    succeeds = {f"a{rung}" for rung in working} | (
        {RETRY_ATTEMPT} if retry_works else set()
    )
    run = LadderRun()
    out = tmp_path / "github_output"

    for step in _steps():
        if "if" in step and not _evaluate_condition(step["if"], ctx):
            continue
        step_id = str(step.get("id", ""))
        if _ATTEMPT_ID.match(step_id):
            run.attempts.append(step_id)
            ctx["steps"][step_id] = {"execution_file": f"execution-{step_id}.json"}
        elif _CHECK_ID.match(step_id):
            # An attempt that never wrote a log is errored. zero_cost is
            # independent of errored, because a healthy run can bill nothing.
            attempt = f"a{step_id[1:]}"
            ran = attempt in ctx["steps"]
            ctx["steps"][step_id] = {
                "errored": "false" if (ran and attempt in succeeds) else "true",
                "zero_cost": "true" if zero_billed else "false",
            }
        elif _STATE_ID.match(step_id):
            ctx["steps"][step_id] = _run_state_step(step, ctx, out)
        elif step_id == "resolve_log":
            ctx["steps"][step_id] = {
                "execution_file": _resolve_coalesce(step["env"]["EXEC_FILE"], ctx)
            }
        elif str(step.get("name", "")).startswith("Back off"):
            run.backoffs.append(int(step["env"]["BACKOFF_SECONDS"]))
        elif str(step.get("name", "")) == "Propagate failover result":
            # The propagate step is the composite's only failure verdict.
            run.errored = "true"

    run.errored = run.errored or "false"
    run.execution_file = _read("steps.resolve_log.outputs.execution_file", ctx)
    return run


def test_a_gap_in_the_token_list_does_not_truncate_the_ladder(tmp_path: Path) -> None:
    """Tier 4 is unset between live tiers 3 and 5. Its SKIPPED check must not end
    the ladder, or tiers 5 and 6 never fire."""
    run = _simulate(tmp_path, configured={1, 3, 5, 6})
    assert run.attempts == ["a1", "a3", "a5", "a6"]


def test_the_free_retry_does_not_swallow_the_ladders_failure(tmp_path: Path) -> None:
    """The pending state passes THROUGH the retry to the propagate gate. A retry
    that reported its own skip as an answer would turn an exhausted ladder green."""
    run = _simulate(tmp_path, configured={1, 3, 5, 6}, zero_billed=True)
    assert run.attempts == ["a1", "a3", "a5", "a6"]
    assert run.errored == "true"


def test_a_setup_holding_only_the_last_rung_pays_for_no_earlier_tier(
    tmp_path: Path,
) -> None:
    """One token, in the last rung. Attempting an unset tier would spend a dead
    invocation and a backoff before the only real credential."""
    run = _simulate(tmp_path, configured={max(RUNGS)})
    assert run.attempts == [f"a{max(RUNGS)}"]
    assert run.backoffs == [], "an unset tier must cost no wait either"


def test_every_configured_rung_is_spent_before_the_ladder_gives_up(
    tmp_path: Path,
) -> None:
    run = _simulate(tmp_path, configured=set(RUNGS))
    assert run.attempts == [f"a{rung}" for rung in RUNGS]


@pytest.mark.parametrize("gap", [2, 3, 4, 5, 6])
def test_each_single_unset_tier_is_stepped_over(tmp_path: Path, gap: int) -> None:
    """Every tier but the last can be a gap; the last has no successor to strand."""
    configured = set(RUNGS) - {gap}
    run = _simulate(tmp_path, configured=configured)
    assert run.attempts == [f"a{rung}" for rung in sorted(configured)]


@pytest.mark.parametrize("winner", list(RUNGS))
def test_the_ladder_stops_at_the_first_credential_that_works(
    tmp_path: Path, winner: int
) -> None:
    """The pair for the gap tests: a ladder that ignored `errored` would pass them
    while it burned every token on every run."""
    run = _simulate(tmp_path, configured=set(RUNGS), working={winner})
    assert run.attempts == [f"a{rung}" for rung in range(1, winner + 1)]
    assert run.errored == "false"
    assert run.execution_file == f"execution-a{winner}.json"


def test_an_exhausted_ladder_fails_rather_than_reporting_success(
    tmp_path: Path,
) -> None:
    """The caller must never see green for a run no credential completed."""
    run = _simulate(tmp_path, configured=set(RUNGS))
    assert run.errored == "true"
    assert run.execution_file == f"execution-a{len(TOKEN_INPUTS)}.json"


def test_a_lone_dead_primary_still_fails(tmp_path: Path) -> None:
    """No fallback is configured and the failure billed, so nothing can retry."""
    run = _simulate(tmp_path, configured={1})
    assert run.attempts == ["a1"]
    assert run.errored == "true"


# --- The free same-credential retry ----------------------------------------


@pytest.mark.parametrize(
    ("zero_billed", "expected"),
    [(True, [f"a{RETRY_RUNG}", RETRY_ATTEMPT]), (False, [f"a{RETRY_RUNG}"])],
)
def test_only_a_zero_billed_failure_earns_a_free_same_credential_retry(
    tmp_path: Path, zero_billed: bool, expected: list[str]
) -> None:
    """Both directions, with only the last rung's token configured.

    zero_billed: the failure never reached inference, so one repeat is free.
    Otherwise the run failed on the work, and a repeat would bill again.
    """
    run = _simulate(tmp_path, configured={RETRY_RUNG}, zero_billed=zero_billed)
    assert run.attempts == expected


@pytest.mark.parametrize("zero_billed", [True, False])
def test_a_non_errored_run_is_never_retried(tmp_path: Path, zero_billed: bool) -> None:
    """A successful run can report zero_cost=true, so the retry gate must also
    read the cumulative ladder state."""
    run = _simulate(
        tmp_path, configured=set(RUNGS), working={1}, zero_billed=zero_billed
    )
    assert run.attempts == ["a1"]
    assert run.errored == "false"
    assert run.execution_file == "execution-a1.json"


@pytest.mark.parametrize("retry_works", [True, False])
def test_the_outputs_report_the_free_retry_when_it_is_the_last_attempt(
    tmp_path: Path, retry_works: bool
) -> None:
    """The `||` chain must put the retry ahead of the rung it repeats, or the
    caller classifies a superseded attempt's log."""
    run = _simulate(
        tmp_path, configured={RETRY_RUNG}, zero_billed=True, retry_works=retry_works
    )
    assert run.attempts == [f"a{RETRY_RUNG}", RETRY_ATTEMPT]
    assert run.errored == ("false" if retry_works else "true")
    assert run.execution_file == f"execution-{RETRY_ATTEMPT}.json"


def test_a_successful_free_retry_ends_the_ladder_green(tmp_path: Path) -> None:
    """A repeat that delivered must leave the ladder reporting success, or the
    propagate gate fails a run that got its answer."""
    run = _simulate(tmp_path, configured=set(RUNGS), zero_billed=True, retry_works=True)
    assert run.attempts == [f"a{rung}" for rung in RUNGS] + [RETRY_ATTEMPT]
    assert run.errored == "false"


def test_the_free_retry_waits_out_the_blip_before_repeating(tmp_path: Path) -> None:
    """A back-to-back repeat lands inside the same sub-second fault the first
    attempt hit."""
    run = _simulate(tmp_path, configured={RETRY_RUNG}, zero_billed=True)
    assert len(run.backoffs) == 1, "the free retry fired with no wait before it"
    assert run.backoffs[0] >= 5, "a sub-5s wait does not outlast a provider blip"
    assert run.backoffs[0] <= 60, f"a free retry should not idle {run.backoffs[0]}s"


def test_each_retry_waits_and_the_total_wait_is_bounded(tmp_path: Path) -> None:
    """A credential-side rejection costs ~500ms, so without real waits one
    provider blip takes every rung. The waits escalate, and are bounded so a run
    of dead credentials does not hold a runner. The failure here is billed, which
    skips the free retry and its separate, shorter wait."""
    run = _simulate(tmp_path, configured=set(RUNGS))
    assert len(run.backoffs) == len(RUNGS) - 1
    assert all(
        earlier < later
        for earlier, later in zip(run.backoffs, run.backoffs[1:], strict=False)
    )
    assert run.backoffs[0] >= 5, "a sub-5s wait does not outlast a provider blip"
    assert sum(run.backoffs) <= 300, f"ladder adds {sum(run.backoffs)}s of wall clock"


def test_no_backoff_is_spent_once_a_credential_works(tmp_path: Path) -> None:
    """A healthy primary waits for nothing."""
    run = _simulate(tmp_path, configured=set(RUNGS), working={1})
    assert run.backoffs == []


def test_the_backoff_step_really_sleeps_for_its_configured_seconds() -> None:
    """The simulation above only reads the declared budget; this proves the body
    spends it."""
    step = next(s for s in _steps() if str(s.get("name", "")).startswith("Back off"))
    started = time.monotonic()
    proc = subprocess.run(
        ["bash", "-c", step["run"]],
        env={"PATH": "/usr/bin:/bin", "BACKOFF_SECONDS": "1"},
        capture_output=True,
        text=True,
        check=False,
    )
    elapsed = time.monotonic() - started
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert elapsed >= 1.0, f"backoff body returned after {elapsed:.2f}s"


def test_every_retry_rung_is_preceded_by_a_backoff_on_its_own_gate() -> None:
    """One unspaced rung lets a blip take two credentials at once, and a looser
    gate idles a runner before an attempt that never happens.

    A credential rung's backoff carries ONE extra clause: it is skipped until some
    attempt has run, so a setup holding only the last rung waits for nothing."""
    steps = _steps()
    for index, step in enumerate(steps):
        rung = str(step.get("id", ""))
        if not _ATTEMPT_ID.match(rung) or rung == "a1":
            continue
        backoff = steps[index - 1]
        assert str(backoff.get("name", "")).startswith("Back off"), (
            f"rung {rung} retries with no preceding backoff"
        )
        attempt_gate = " ".join(str(step["if"]).split())
        backoff_gate = " ".join(str(backoff["if"]).split())
        if backoff_gate == attempt_gate:
            continue
        state = attempt_gate.split(".")[1]
        assert backoff_gate == (
            f"{attempt_gate} && steps.{state}.outputs.any_attempt == 'true'"
        ), f"rung {rung}'s backoff gate is not its attempt gate plus any_attempt"
