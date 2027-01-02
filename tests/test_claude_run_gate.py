"""The execution-log gate as a choke point, on both paths that run a model.

A green model step is not proof Claude ran: an auth failure, a crash before the
result event and a corrupt log all exit 0. So every invocation must be gated.

  * `.github/actions/claude-run` — the composite action holds the gate itself.
  * `.github/workflows/review.yaml` — calls claude-code-action directly, once per
    credential attempt, and runs `checks/claude-execution.py` as its gate.

These tests enumerate every call site, so a future one that opts out fails here.
"""

import yaml

from tests._helpers import REPO_ROOT

ACTION_DIR = REPO_ROOT / ".github" / "actions" / "claude-run"
ACTION = ACTION_DIR / "action.yaml"
GATE_SCRIPT_REL = "check-claude-execution.sh"
# Matching the bare filename instead would make
# test_no_call_site_rehand_rolls_the_gate vacuous: every mention contains it.
GATE_RUN_REF = "${GITHUB_ACTION_PATH}/" + GATE_SCRIPT_REL

REVIEW_WORKFLOW = REPO_ROOT / ".github" / "workflows" / "review.yaml"
CLAUDE_CODE_ACTION = "anthropics/claude-code-action@"
REVIEWER_GATE = "checks/claude-execution.py"
REVIEWER_GATE_SCRIPT = (
    REPO_ROOT / ".github" / "reviewer" / "checks" / "claude-execution.py"
)


def _load(path):
    return yaml.safe_load(path.read_text(encoding="utf-8"))


def _gate_step():
    steps = _load(ACTION)["runs"]["steps"]
    gates = [s for s in steps if GATE_RUN_REF in str(s.get("run", ""))]
    assert len(gates) == 1, f"expected exactly one gate step, found {len(gates)}"
    return gates[0]


def _all_steps():
    """Every step in every workflow and composite action, as (label, step)."""
    roots = [
        (REPO_ROOT / ".github" / "workflows", lambda d: (d.get("jobs") or {}).values()),
        (REPO_ROOT / ".github" / "actions", lambda d: [d.get("runs") or {}]),
    ]
    for directory, containers in roots:
        for path in sorted(directory.rglob("*.y*ml")):
            doc = _load(path)
            if not isinstance(doc, dict):
                continue
            for container in containers(doc):
                if not isinstance(container, dict):
                    continue
                for step in container.get("steps") or []:
                    if isinstance(step, dict):
                        yield f"{path.relative_to(REPO_ROOT)}:{step.get('name')}", step


def _claude_run_call_sites():
    return [
        (label, step)
        for label, step in _all_steps()
        if step.get("uses") == "./.github/actions/claude-run"
    ]


def test_gate_script_path_resolves_from_the_action_directory() -> None:
    """A broken path would fail every Claude run."""
    assert (ACTION_DIR / GATE_SCRIPT_REL).resolve().is_file()


def test_gate_is_on_by_default() -> None:
    """Fail closed: a caller that says nothing still gets gated."""
    assert _load(ACTION)["inputs"]["gate_execution"]["default"] == "true"


def test_gate_step_is_guarded_only_by_the_opt_out() -> None:
    """No other condition may narrow the gate and silently disable it."""
    assert _gate_step()["if"] == "inputs.gate_execution == 'true'"


def test_every_claude_run_call_site_inherits_the_gate() -> None:
    """A call site that sets gate_execution: false must justify itself here."""
    call_sites = _claude_run_call_sites()
    # A floor, because a parser that reads no call site would pass the check below.
    assert len(call_sites) >= 4, f"expected the known callers, found {len(call_sites)}"
    opted_out = [
        label
        for label, step in call_sites
        if str((step.get("with") or {}).get("gate_execution", "true")).lower()
        == "false"
    ]
    assert opted_out == [], f"ungated claude-run call sites: {opted_out}"


# Labels of steps allowed to run check-claude-execution.sh themselves rather than
# through the claude-run composite.
GATE_DIRECT_CALLERS: set[str] = set()


def test_no_call_site_rehand_rolls_the_gate() -> None:
    """The gate lives in one place, with no per-caller copies."""
    rehandrolled = [
        label
        for label, step in _all_steps()
        if GATE_SCRIPT_REL in str(step.get("run", ""))
        and GATE_RUN_REF not in str(step.get("run", ""))
        and label not in GATE_DIRECT_CALLERS
    ]
    assert rehandrolled == [], f"gate re-implemented at: {rehandrolled}"


def test_every_direct_gate_caller_is_still_a_real_step() -> None:
    """The next caller to re-type the gate would silently inherit a stale
    exemption."""
    labels = {label for label, _ in _all_steps()}
    assert GATE_DIRECT_CALLERS <= labels, (
        f"stale gate exemption(s): {GATE_DIRECT_CALLERS - labels}"
    )


def test_execution_log_path_has_a_single_source() -> None:
    """Both consumers read one computed path, so the gate cannot judge a different
    log than the caller reports on."""
    doc = _load(ACTION)
    assert doc["outputs"]["execution_file"]["value"] == (
        "${{ steps.resolve_log.outputs.execution_file }}"
    )
    assert _gate_step()["env"]["EXECUTION_FILE"] == (
        "${{ steps.resolve_log.outputs.execution_file }}"
    )


# ── The reusable reviewer's model path ───────────────────────────────────────
# The attempts are continue-on-error, and ONE gate after the last of them reads
# the newest attempt's log.


def _review_jobs():
    return _load(REVIEW_WORKFLOW)["jobs"]


def _is_model_step(step) -> bool:
    return str(step.get("uses", "")).startswith(CLAUDE_CODE_ACTION)


def _model_jobs():
    """Every job in review.yaml that calls the model, as (name, job)."""
    return [
        (name, job)
        for name, job in _review_jobs().items()
        if any(_is_model_step(s) for s in job.get("steps") or [])
    ]


def test_the_reviewer_gate_script_exists() -> None:
    """The reviewer runs the gate by path, so a moved script would fail every
    review."""
    assert REVIEWER_GATE_SCRIPT.is_file()


def test_one_job_calls_the_model_and_it_holds_no_write_scope() -> None:
    """The job that reads the untrusted diff with a model posts nothing. A prompt
    injection would need a write scope to act on the repository."""
    jobs = _model_jobs()
    assert [name for name, _ in jobs] == ["read"]
    assert jobs[0][1]["permissions"] == {"contents": "read"}


def test_every_attempt_is_judged_and_the_last_one_is_gated() -> None:
    """The judge after each attempt moves its log aside and arms the next rung, so
    no log is overwritten unread. One unconditional gate after the last attempt
    must fail the job when every rung errored."""
    steps = _review_jobs()["read"]["steps"]
    attempts = [i for i, s in enumerate(steps) if _is_model_step(s)]
    assert len(attempts) == len(
        _load(REVIEW_WORKFLOW)[True]["workflow_call"]["secrets"]
    )
    for i in attempts:
        judge = steps[i + 1]
        assert 'review-ladder.py" next' in judge["run"]
        assert judge["if"] == steps[i]["if"]
        assert steps[i]["continue-on-error"] is True
    gates = [i for i, s in enumerate(steps) if REVIEWER_GATE in str(s.get("run", ""))]
    assert len(gates) == 1 and gates[0] > attempts[-1] + 1
    gate = steps[gates[0]]
    assert "if" not in gate
    assert gate["env"]["EXECUTION_FILE"] == "${{ env.REVIEW_EXECUTION_FILE }}"


def _kind_expression(rung: str) -> str:
    return (
        f"${{{{ startsWith(secrets.{rung}, 'sk-ant-oat') && 'oauth' || "
        f"secrets.{rung} != '' && 'metered' || '' }}}}"
    )


def test_the_review_credentials_reach_only_the_steps_that_run_the_model() -> None:
    """A rung in a step that runs repository-supplied code would hand that code a
    paid token. The read job's env holds only each rung's KIND, which names a
    secret without exposing it."""
    holders = []
    for name, job in _review_jobs().items():
        for step in job.get("steps") or []:
            exposed = yaml.safe_dump({"env": step.get("env"), "with": step.get("with")})
            if "secrets.rung_" in exposed and not _is_model_step(step):
                holders.append(f"{name}:{step.get('name')}")
        job_env = job.get("env") or {}
        for key, value in job_env.items():
            if "secrets.rung_" in str(value):
                rung = f"rung_{key.removeprefix('RUNG_').removesuffix('_KIND')}"
                assert value == _kind_expression(rung), f"{name} env {key}"
    assert holders == [], f"credential holders outside the model steps: {holders}"


def test_every_rung_reaches_each_attempt() -> None:
    """Each attempt must be able to select each secret, as an OAuth token and as a
    metered key. Otherwise that rung is a fallback that silently never fires."""
    doc = _load(REVIEW_WORKFLOW)
    declared = set(doc[True]["workflow_call"]["secrets"])
    for _, job in _model_jobs():
        for step in filter(_is_model_step, job["steps"]):
            for key in ("claude_code_oauth_token", "anthropic_api_key"):
                value = str(step["with"][key])
                forwarded = {r for r in declared if f"secrets.{r} " in f"{value} "}
                assert forwarded == declared, f"{key} drops {declared - forwarded}"
