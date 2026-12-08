"""Behavioral tests for .github/reviewer/recheck-pr-review-owed.sh — the second
look the review job takes, inside its concurrency group, before spending a
whole-diff read. Fail direction: an unanswerable query emits skip=false, because
losing a read a possibly-unreviewed PR still owes is worse than one duplicate."""

import json
import subprocess
from pathlib import Path

import pytest

from tests._helpers import REPO_ROOT, reviewer_marker, workflow_jobs

#: What makes a fixture review count against MAX_REVIEWS_PER_PR.
READ_MARKER = reviewer_marker("WHOLE_DIFF_READ_MARKER")

SCRIPT = REPO_ROOT / ".github" / "reviewer" / "recheck-pr-review-owed.sh"
WORKFLOW = REPO_ROOT / ".github" / "workflows" / "review.yaml"

OWN_RUN_ID = 111


def _run(
    tmp_path: Path,
    *,
    review_states: tuple[str, ...] = (),
    runs: list[dict] | None = None,
    jobs: list[dict] | dict[int, list[dict]] | None = None,
    fail: bool = False,
    fail_runs: bool = False,
    fail_jobs: bool = False,
    max_reviews: str = "1",
    max_delta_reviews: str = "1",
    read_kind: str = "first",
    optin: str = "",
    head_sha: str = "",
    label_added_at: str = "",
    review_shas: tuple[str, ...] = (),
) -> tuple[subprocess.CompletedProcess, str, str]:
    """Drive the REAL script with a `gh` stub answering the shared reviews query
    with one NDJSON node per entry in `review_states`, oldest first (nothing at
    all for an empty tuple — how "never reviewed" reaches the script), the
    workflow-runs listing with `runs`, and each per-run jobs listing with `jobs`
    — one list for every run, or a list per run id (the script's own jq does the
    filtering). `review_shas` names the commit each review read. The number of
    entries is what the script compares against MAX_REVIEWS_PER_PR. Returns
    (proc, skip, argv)."""
    gh = tmp_path / "gh"
    nodes = "".join(
        "printf '"
        f'{{"state":"{state}","body":"read {n} {READ_MARKER}",'
        f'"submittedAt":"2024-01-{n + 1:02d}T00:00:00Z",'
        f'"reviewId":"{n + 1}","reviewedSha":"{sha}"}}'
        "\\n' ; "
        for n, (state, sha) in enumerate(
            zip(review_states, review_shas or ("c0ffee",) * len(review_states))
        )
    )
    runs_arm = "exit 7" if fail_runs else 'cat "$RUNS_JSON_FILE"'
    # The run id sits between `actions/runs/` and `/jobs`; a run with no list of
    # its own gets the shared one.
    jobs_arm = (
        "exit 7"
        if fail_jobs
        else 'id="${*##*actions/runs/}"; id="${id%%/jobs*}"; '
        'f="$JOBS_DIR/$id.json"; [[ -f "$f" ]] || f="$JOBS_JSON_FILE"; cat "$f"'
    )
    gh.write_text(
        '#!/usr/bin/env bash\nprintf "%s\\n" "$*" >>"$GH_ARGV_FILE"\n'
        + (
            "exit 7\n"
            if fail
            else (
                f'case "$*" in\n*graphql*) {nodes} ;;\n'
                f"*/jobs*) {jobs_arm} ;;\n"
                f"*actions/workflows*) {runs_arm} ;;\n*) ;;\nesac\n"
            )
        ),
        encoding="utf-8",
    )
    gh.chmod(0o755)
    (tmp_path / "runs.json").write_text(
        json.dumps({"workflow_runs": runs or []}), encoding="utf-8"
    )
    jobs_dir = tmp_path / "jobs"
    jobs_dir.mkdir(exist_ok=True)
    per_run = jobs if isinstance(jobs, dict) else {}
    for run_id, run_jobs in per_run.items():
        (jobs_dir / f"{run_id}.json").write_text(
            json.dumps({"jobs": run_jobs}), encoding="utf-8"
        )
    (tmp_path / "jobs.json").write_text(
        json.dumps({"jobs": [] if isinstance(jobs, dict) else jobs or []}),
        encoding="utf-8",
    )
    out_file = tmp_path / "github_output"
    out_file.write_text("", encoding="utf-8")
    argv_file = tmp_path / "gh_argv"
    argv_file.write_text("", encoding="utf-8")
    proc = subprocess.run(
        ["bash", str(SCRIPT)],
        capture_output=True,
        text=True,
        env={
            "PATH": f"{tmp_path}:/usr/bin:/bin",
            "GITHUB_OUTPUT": str(out_file),
            "GH_ARGV_FILE": str(argv_file),
            "RUNS_JSON_FILE": str(tmp_path / "runs.json"),
            "JOBS_JSON_FILE": str(tmp_path / "jobs.json"),
            "JOBS_DIR": str(jobs_dir),
            "GH_TOKEN": "fake",
            "REPO": "owner/repo",
            "PR": "42",
            "OPTIN": optin,
            "HEAD_SHA": head_sha,
            "LABEL_ADDED_AT": label_added_at,
            "GITHUB_RUN_ID": str(OWN_RUN_ID),
            "GITHUB_WORKFLOW_REF": "owner/repo/.github/workflows/review.yaml@refs/heads/main",
            # Only the delay is test-tuned, so the fail cases still exercise the
            # real "ladder exhausted" path.
            "RETRY_BASE_DELAY": "0",
            # The script takes no default of its own — review.yaml's input owns
            # the number — so every run names one.
            "MAX_REVIEWS_PER_PR": max_reviews,
            "MAX_DELTA_REVIEWS_PER_PR": max_delta_reviews,
            # Which budget the run is spending. `first` is the push-driven read;
            # `delta` is the dispatched accumulated one.
            "READ_KIND": read_kind,
        },
    )
    skips = [
        ln.split("=", 1)[1]
        for ln in out_file.read_text(encoding="utf-8").splitlines()
        if ln.startswith("skip=")
    ]
    assert len(skips) == 1, f"expected exactly one skip= line, got {skips}"
    return proc, skips[0], argv_file.read_text(encoding="utf-8")


@pytest.mark.parametrize(
    "state", ["CHANGES_REQUESTED", "COMMENTED", "APPROVED", "DISMISSED"]
)
def test_a_review_that_landed_while_we_queued_cancels_the_read(
    tmp_path: Path, state: str
) -> None:
    """Any submitted state counts — the budget is one whole-diff read, not one
    of a particular verdict (DISMISSED is spent too, matching decide)."""
    proc, skip, argv = _run(tmp_path, review_states=(state,))
    assert proc.returncode == 0, proc.stderr
    assert skip == "true"
    assert "--paginate" in argv, "a PR can have more reviews than one page holds"


def test_still_unreviewed_runs_the_first_pass(tmp_path: Path) -> None:
    """No review and no in-flight run: the PR still owes its one read — the
    permanently-unreviewed latch decide's trigger 2 exists to break."""
    proc, skip, _ = _run(tmp_path)
    assert proc.returncode == 0, proc.stderr
    assert skip == "false"


def test_a_higher_budget_still_owes_a_read_after_one_landed(tmp_path: Path) -> None:
    """This script must count the same way decide does. Reading "some review
    exists" instead would cancel a read decide had just approved, and the PR
    would go unreviewed with decide and the review job both green."""
    proc, skip, _ = _run(tmp_path, review_states=("COMMENTED",), max_reviews="2")
    assert proc.returncode == 0, proc.stderr
    assert skip == "false"


def test_the_budget_cancels_the_read_once_every_one_is_spent(tmp_path: Path) -> None:
    """The other side of the same count: two reads against a budget of two means
    the reviews that landed while this run queued spent the whole budget."""
    proc, skip, _ = _run(
        tmp_path, review_states=("COMMENTED", "APPROVED"), max_reviews="2"
    )
    assert proc.returncode == 0, proc.stderr
    assert skip == "true"


def test_the_budget_must_be_passed_in(tmp_path: Path) -> None:
    """No default here either: review.yaml's input owns the number, and a
    default in this script could disagree with decide's on the same event."""
    proc = subprocess.run(
        ["bash", str(SCRIPT)],
        capture_output=True,
        text=True,
        # Everything else the script requires, so the budget is the only thing
        # missing and its own refusal is what this asserts.
        env={
            "PATH": "/usr/bin:/bin",
            "REPO": "owner/repo",
            "PR": "42",
            "GITHUB_RUN_ID": str(OWN_RUN_ID),
            "GITHUB_WORKFLOW_REF": "owner/repo/.github/workflows/review.yaml@main",
        },
    )
    assert proc.returncode != 0
    assert "MAX_REVIEWS_PER_PR required" in proc.stderr, proc.stderr


def test_a_leading_zero_budget_is_refused_rather_than_read_as_octal(
    tmp_path: Path,
) -> None:
    """`[[ -ge ]]` evaluates arithmetically, and bash reads `08` as octal with an
    invalid digit: the comparison errors and answers false, so this script would
    review while decide, whose comparison runs the other way, would not. Both
    read the budget through one helper so one refusal covers both."""
    proc = subprocess.run(
        ["bash", str(SCRIPT)],
        capture_output=True,
        text=True,
        env={
            "PATH": "/usr/bin:/bin",
            "REPO": "owner/repo",
            "PR": "42",
            "GITHUB_RUN_ID": str(OWN_RUN_ID),
            "GITHUB_WORKFLOW_REF": "owner/repo/.github/workflows/review.yaml@main",
            "MAX_REVIEWS_PER_PR": "08",
        },
    )
    assert proc.returncode != 0
    assert "no leading zero" in proc.stderr, proc.stderr


# review.yaml names the read job after the PR it reads. A `workflow_run` run
# names no pull request of its own, so that name is how a run is attributed.
READ = "Claude PR review (read) of PR 42"
READ_JOB = {"name": READ, "status": "in_progress"}
POST_JOB = {"name": "Post the PR review", "status": "queued"}
# A read leg that delivered: only after one did is a live post job a read in flight.
READ_DONE = {
    "name": READ,
    "status": "completed",
    "conclusion": "success",
}
READ_FAILED = {
    "name": READ,
    "status": "completed",
    "conclusion": "failure",
}
# The umbrella's other long leg. A run reduced to this alone has already lost
# its review job, so it is not a read anybody is waiting on.
DELTA_JOB = {"name": "Review the PR's merge-resolution deltas", "status": "in_progress"}


@pytest.mark.parametrize("jobs", [[READ_JOB], [READ_DONE, POST_JOB]])
def test_an_in_flight_earlier_run_counts_as_the_review(
    tmp_path: Path, jobs: list
) -> None:
    """The review is read and posted AFTER the earlier run's prepare job
    released the concurrency group, so with no submitted review yet, an earlier
    run whose read or post job is still live IS the read in progress."""
    proc, skip, argv = _run(tmp_path, runs=[{"id": 99}], jobs=jobs)
    assert proc.returncode == 0, proc.stderr
    assert skip == "true"
    assert "actions/workflows/review.yaml/runs" in argv
    assert "status=in_progress" not in argv, (
        "a run whose read job is merely queued reports `queued`, so the "
        "server-side filter would hide the window this check covers"
    )
    assert "actions/runs/99/jobs" in argv, (
        "run granularity is not enough — only a live read or post JOB is the read"
    )


def test_a_read_in_flight_stops_this_one_only_when_it_fills_the_budget(
    tmp_path: Path,
) -> None:
    """One read spent and one generating is two of a budget of three, so a third
    is still owed and THIS event is what buys it. Treating any live read as a
    stop would drop the event and leave that read with nothing to trigger it."""
    proc, skip, _ = _run(
        tmp_path,
        review_states=("COMMENTED",),
        runs=[{"id": 99}],
        jobs=[READ_JOB],
        max_reviews="3",
    )
    assert proc.returncode == 0, proc.stderr
    assert skip == "false"


def test_a_read_in_flight_plus_a_spent_one_fills_a_budget_of_two(
    tmp_path: Path,
) -> None:
    """The other side of the same sum: at a budget of two those same two reads
    are the whole budget, so this run must yield rather than buy a third."""
    _, skip, _ = _run(
        tmp_path,
        review_states=("COMMENTED",),
        runs=[{"id": 99}],
        jobs=[READ_JOB],
        max_reviews="2",
    )
    assert skip == "true"


# What GitHub actually names these jobs once a consumer calls the reviewer as a
# reusable workflow: the calling job's id, then the job's own name.
CALLED_READ_JOB = {
    "name": f"review / {READ}",
    "status": "in_progress",
}
CALLED_POST_JOB = {
    "name": "review / Post the PR review",
    "status": "queued",
}
# A sharded read's leg: GitHub appends the matrix value after the job's name.
CALLED_SHARD_LEG = {
    "name": f"review / {READ} (shard-03.diff)",
    "status": "queued",
}


@pytest.mark.parametrize(
    "jobs", [[CALLED_READ_JOB], [READ_DONE, CALLED_POST_JOB], [CALLED_SHARD_LEG]]
)
def test_a_called_workflows_prefixed_job_still_counts_as_the_review(
    tmp_path: Path, jobs: list
) -> None:
    """Every consumer runs this reviewer through `uses:`, so the runs API reports
    each job under the caller's job id. An anchored prefix match finds no live
    read, this run reviews anyway, and the PR pays for a second whole-diff read
    of the head the earlier run is already reading."""
    _, skip, _ = _run(tmp_path, runs=[{"id": 99}], jobs=jobs)
    assert skip == "true"


def test_a_post_whose_read_failed_is_not_the_read(tmp_path: Path) -> None:
    """A post runs under always(), so it is live after a failed read too, while
    its setup command runs. It carries no findings, and yielding to it would
    leave this head with no whole-diff read."""
    _, skip, _ = _run(
        tmp_path,
        runs=[{"id": 99}],
        jobs=[READ_FAILED, POST_JOB],
    )
    assert skip == "false"


@pytest.mark.parametrize("status", ["queued", "in_progress", "waiting", "pending"])
def test_every_pre_completion_run_status_is_a_candidate(
    tmp_path: Path, status: str
) -> None:
    """The filter is client-side on "not completed", so a run waiting for
    runners counts exactly like one already executing."""
    _, skip, _ = _run(
        tmp_path,
        runs=[{"id": 99, "status": status}],
        jobs=[READ_JOB],
    )
    assert skip == "true"


def test_a_run_with_no_live_read_job_is_not_the_read(tmp_path: Path) -> None:
    """The permanently-unreviewed latch: run 99's read job failed and posted
    nothing, but its merge_delta_review is still going, so the run reports as in
    flight. Yielding to it would leave this head with no whole-diff read."""
    proc, skip, _ = _run(
        tmp_path,
        runs=[{"id": 99}],
        jobs=[DELTA_JOB, {"name": READ, "status": "completed"}],
    )
    assert proc.returncode == 0, proc.stderr
    assert skip == "false"


def test_a_newer_run_is_waiting_on_us_and_does_not_count(tmp_path: Path) -> None:
    """A later push's run is also in flight, with its prepare job queued BEHIND
    ours in the concurrency group. Skipping in its favour deadlocks the read:
    if its own decide resolves to run=false, nobody reviews this head."""
    proc, skip, _ = _run(
        tmp_path,
        runs=[{"id": OWN_RUN_ID + 1}],
        jobs=[READ_JOB],
    )
    assert proc.returncode == 0, proc.stderr
    assert skip == "false"


def test_an_unreadable_jobs_list_still_reviews(tmp_path: Path) -> None:
    """Same fail direction as every other query here: a jobs list we cannot read
    is not evidence of a review in flight."""
    proc, skip, _ = _run(
        tmp_path,
        runs=[{"id": 99}],
        fail_jobs=True,
    )
    assert proc.returncode == 0, proc.stderr
    assert skip == "false"


def test_our_own_run_and_other_prs_runs_do_not_count(tmp_path: Path) -> None:
    """This run always appears in the in-progress listing; counting it (or a
    run reviewing a different PR) would skip every first pass. The decoys are
    OLDER than us, so only their identity — not the age filter — excludes them.
    PR 420 pins the digit boundary: PR 42's name is a prefix of it."""
    proc, skip, _ = _run(
        tmp_path,
        runs=[{"id": OWN_RUN_ID}, {"id": 88}, {"id": 89}, {"id": 90}],
        jobs={
            OWN_RUN_ID: [READ_JOB],
            88: [{"name": "Claude PR review (read) of PR 99", "status": "queued"}],
            89: [{"name": "Claude PR review (read) of PR 420", "status": "queued"}],
            90: [{"name": "Claude PR review (read) of PR ", "status": "queued"}],
        },
    )
    assert proc.returncode == 0, proc.stderr
    assert skip == "false"


@pytest.mark.parametrize("kwargs", [{"fail": True}, {"fail_runs": True}])
def test_an_unreadable_query_still_reviews(tmp_path: Path, kwargs: dict) -> None:
    """Both queries fail toward reviewing — the OPPOSITE of decide's fail-safe:
    the spend is already decided, and an API blip that skipped here would cost a
    possibly review-less PR a read it still owes."""
    proc, skip, _ = _run(tmp_path, **kwargs)
    assert proc.returncode == 0, proc.stderr
    assert skip == "false"
    assert "could not read" in proc.stdout, (
        "the fail-open must be distinguishable from a genuinely unreviewed PR"
    )


# ── The opt-in arms ───────────────────────────────────────────────────────────
#
# The keyword and the label fire whatever the count says, so the budget must not
# answer their re-check: each one asks its own question instead.

HEAD = "a" * 40


@pytest.mark.parametrize(
    ("review_shas", "skip_expected"),
    [((HEAD,), "true"), (("c0ffee",), "false")],
    ids=["a read of this head landed", "only an older head was read"],
)
def test_the_keyword_re_check_asks_whether_this_head_was_read(
    tmp_path: Path, review_shas: tuple[str, ...], skip_expected: str
) -> None:
    """The spent read of an OLDER head is what the keyword buys past, so it
    cannot cancel the read. A read of THIS head that landed while this run
    queued answers the keyword, and a second one would pay twice."""
    proc, skip, _ = _run(
        tmp_path,
        review_states=("COMMENTED",),
        review_shas=review_shas,
        optin="keyword",
        head_sha=HEAD,
    )
    assert proc.returncode == 0, proc.stderr
    assert skip == skip_expected, proc.stdout


@pytest.mark.parametrize(
    ("label_added_at", "skip_expected"),
    [("2023-12-31T00:00:00Z", "true"), ("2024-02-01T00:00:00Z", "false")],
    ids=["a read after the add", "only a read before the add"],
)
def test_the_label_re_check_asks_whether_a_read_followed_the_add(
    tmp_path: Path, label_added_at: str, skip_expected: str
) -> None:
    proc, skip, _ = _run(
        tmp_path,
        review_states=("COMMENTED",),
        optin="label",
        label_added_at=label_added_at,
    )
    assert proc.returncode == 0, proc.stderr
    assert skip == skip_expected, proc.stdout


def test_an_opt_in_yields_to_a_read_already_in_flight(tmp_path: Path) -> None:
    """Two trigger runs on one tagged head both decide the opt-in. The earlier
    one is reading; it answers the opt-in as well as this one would."""
    _, skip, _ = _run(
        tmp_path, runs=[{"id": 99}], jobs=[READ_JOB], optin="keyword", head_sha=HEAD
    )
    assert skip == "true"


def test_an_unknown_opt_in_fails_loud(tmp_path: Path) -> None:
    proc = subprocess.run(
        ["bash", str(SCRIPT)],
        capture_output=True,
        text=True,
        env={
            "PATH": "/usr/bin:/bin",
            "REPO": "owner/repo",
            "PR": "42",
            "GITHUB_RUN_ID": str(OWN_RUN_ID),
            "GITHUB_WORKFLOW_REF": "owner/repo/.github/workflows/review.yaml@main",
            "GITHUB_OUTPUT": str(tmp_path / "out"),
            "MAX_REVIEWS_PER_PR": "1",
            "MAX_DELTA_REVIEWS_PER_PR": "1",
            "OPTIN": "budget",
        },
    )
    assert proc.returncode == 1
    assert "OPTIN must be keyword or label" in proc.stderr, proc.stderr


def _jobs() -> dict:
    return workflow_jobs(WORKFLOW)


def _prepare_job() -> dict:
    return _jobs()["prepare"]


def _post_review_step(steps: list[dict]) -> dict:
    """The step that re-evaluates the caller's merge gate on this head. It runs
    the caller's own `post-review-command`, which is what a consumer points at
    its findings gate."""
    return next(s for s in steps if "POST_REVIEW_COMMAND" in (s.get("env") or {}))


def test_the_recheck_gates_the_read_but_not_the_gate_re_post() -> None:
    """Wiring: skip=true must turn off the expensive read (prepare, and the Node
    setup it needs) while the caller's merge-gate re-post still runs — nothing
    else posts the verdict on this run's head."""
    assert (
        _jobs()["decide"]["outputs"]["recheck"] == "${{ steps.decide.outputs.recheck }}"
    )
    steps = _prepare_job()["steps"]
    recheck = next(s for s in steps if s.get("id") == "recheck")
    assert recheck["if"] == "needs.decide.outputs.recheck == 'true'"
    # Every arm re-checks now, so the opt-in arms must reach it NAMED: without
    # OPTIN the script judges the budget alone and answers skip=true whenever the
    # spent reads fill it, cancelling exactly the two reads that fire whatever
    # the count says.
    assert recheck["env"]["OPTIN"] == "${{ needs.decide.outputs.optin }}"
    assert recheck["env"]["HEAD_SHA"] == "${{ needs.decide.outputs.head_sha }}"
    assert recheck["env"]["LABEL_ADDED_AT"] == "${{ needs.decide.outputs.label_at }}"
    gated = {
        s.get("id") or str(s.get("uses", "")).split("@")[0]
        for s in steps
        if "steps.recheck.outputs.skip != 'true'" in str(s.get("if", ""))
    }
    assert {"prepare", "actions/setup-node"} <= gated, gated
    # A skip reaches the gate job, which re-posts the verdict with no read.
    assert _jobs()["prepare"]["outputs"]["skip"] == "${{ steps.recheck.outputs.skip }}"
    gate_job = _jobs()["gate"]
    assert "needs.prepare.outputs.skip == 'true'" in gate_job["if"]
    gate = _post_review_step(gate_job["steps"])
    assert gate["env"]["EVENT_HEAD_SHA"] == "${{ needs.decide.outputs.head_sha }}", (
        "the fallback verdict must land on THIS run's head, which nothing else re-posts"
    )


def test_the_concurrency_barrier_the_recheck_depends_on_is_intact() -> None:
    """The re-check's submitted-review read is decisive only because prepare
    jobs are serialized per PR and never cancelled mid-run; a read still in the
    earlier run's read or post job, outside this group, is covered by the
    script's in-flight-run detection, which needs actions:read."""
    job = _prepare_job()
    assert (
        job["concurrency"]["group"] == "claude-pr-review-${{ needs.decide.outputs.pr }}"
    )
    assert job["concurrency"]["cancel-in-progress"] is False
    assert job["permissions"]["actions"] == "read"


# ── The accumulated read's own budget ─────────────────────────────────────────
#
# A dispatched read spends `max-delta-reviews-per-pr`, never the first-read
# budget, so this arm counts a different set of reviews against a different
# number. Sharing either would let a delta read cancel a first pass the PR is
# still owed — the permanently-unreviewed latch this script exists to prevent.

COVERED = "1111111111111111111111111111111111111111"


def _delta_body(head: str, read: str) -> str:
    lib = REPO_ROOT / ".github" / "reviewer" / "lib" / "pr-reviews.bash"
    return subprocess.run(
        [
            "bash",
            "-c",
            'set -euo pipefail; source "$1";'
            ' printf "%s " "$WHOLE_DIFF_READ_MARKER";'
            ' coverage_stamp "$2" ba5eba5e 0e0e0e0e "$3" whole',
            "_",
            str(lib),
            head,
            read,
        ],
        capture_output=True,
        text=True,
        check=True,
    ).stdout.replace("\n", " ")


def _run_bodies(
    tmp_path: Path, bodies: tuple[str, ...], **kwargs
) -> tuple[subprocess.CompletedProcess, str, str]:
    """`_run` drives review STATES; these cases need specific review BODIES,
    which is where the coverage stamp lives."""
    nodes = "".join(
        "printf '"
        + json.dumps(
            {
                "state": "COMMENTED",
                "body": body,
                "submittedAt": f"2024-01-{n + 1:02d}T00:00:00Z",
                "reviewId": str(n + 1),
                "reviewedSha": COVERED,
            }
        ).replace("'", "'\\''")
        + "\\n' ; "
        for n, body in enumerate(bodies)
    )
    gh = tmp_path / "gh"
    gh.write_text(
        "#!/usr/bin/env bash\n"
        'printf "%s\\n" "$*" >>"$GH_ARGV_FILE"\n'
        'case "$*" in\n'
        f"*graphql*) {nodes} ;;\n"
        '*/jobs*) cat "$JOBS_JSON_FILE" ;;\n'
        '*actions/workflows*) cat "$RUNS_JSON_FILE" ;;\n'
        "*) ;;\nesac\n",
        encoding="utf-8",
    )
    gh.chmod(0o755)
    (tmp_path / "runs.json").write_text(
        json.dumps({"workflow_runs": []}), encoding="utf-8"
    )
    (tmp_path / "jobs.json").write_text(json.dumps({"jobs": []}), encoding="utf-8")
    out_file = tmp_path / "github_output"
    out_file.write_text("", encoding="utf-8")
    proc = subprocess.run(
        ["bash", str(SCRIPT)],
        capture_output=True,
        text=True,
        env={
            "PATH": f"{tmp_path}:/usr/bin:/bin",
            "GITHUB_OUTPUT": str(out_file),
            "GH_ARGV_FILE": str(tmp_path / "gh_argv"),
            "RUNS_JSON_FILE": str(tmp_path / "runs.json"),
            "JOBS_JSON_FILE": str(tmp_path / "jobs.json"),
            "GH_TOKEN": "fake",
            "REPO": "owner/repo",
            "PR": "42",
            "GITHUB_RUN_ID": str(OWN_RUN_ID),
            "GITHUB_WORKFLOW_REF": "owner/repo/.github/workflows/review.yaml@main",
            "RETRY_BASE_DELAY": "0",
            "MAX_REVIEWS_PER_PR": "1",
            "MAX_DELTA_REVIEWS_PER_PR": "1",
            **kwargs,
        },
    )
    assert proc.returncode == 0, proc.stderr
    skips = [
        ln.split("=", 1)[1]
        for ln in out_file.read_text(encoding="utf-8").splitlines()
        if ln.startswith("skip=")
    ]
    assert len(skips) == 1, skips
    return proc, skips[0], (tmp_path / "gh_argv").read_text(encoding="utf-8")


def test_a_spent_first_read_does_not_cancel_the_accumulated_one(
    tmp_path: Path,
) -> None:
    """The separation, from this side: the PR has spent its one whole-diff read,
    and the dispatched accumulated read still runs."""
    _, skip, _ = _run_bodies(
        tmp_path, (_delta_body(COVERED, "first"),), READ_KIND="delta"
    )
    assert skip == "false"


def test_a_spent_accumulated_read_cancels_the_next_one(tmp_path: Path) -> None:
    """The pair, over reviews differing only in which budget they stamped."""
    _, skip, _ = _run_bodies(
        tmp_path,
        (_delta_body(COVERED, "first"), _delta_body(COVERED, "delta")),
        READ_KIND="delta",
    )
    assert skip == "true"


def test_a_spent_accumulated_read_does_not_cancel_a_first_pass(
    tmp_path: Path,
) -> None:
    """The other direction, and the costly one: a PR that has only ever had an
    accumulated read is still owed its first whole-diff pass."""
    _, skip, _ = _run_bodies(tmp_path, (_delta_body(COVERED, "delta"),))
    assert skip == "false"
