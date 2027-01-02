"""Behavioral tests for .github/reviewer/lib/pr-reviews.bash, the shared PR
review read: the GraphQL document, the reviewer filter, and the
latest-by-submittedAt fold.

The real helpers and the real `gh` walk a localhost GitHub (FakePRReviews) that
serves ONE review per page, oldest first, because the read's correctness is a
PAGINATION property. The server refuses a query that binds no cursor, so a
`REVIEWS_QUERY` without `$endCursor` reds every test here.
"""

# covers: .github/reviewer/lib/pr-reviews.bash

import json
import subprocess

import pytest

from tests._fake_github import FakePRReviews
from tests._helpers import REPO_ROOT

LIB = REPO_ROOT / ".github" / "reviewer" / "lib" / "pr-reviews.bash"

# The bot the reviewer posts as. GraphQL returns an app bot's login WITHOUT the
# REST `[bot]` suffix, which is why the server's nodes carry the bare form.
REVIEWER = "github-actions"

# The body-less COMMENTED review GitHub wraps around a standalone review comment.
SYNTHESIZED = {"state": "COMMENTED", "body": ""}


@pytest.fixture
def github(tmp_path):
    with FakePRReviews(tmp_path) as server:
        yield server


def _call(
    server: FakePRReviews, snippet: str, **env: str
) -> subprocess.CompletedProcess:
    """Run one read against this server. The snippet gets the owner, name and PR
    number as "$2", "$3" and "$4"; `env` adds variables the library reads."""
    owner, name = server.repo.split("/")
    return subprocess.run(
        [
            "bash",
            "-c",
            f'set -euo pipefail; source "$1"; {snippet}',
            "_",
            str(LIB),
            owner,
            name,
            str(server.pr),
        ],
        capture_output=True,
        text=True,
        check=False,
        env={
            **server.env,
            "REVIEWER_LOGIN_BARE": REVIEWER,
            # Only the delay is tuned, so the real retry ladder still runs out.
            "RETRY_BASE_DELAY": "0",
            **env,
        },
    )


def _ndjson(server: FakePRReviews) -> list[dict]:
    proc = _call(server, 'reviewer_reviews_ndjson "$2" "$3" "$4"')
    assert proc.returncode == 0, proc.stderr
    return [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]


def _latest(server: FakePRReviews, **env: str) -> str:
    """The budget-spending reads, folded to the newest one."""
    proc = _call(
        server, 'real_reviewer_reviews "$2" "$3" "$4" | latest_of_reviews', **env
    )
    assert proc.returncode == 0, proc.stderr
    return proc.stdout.strip()


def _spent(server: FakePRReviews, **env: str) -> int:
    """The count decide-pr-review-trigger.sh compares to `max-reviews-per-pr`."""
    proc = _call(server, 'real_reviewer_reviews "$2" "$3" "$4" | jq -rs length', **env)
    assert proc.returncode == 0, proc.stderr
    return int(proc.stdout.strip())


def test_the_read_walks_every_page_of_the_shared_query(github):
    """The only qualifying review sits on page three, so a read that stopped at page
    one would report an unreviewed PR."""
    github.add_review(**SYNTHESIZED, submitted_at="2026-07-01T00:00:00Z")
    github.add_review(login="a-human", submitted_at="2026-07-02T00:00:00Z")
    github.add_review(body="the real one", submitted_at="2026-07-03T00:00:00Z")
    assert [r["body"] for r in _ndjson(github)] == ["the real one"]
    assert github.paths("POST").count("/api/graphql") == 3, github.requests


def test_the_fold_picks_the_latest_by_submitted_at_across_pages(github):
    """gh emits the pages in order, oldest first. The submittedAt order here is
    deliberately not the page order, so a fold by array order fails."""
    github.add_review(body=_read("oldest"), submitted_at="2026-07-01T00:00:00Z")
    github.add_review(body=_read("newest"), submitted_at="2026-07-09T00:00:00Z")
    github.add_review(body=_read("middle"), submitted_at="2026-07-05T00:00:00Z")
    assert json.loads(_latest(github))["body"].startswith("newest")


def test_a_body_less_review_comment_is_not_a_review(github):
    """Counting GitHub's body-less wrapper would satisfy a reviewed-at-all condition
    vacuously."""
    github.add_review(**SYNTHESIZED)
    assert _ndjson(github) == []
    assert _latest(github) == ""


def test_another_actors_review_is_not_the_reviewers(github):
    github.add_review(login="a-human")
    assert _ndjson(github) == []


@pytest.mark.parametrize("state", ["COMMENTED", "APPROVED", "CHANGES_REQUESTED"])
def test_every_verdict_the_reviewer_posts_is_read(github, state):
    """Which states matter is each caller's question, so the read drops none."""
    github.add_review(state=state)
    assert [r["state"] for r in _ndjson(github)] == [state]


def test_a_dismissed_review_is_still_a_spent_read(github):
    """A dismissed review still proves the whole-diff read was spent."""
    github.add_review(state="DISMISSED")
    assert [r["state"] for r in _ndjson(github)] == ["DISMISSED"]


def test_the_count_grows_with_every_real_review(github):
    """`max-reviews-per-pr` above 1 needs a count that rises per review."""
    github.add_review(body=_read("one"), submitted_at="2026-07-01T00:00:00Z")
    github.add_review(body=_read("two"), submitted_at="2026-07-02T00:00:00Z")
    github.add_review(**SYNTHESIZED, submitted_at="2026-07-03T00:00:00Z")
    assert _spent(github) == 2


def test_the_review_id_survives_as_a_string(github):
    """Review database ids exceed Int32, which GraphQL's Int-typed databaseId errors
    on, so the query reads fullDatabaseId."""
    github.add_review()
    assert _ndjson(github)[0]["reviewId"] == "4802416227"


def test_the_read_never_touches_the_rest_reviews_endpoint(github):
    """The server also answers REST, so only the recorded path shows a switch."""
    github.add_review()
    _ndjson(github)
    assert not [p for p in github.paths("GET") if "/reviews" in p], github.requests


def test_a_failed_read_is_non_zero_once_the_ladder_is_exhausted(github):
    """An empty answer on an outage would report a reviewed PR as unreviewed."""
    github.add_review()
    github.fail_reads = True
    assert _call(github, 'reviewer_reviews_ndjson "$2" "$3" "$4"').returncode != 0


# Markers come from the library, which the producers share, so a rename reds here.
def _lib_marker(name: str) -> str:
    proc = subprocess.run(
        ["bash", "-c", f'source "$1"; printf %s "${name}"', "_", str(LIB)],
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode == 0, proc.stderr
    assert proc.stdout, f"the library must define {name}"
    return proc.stdout


def _marker() -> str:
    return _lib_marker("AUTO_APPROVAL_MARKER")


def _read(body: str) -> str:
    """A review body stamped as a whole-diff read, as post-pr-review.sh stamps it."""
    return f"{body}\n\n{_lib_marker('WHOLE_DIFF_READ_MARKER')}"


def test_the_stand_in_approval_does_not_spend_the_one_read(github):
    """The auto-approve job posts its APPROVE under the reviewer's own login with a
    non-empty body. Counted as a read, it would latch the PR permanently unread."""
    github.add_review(
        state="APPROVED",
        body=f"{_marker()}\nAutomated approval: this PR type isn't Claude-reviewed.",
        submitted_at="2026-07-01T00:00:00Z",
    )
    assert _latest(github) == "", "a review nobody read does not spend the read"


def test_the_gate_s_read_still_counts_the_stand_in_approval(github):
    """`reviewer_reviews_ndjson` answers whether a review EXISTS, and the stand-in
    approval is one. Without it the skipped PR strands on a red check."""
    body = f"{_marker()}\nAutomated approval: this PR type isn't Claude-reviewed."
    github.add_review(state="APPROVED", body=body, submitted_at="2026-07-01T00:00:00Z")
    assert [r["state"] for r in _ndjson(github)] == ["APPROVED"]


def test_a_real_review_after_a_stand_in_approval_still_spends_the_read(github):
    """Dropping the stand-in must not drop a real review after it, or such a PR gets
    an unlimited review budget."""
    github.add_review(
        state="APPROVED",
        body=f"{_marker()}\nAutomated approval.",
        submitted_at="2026-07-01T00:00:00Z",
    )
    github.add_review(
        state="COMMENTED",
        body=_read("the real read"),
        submitted_at="2026-07-02T00:00:00Z",
    )
    assert json.loads(_latest(github))["body"].startswith("the real read")


def test_an_unmarked_bot_review_spends_no_read(github):
    """The filter SELECTS the read marker IN. A consumer posts other reviews under
    the same identity, such as an approval once the hold clears, and those carry no
    marker to exclude."""
    github.add_review(
        state="APPROVED",
        body="Automated approval: the reviewer's hold is clear.",
        submitted_at="2026-07-01T00:00:00Z",
    )
    assert _spent(github) == 0
    assert _latest(github) == ""


def test_an_older_reviewer_s_too_large_notice_spends_no_read(github):
    """This notice read nothing, so the next push still buys the read."""
    github.add_review(
        state="COMMENTED",
        body="too large\n<!-- oversized-review -->",
        submitted_at="2026-07-01T00:00:00Z",
    )
    assert _spent(github) == 0


def test_a_review_older_than_the_caller_s_cutover_spends_a_read(github):
    """Reviews from before the stamp carry no marker, so on the stamp alone the next
    push would buy a second whole-diff read. READS_MARKED_FROM is the caller's
    cutover moment."""
    github.add_review(
        state="COMMENTED",
        body="## Review\n\nfindings from the reviewer that stamped nothing",
        submitted_at="2026-07-01T00:00:00Z",
    )
    assert _spent(github, READS_MARKED_FROM="2026-09-10T00:00:00Z") == 1
    assert _spent(github) == 0, "the term is the caller's to set, never a default"


def test_a_review_after_the_cutover_still_needs_its_stamp(github):
    """Past the cutover the stamp decides again."""
    github.add_review(
        state="APPROVED",
        body=f"{_marker()}\nAutomated approval.",
        submitted_at="2026-09-11T00:00:00Z",
    )
    assert _spent(github, READS_MARKED_FROM="2026-09-10T00:00:00Z") == 0


def test_a_pre_cutover_stand_in_approval_still_spends_no_read(github):
    """The cutover counts unstamped reviews as reads, but the stand-in approval is
    known NOT to be one. Counted, it would latch a skipped PR unread."""
    github.add_review(
        state="APPROVED",
        body=f"{_marker()}\nAutomated approval: this PR type isn't Claude-reviewed.",
        submitted_at="2026-07-01T00:00:00Z",
    )
    assert _spent(github, READS_MARKED_FROM="2026-09-10T00:00:00Z") == 0
    assert _latest(github, READS_MARKED_FROM="2026-09-10T00:00:00Z") == ""


@pytest.mark.parametrize(
    "value", ["yesterday", "09/10/2026", "26-09-10", "2026-09-10T00:00:00+02:00"]
)
def test_a_cutover_that_is_not_an_rfc3339_utc_timestamp_is_refused(github, value):
    """The compare is lexicographic, so only UTC with no fraction orders correctly.
    A value that sorts high marks every review read; one that sorts low does
    nothing."""
    proc = _call(
        github,
        'require_reads_marked_from; real_reviewer_reviews "$2" "$3" "$4"',
        READS_MARKED_FROM=value,
    )
    assert proc.returncode != 0, proc.stdout
    assert value in proc.stderr


def test_an_empty_cutover_passes_the_check_it_opts_out_of(github):
    proc = _call(github, "require_reads_marked_from", READS_MARKED_FROM="")
    assert proc.returncode == 0, proc.stderr


# ── The coverage stamp ────────────────────────────────────────────────────────
#
# Every posted review records WHICH head it read. These tests drive the producer
# post-pr-review.sh calls and the readers its consumers call.

HEAD_A = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
HEAD_B = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
BASE = "cccccccccccccccccccccccccccccccccccccccc"
REVIEWER_SHA = "dddddddddddddddddddddddddddddddddddddddd"


def _stamp(head: str, *, read: str = "first", scope: str = "whole") -> str:
    """The stamp line, from the library function post-pr-review.sh calls."""
    proc = subprocess.run(
        [
            "bash",
            "-c",
            'set -euo pipefail; source "$1"; coverage_stamp "$2" "$3" "$4" "$5" "$6"',
            "_",
            str(LIB),
            head,
            BASE,
            REVIEWER_SHA,
            read,
            scope,
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode == 0, proc.stderr
    return proc.stdout.strip()


def _stamped(head: str, *, read: str = "first", scope: str = "whole") -> str:
    """A review body as the poster leaves it: the read marker, then the stamp."""
    return f"{_read('findings')}\n{_stamp(head, read=read, scope=scope)}"


def _coverage(server: FakePRReviews, **env: str) -> dict:
    proc = _call(
        server, 'reviewer_reviews_ndjson "$2" "$3" "$4" | coverage_of_reviews', **env
    )
    assert proc.returncode == 0, proc.stderr
    return json.loads(proc.stdout) if proc.stdout.strip() else {}


def _deltas(server: FakePRReviews, **env: str) -> int:
    proc = _call(
        server, 'reviewer_reviews_ndjson "$2" "$3" "$4" | delta_reviews_count', **env
    )
    assert proc.returncode == 0, proc.stderr
    return int(proc.stdout.strip())


def test_a_stamped_review_names_the_head_base_and_reviewer_it_read(github):
    """What the poster writes is what every reader gets back."""
    github.add_review(body=_stamped(HEAD_A))
    assert _coverage(github) == {
        "head": HEAD_A,
        "base": BASE,
        "reviewer": REVIEWER_SHA,
        "read": "first",
        "scope": "whole",
        "submittedAt": "2026-07-01T00:00:00Z",
    }


def test_the_newest_stamp_wins_across_pages(github):
    """The newest stamp arrives LAST. A fold by array order would report an older
    head, and the gate would green pushes nobody read."""
    github.add_review(body=_stamped(HEAD_A), submitted_at="2026-07-01T00:00:00Z")
    github.add_review(login="a-human", submitted_at="2026-07-02T00:00:00Z")
    github.add_review(
        body=_stamped(HEAD_B, read="delta", scope=f"since:{HEAD_A}"),
        submitted_at="2026-07-03T00:00:00Z",
    )
    coverage = _coverage(github)
    assert coverage["head"] == HEAD_B
    assert coverage["read"] == "delta"
    assert coverage["scope"] == f"since:{HEAD_A}"


def test_an_unstamped_read_still_reports_the_commit_it_reviewed(github):
    """A review without the stamp still has the commit GitHub recorded. Ignoring it
    would hand the PR a fresh accumulated read."""
    github.add_review(body=_read("pre-stamp"))
    coverage = _coverage(github)
    assert coverage["read"] == "first"
    assert coverage["head"], coverage


def test_an_accumulated_read_does_not_spend_the_first_read_budget(github):
    """A delta-stamped review is invisible to the `max-reviews-per-pr` count, so it
    can never starve a PR of its first pass."""
    github.add_review(body=_stamped(HEAD_A))
    github.add_review(
        body=_stamped(HEAD_B, read="delta", scope=f"since:{HEAD_A}"),
        submitted_at="2026-07-02T00:00:00Z",
    )
    assert _spent(github) == 1
    assert _deltas(github) == 1


def test_the_trusted_stamp_appended_last_wins_over_an_echoed_one(github):
    """The poster appends its stamp AFTER the model's text, which comes from an
    untrusted diff. A stamp echoed earlier in the body must not be read, raw or
    defused: it could hide the first read and claim a head nobody read."""
    echoed = _stamp(HEAD_B, read="delta", scope=f"since:{HEAD_A}")
    defused = echoed.replace("<!--", "&lt;!--")
    github.add_review(body=f"{echoed}\n{defused}\n{_stamped(HEAD_A)}")
    coverage = _coverage(github)
    assert (coverage["head"], coverage["read"]) == (HEAD_A, "first")
    assert _spent(github) == 1
    assert _deltas(github) == 0


def test_a_pr_with_no_review_at_all_reports_no_coverage(github):
    """Empty, not a zero-valued record: a record with an empty head would read as
    coverage."""
    assert _coverage(github) == {}
    assert _deltas(github) == 0


def _abandoned(server: FakePRReviews, **env: str) -> str:
    proc = _call(
        server, 'reviewer_reviews_ndjson "$2" "$3" "$4" | delta_read_abandoned', **env
    )
    assert proc.returncode == 0, proc.stderr
    return proc.stdout.strip()


def test_a_give_up_notice_leaves_the_covered_head_and_its_time_alone(github):
    """The notice read nothing, and the dispatcher counts failed runs from the newest
    coverage's submittedAt. Folded in, each notice would forgive the failures that
    produced it and re-arm the retries."""
    github.add_review(body=_stamped(HEAD_A), submitted_at="2026-07-01T00:00:00Z")
    github.add_review(
        body=f"the read was abandoned\n{_stamp(HEAD_A, read='delta', scope='failed')}",
        submitted_at="2026-07-03T00:00:00Z",
    )
    coverage = _coverage(github)
    assert coverage["submittedAt"] == "2026-07-01T00:00:00Z"
    assert coverage["scope"] == "whole"


def test_a_real_delta_read_after_a_give_up_notice_still_wins(github):
    """Dropping the notice must not drop a later real read with it."""
    github.add_review(body=_stamped(HEAD_A), submitted_at="2026-07-01T00:00:00Z")
    github.add_review(
        body=f"abandoned\n{_stamp(HEAD_A, read='delta', scope='failed')}",
        submitted_at="2026-07-02T00:00:00Z",
    )
    github.add_review(
        body=_stamped(HEAD_B, read="delta", scope=f"since:{HEAD_A}"),
        submitted_at="2026-07-03T00:00:00Z",
    )
    assert _coverage(github)["head"] == HEAD_B


def test_the_abandoned_read_is_terminal_whatever_the_budget(github):
    """The gate asks this instead of the spent count. A notice counts as ONE read, so
    a budget above 1 would wait for a read the dispatcher refuses to repeat."""
    assert _abandoned(github) == "false"
    github.add_review(body=_stamped(HEAD_A), submitted_at="2026-07-01T00:00:00Z")
    assert _abandoned(github) == "false"
    github.add_review(
        body=f"abandoned\n{_stamp(HEAD_A, read='delta', scope='failed')}",
        submitted_at="2026-07-02T00:00:00Z",
    )
    assert _abandoned(github) == "true"
