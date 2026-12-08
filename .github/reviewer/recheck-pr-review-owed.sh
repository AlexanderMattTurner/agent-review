#!/usr/bin/env bash
# kcov-exclude: a GitHub Actions step body with a behavioral suite: the suite runs the real
#   script as `bash <script>` against stubbed CLIs on PATH, so the branches are asserted but
#   no run is ever traced.
# Re-ask, from inside the prepare job's per-PR concurrency group, whether this PR
# still owes the read decide asked for; emits skip=true/false to GITHUB_OUTPUT.
# READ_KIND picks which budget answers: `first` counts whole-diff reads against
# `max-reviews-per-pr`, `delta` counts accumulated reads against
# `max-delta-reviews-per-pr`. The two never share a budget, so a delta read that
# lost this race cannot cancel the first read a PR is still owed.
# The group serializes prepare JOBS only, and the read and post jobs run after
# prepare releases it — so a submitted-reviews read alone still races them, and
# an earlier run of this workflow with a live read or post job on this PR also
# counts as a read being spent — that job, not
# the umbrella run around it. Fails toward REVIEWING: an exhausted query emits
# skip=false — losing a read the PR still owes is worse than one duplicate.
#
# OPTIN names decide's opt-in arm, and then the budget does NOT answer: the
# `[opus-review]` keyword and the review label fire whatever the count says. The
# re-check asks that arm's own question instead — `keyword`: has a review read
# HEAD_SHA; `label`: was a read submitted after LABEL_ADDED_AT — and yields to any
# read of this PR still in flight.
#
# Env: GH_TOKEN, REPO, PR, GITHUB_RUN_ID, GITHUB_WORKFLOW_REF,
#      MAX_REVIEWS_PER_PR, MAX_DELTA_REVIEWS_PER_PR; READS_MARKED_FROM, READ_KIND
#      (default `first`), OPTIN, HEAD_SHA and LABEL_ADDED_AT are optional.
set -euo pipefail

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.github/reviewer/lib/pr-reviews.bash
source "$_SCRIPT_DIR/lib/pr-reviews.bash"
REPO="${REPO:?REPO (owner/name) required}"
PR="${PR:?PR (number) required}"
[[ "$PR" =~ ^[1-9][0-9]*$ ]] || {
  echo "PR must be a pull request number, not '$PR'" >&2
  exit 1
}
RUN_ID="${GITHUB_RUN_ID:?GITHUB_RUN_ID required}"
# owner/repo/.github/workflows/<file>@ref -> <file>, scoping the runs query to
# this workflow alone.
WORKFLOW_FILE="${GITHUB_WORKFLOW_REF:?GITHUB_WORKFLOW_REF required}"
WORKFLOW_FILE="${WORKFLOW_FILE%%@*}"
WORKFLOW_FILE="${WORKFLOW_FILE##*/}"
# GraphQL omits the REST `[bot]` suffix; the shared read's jq reads this from env.
export REVIEWER_LOGIN_BARE="github-actions"
# The same budget decide-pr-review-trigger.sh reads, through the same helper, so
# the two cannot disagree about whether this PR still owes a read.
require_review_budget
require_delta_review_budget
# The cutover date the count is read against; empty means the stamp alone decides.
require_reads_marked_from
READ_KIND="${READ_KIND:-first}"
OPTIN="${OPTIN:-}"
if [[ -n "$OPTIN" ]]; then
  # Any read of this PR still in flight answers the opt-in as well as this run
  # would, so one of them fills it.
  BUDGET=1
  KIND="opt-in ($OPTIN)"
elif [[ "$READ_KIND" == "delta" ]]; then
  BUDGET="$MAX_DELTA_REVIEWS_PER_PR"
  KIND="accumulated"
else
  BUDGET="$MAX_REVIEWS_PER_PR"
  KIND="whole-diff"
fi

emit() {
  # $1 skip, $2 reason
  echo "skip=$1" >>"$GITHUB_OUTPUT"
  echo "recheck: skip=$1 ($2)"
}

reviews_rc=0
count=0
spent=""
if [[ -n "$OPTIN" ]]; then
  case "$OPTIN" in
  keyword)
    answered="$(reviewer_reviews_ndjson "${REPO%%/*}" "${REPO##*/}" "$PR" 2>/dev/null |
      reviews_cover_head "${HEAD_SHA:?HEAD_SHA required for the keyword opt-in}")" || reviews_rc=$?
    ;;
  label)
    answered="$(real_reviewer_reviews "${REPO%%/*}" "${REPO##*/}" "$PR" 2>/dev/null |
      reviews_since "${LABEL_ADDED_AT:?LABEL_ADDED_AT required for the label opt-in}")" || reviews_rc=$?
    ;;
  *)
    echo "OPTIN must be keyword or label, not '$OPTIN'" >&2
    exit 1
    ;;
  esac
  if [[ "$reviews_rc" -eq 0 && "$answered" == "true" ]]; then
    emit true "a read that landed while this run queued already answers the $OPTIN opt-in on $REPO#$PR"
    exit 0
  fi
elif [[ "$READ_KIND" == "delta" ]]; then
  # The accumulated reads are the ones `real_reviewer_reviews` filters OUT, so the
  # delta arm counts them off the unfiltered walk through their own stamp.
  spent="$(reviewer_reviews_ndjson "${REPO%%/*}" "${REPO##*/}" "$PR" 2>/dev/null)" || reviews_rc=$?
  [[ "$reviews_rc" -ne 0 ]] || count="$(delta_reviews_count <<<"$spent")" || reviews_rc=$?
else
  spent="$(real_reviewer_reviews "${REPO%%/*}" "${REPO##*/}" "$PR" 2>/dev/null)" || reviews_rc=$?
  # Folded into the same status capture, for the reason decide's own read gives: a
  # jq failure leaves the count as unknown as a failed walk does.
  [[ "$reviews_rc" -ne 0 ]] || count="$(jq -rs 'length' <<<"$spent")" || reviews_rc=$?
fi
if [[ "$reviews_rc" -ne 0 ]]; then
  emit false "could not read $REPO#$PR reviews (exhausted the retry ladder, rc=$reviews_rc) — reviewing rather than risking a read the PR still owes"
  exit 0
fi
if [[ "$count" -ge "$BUDGET" ]]; then
  emit true "$REPO#$PR has spent all $BUDGET $KIND read(s) — this run buys none"
  exit 0
fi

# The earlier run's prepare job released the group while its read and post
# jobs are still generating the review, so no submitted review
# exists yet. Those jobs are what this run must yield to. A `workflow_run` run
# names no pull request at the run level, so `_review_live` attributes a run to
# this PR by its read job, whose name carries the PR number decide resolved.
#
# Candidates are filtered client-side on "not completed" rather than with the
# API's status=in_progress: a run whose read job still waits for a runner reports
# `queued`. Only runs OLDER than this one count — a newer run is waiting on us.
#
# A dispatched accumulated read is narrowed first by the caller's `run-name`, the
# same handle dispatch-delta-review.sh bounds its retries with. An opt-in yields to
# a read of either kind.
runs_rc=0
if [[ "$READ_KIND" == "delta" && -z "$OPTIN" ]]; then
  runs_event="event=workflow_dispatch&"
  # shellcheck disable=SC2016 # a jq program, expanded by jq's own --arg, not bash
  runs_filter='select((.display_title // "") | endswith($match))'
elif [[ -n "$OPTIN" ]]; then
  runs_event=""
  runs_filter='.'
else
  runs_event="event=workflow_run&"
  runs_filter='.'
fi
candidates="$(
  retry_stdout gh api \
    "repos/$REPO/actions/workflows/$WORKFLOW_FILE/runs?${runs_event}per_page=100" 2>/dev/null |
    jq -r --argjson run_id "$RUN_ID" --arg match "${RUN_NAME_MATCH:-PR $PR}" \
      ".workflow_runs[]
        | select(.status != \"completed\")
        | select(.id < \$run_id)
        | ${runs_filter}
        | .id"
)" || runs_rc=$?
if [[ "$runs_rc" -ne 0 ]]; then
  emit false "could not read $REPO in-flight runs (exhausted the retry ladder, rc=$runs_rc) — reviewing rather than risking a read the PR still owes"
  exit 0
fi

# A run is the read in flight while any of its read legs is live, or while its
# post job is live AFTER a leg delivered. Most of what keeps a run in flight is
# not a review anybody waits on — an older run still in `decide`, or a post whose
# read failed — and counting one would emit skip=true and leave this head with no
# whole-diff read at all, the permanently-unreviewed latch this script exists to
# prevent.
# INVARIANT: matched unanchored at the start, never a prefix. A reusable workflow's
# jobs are named "<caller job> / <job name>" in the runs API, and each read leg
# adds its matrix value after the name, so an anchored match finds no live read,
# this run reviews anyway, and the PR buys a second paid read. The PR number must
# END at a non-digit, so PR 4 is not PR 42.
_review_live() {
  local jobs_rc=0 live
  live="$(
    retry_stdout gh api "repos/$REPO/actions/runs/$1/jobs?per_page=100" 2>/dev/null |
      jq --arg pr "$PR" '[.jobs[]] as $jobs
          | ($jobs | map(select(.name | test("Claude PR review \\(read\\) of PR " + $pr + "($|[^0-9])")))) as $read
          | if ($read | any(.status != "completed"))
              or (($read | any(.conclusion == "success"))
                  and ($jobs | any((.name | endswith("Post the PR review")) and .status != "completed")))
            then 1 else 0 end'
  )" || jobs_rc=$?
  # A jobs list we could not read is not evidence of a review in flight, so it
  # falls through to reviewing — the direction every other failure here takes.
  [[ "$jobs_rc" -eq 0 ]] && [[ "$live" -gt 0 ]]
}

inflight=0
while IFS= read -r run; do
  [[ -n "$run" ]] || continue # the herestring feeds one empty line when there are no candidates
  if _review_live "$run"; then inflight=$((inflight + 1)); fi
done <<<"$candidates"

# A read in flight only cancels this one once it fills the budget. Counting it as
# a stop whatever the budget says would drop this event at a budget of 3 with one
# read spent and one generating, leaving the third owed and no event to buy it.
if [[ $((count + inflight)) -ge "$BUDGET" ]]; then
  emit true "an earlier run of this workflow is still reviewing $REPO#$PR ($inflight with a live read or post job) — those fill the $BUDGET $KIND read(s) this PR may spend"
else
  emit false "$REPO#$PR has spent $count of $BUDGET $KIND read(s), with $inflight in flight — running this one"
fi
