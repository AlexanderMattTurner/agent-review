#!/usr/bin/env bash
# kcov-exclude: a behavioral suite runs it as `bash <script>`, so no run is traced.
# Re-ask, from inside the prepare job's per-PR concurrency group, whether this PR
# still owes the read decide asked for; emits skip=true/false to GITHUB_OUTPUT.
# READ_KIND picks the budget: `first` (max-reviews-per-pr) or `delta`
# (max-delta-reviews-per-pr). The concurrency group serializes prepare JOBS only: read and post
# run after prepare releases it, so a submitted-reviews read alone still races them. An earlier run with a live read or post job on this
# PR also counts as a read being spent. Fails toward REVIEWING: an exhausted query
# emits skip=false.
#
# CALLER CONTRACT — review.yaml runs this ONLY on decide's budget arm. This script
# judges the BUDGET alone, so on the `[opus-review]` or label arm it would cancel
# the very reads meant to fire whatever the count says.
#
# Env: GH_TOKEN, REPO, PR, GITHUB_RUN_ID, GITHUB_WORKFLOW_REF,
#      MAX_REVIEWS_PER_PR, MAX_DELTA_REVIEWS_PER_PR; READS_MARKED_FROM and
#      READ_KIND (default `first`) are optional.
set -euo pipefail

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.github/reviewer/lib/pr-reviews.bash
source "$_SCRIPT_DIR/lib/pr-reviews.bash"
REPO="${REPO:?REPO (owner/name) required}"
PR="${PR:?PR (number) required}"
RUN_ID="${GITHUB_RUN_ID:?GITHUB_RUN_ID required}"
# owner/repo/.github/workflows/<file>@ref -> <file>
WORKFLOW_FILE="${GITHUB_WORKFLOW_REF:?GITHUB_WORKFLOW_REF required}"
WORKFLOW_FILE="${WORKFLOW_FILE%%@*}"
WORKFLOW_FILE="${WORKFLOW_FILE##*/}"
# GraphQL omits the REST `[bot]` suffix; the shared read's jq reads this from env.
export REVIEWER_LOGIN_BARE="github-actions"
require_review_budget
require_delta_review_budget
require_reads_marked_from
READ_KIND="${READ_KIND:-first}"
if [[ "$READ_KIND" == "delta" ]]; then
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
if [[ "$READ_KIND" == "delta" ]]; then
  # The accumulated reads are the ones `real_reviewer_reviews` filters OUT, so the
  # delta arm counts them off the unfiltered walk through their own stamp.
  spent="$(reviewer_reviews_ndjson "${REPO%%/*}" "${REPO##*/}" "$PR" 2>/dev/null)" || reviews_rc=$?
  [[ "$reviews_rc" -ne 0 ]] || count="$(delta_reviews_count <<<"$spent")" || reviews_rc=$?
else
  spent="$(real_reviewer_reviews "${REPO%%/*}" "${REPO##*/}" "$PR" 2>/dev/null)" || reviews_rc=$?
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

# Older runs of this workflow whose read and post jobs may still be generating a
# review. Only runs OLDER than this one count: a newer run is waiting on this one. "Not
# completed" includes `queued`. A dispatched delta read has no
# `pull_requests` entry, so that arm attributes runs by the caller's `run-name`.
runs_rc=0
if [[ "$READ_KIND" == "delta" ]]; then
  runs_event="workflow_dispatch"
  # shellcheck disable=SC2016 # a jq program, expanded by jq's own --arg, not bash
  runs_filter='select((.display_title // "") | endswith($match))'
else
  runs_event="pull_request_target"
  # shellcheck disable=SC2016 # a jq program, expanded by jq's own --argjson
  runs_filter='select(any(.pull_requests[]?.number; . == $pr))'
fi
candidates="$(
  retry_stdout gh api \
    "repos/$REPO/actions/workflows/$WORKFLOW_FILE/runs?event=${runs_event}&per_page=100" 2>/dev/null |
    jq -r --argjson run_id "$RUN_ID" --argjson pr "$PR" --arg match "${RUN_NAME_MATCH:-PR $PR}" \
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
# post job is live AFTER a leg delivered; anything else counted would latch the
# head unreviewed. INVARIANT: matched with contains/endswith, never a prefix: the
# runs API names jobs "<caller job> / <job name>" plus a matrix value.
_review_live() {
  local jobs_rc=0 live
  live="$(
    retry_stdout gh api "repos/$REPO/actions/runs/$1/jobs?per_page=100" 2>/dev/null |
      jq '[.jobs[]] as $jobs
          | ($jobs | map(select(.name | contains("Claude PR review (read)")))) as $read
          | if ($read | any(.status != "completed"))
              or (($read | any(.conclusion == "success"))
                  and ($jobs | any((.name | endswith("Post the PR review")) and .status != "completed")))
            then 1 else 0 end'
  )" || jobs_rc=$?
  # An unreadable jobs list falls through to reviewing.
  [[ "$jobs_rc" -eq 0 ]] && [[ "$live" -gt 0 ]]
}

inflight=0
while IFS= read -r run; do
  [[ -n "$run" ]] || continue # the herestring feeds one empty line when there are no candidates
  if _review_live "$run"; then inflight=$((inflight + 1)); fi
done <<<"$candidates"

# A read in flight only cancels this one once it fills the budget.
if [[ $((count + inflight)) -ge "$BUDGET" ]]; then
  emit true "an earlier run of this workflow is still reviewing $REPO#$PR ($inflight with a live read or post job) — those fill the $BUDGET $KIND read(s) this PR may spend"
else
  emit false "$REPO#$PR has spent $count of $BUDGET $KIND read(s), with $inflight in flight — running this one"
fi
