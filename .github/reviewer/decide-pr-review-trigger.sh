#!/usr/bin/env bash
# kcov-exclude: a behavioral suite runs it as `bash <script>`, so no run is traced.
# Decide whether the PR reviewer (the `review` job in review.yaml) runs for this
# pull_request_target event. Writes run=true/false to GITHUB_OUTPUT. The model is
# the reusable workflow's `model` input and is not decided here.
#
# Budget: `max-reviews-per-pr` whole-diff reads per PR. A later push is not re-read
# once they are spent; [opus-review] is the escape valve. Runs for every PR whatever
# its base, so a stacked child cannot merge with the gate red. A DRAFT is reviewed because the
# ready-PR cap drafts most PRs within seconds of `opened`.
#
# Triggers: `opened` fires whenever the budget is at least 1. `ready_for_review` /
# `synchronize` fire only when: (1) "[opus-review]" is in the head commit TITLE,
# bounded to once per tagged commit, opted in by a PUSH alone, and only for a
# trusted author (pr_author_facts); (2) the PR has spent
# fewer reads than the budget, which re-arms `opened` after an incomplete read or a
# cancelled job.
#
# `dispatch` asks for the ACCUMULATED read of the pushes after the covered head
# (dispatch-delta-review.sh decides when). It spends `max-delta-reviews-per-pr`,
# never the first-read budget. On a PR nothing has read yet it is the FIRST read.
#
# Security: read under pull_request_target, so the untrusted head is never
# checked out or executed, and matched only as fixed DATA strings (never eval).
#
# Env: GH_TOKEN, ACTION, REPO, HEAD_SHA, PR, LABEL, REVIEW_LABEL,
#      MAX_REVIEWS_PER_PR, MAX_DELTA_REVIEWS_PER_PR; READS_MARKED_FROM is optional.
# On the `dispatch` arm HEAD_SHA is empty and read from the API instead: the run
# carries no event payload, and the head to review is whichever one is live now.
set -euo pipefail

KEYWORD="[opus-review]"
# The label that asks for a review. Empty gets the default, since an empty name
# would match the empty LABEL every other event carries.
REVIEW_LABEL="${REVIEW_LABEL:-needs-auto-review}"
LABEL="${LABEL:-}"
REVIEWER="github-actions[bot]"                   # posts with GITHUB_TOKEN, so every review from this bot is one whole-diff read of this PR
export REVIEWER_LOGIN_BARE="${REVIEWER%'[bot]'}" # bare, since GraphQL omits the REST `[bot]` suffix

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.github/reviewer/lib/pr-reviews.bash
source "$_SCRIPT_DIR/lib/pr-reviews.bash"
# The AUTOMATIC arms' budget. [opus-review] and the label fire whatever the count
# says, but a read either one posts still counts.
require_review_budget
require_delta_review_budget
require_reads_marked_from
NO_BUDGET="max-reviews-per-pr is 0, so no automatic review runs on this PR"
REPO="${REPO:?REPO (owner/name) required}"
owner="${REPO%%/*}"
name="${REPO##*/}"

# What the review job reads back, written on EVERY decision, so it never has to
# re-derive them from an event payload the dispatch arm has not got.
READ_KIND="first"
SINCE=""
HEAD_SHA="${HEAD_SHA:-}"

emit() { # $1 run, $2 reason, $3 recheck (default false)
  local run="$1" reason="$2" recheck="${3:-false}"
  {
    echo "run=$run"
    echo "recheck=$recheck"
    echo "pr=${PR:-}"
    echo "head_sha=$HEAD_SHA"
    echo "read=$READ_KIND"
    echo "since=$SINCE"
  } >>"$GITHUB_OUTPUT"
  echo "decision: run=$run recheck=$recheck read=$READ_KIND head=${HEAD_SHA:-unknown} ($reason)"
}

case "$ACTION" in # `opened` is the ONLY unconditional arm — fires once per PR; the other two fire without limit
dispatch)
  # Re-ask what can change in the minutes since the sweep dispatched: is the
  # covered head still behind the live one, and is the delta budget unspent?
  live_rc=0
  HEAD_SHA="$(retry_stdout gh pr view "${PR:?PR required on the dispatch arm}" --repo "$REPO" --json headRefOid --jq .headRefOid 2>/dev/null)" || live_rc=$?
  if [[ "$live_rc" -ne 0 || -z "$HEAD_SHA" ]]; then
    emit false "could not read $REPO#${PR}'s live head (rc=$live_rc) — not reviewing rather than reading an unnamed commit"
    exit 0
  fi
  reviews_rc=0
  reviews="$(reviewer_reviews_ndjson "$owner" "$name" "$PR" 2>/dev/null)" || reviews_rc=$?
  if [[ "$reviews_rc" -ne 0 ]]; then
    emit false "could not read $REPO#${PR} reviews (rc=$reviews_rc) — not reviewing rather than guessing what is covered"
    exit 0
  fi
  coverage="$(coverage_of_reviews <<<"$reviews")"
  if [[ -z "$coverage" ]]; then
    # Nothing has read this PR, so the first-read budget bounds this read.
    spent="$(real_reviewer_reviews "$owner" "$name" "$PR" 2>/dev/null | jq -rs 'length')" || spent=""
    if [[ -z "$spent" ]]; then
      emit false "could not count $REPO#${PR}'s spent reads — not reviewing rather than guessing"
    elif [[ "$spent" -lt "$MAX_REVIEWS_PER_PR" ]]; then
      emit true "no review covers $REPO#${PR} yet — this dispatch buys its first read" true
    else
      emit false "no review of $REPO#${PR} carries a coverage stamp and its $MAX_REVIEWS_PER_PR read(s) are spent"
    fi
    exit 0
  fi
  covered="$(jq -r '.head // ""' <<<"$coverage")"
  deltas="$(delta_reviews_count <<<"$reviews")"
  if [[ "$covered" == "$HEAD_SHA" ]]; then
    emit false "$REPO#${PR}'s head ${HEAD_SHA} is already covered by a review — nothing to re-read"
  elif [[ "$deltas" -ge "$MAX_DELTA_REVIEWS_PER_PR" ]]; then
    emit false "$REPO#${PR} has spent all $MAX_DELTA_REVIEWS_PER_PR accumulated read(s) — the pushes after ${covered} stay unread"
  else
    READ_KIND="delta"
    SINCE="$covered"
    emit true "$REPO#${PR} is covered only to ${covered}; reading the pushes since then (${deltas} of $MAX_DELTA_REVIEWS_PER_PR accumulated read(s) spent)" true
  fi
  exit 0
  ;;
opened)
  # GitHub fires `opened` exactly once per PR, so no review can exist yet and the
  # count is 0 by construction — the cap is read here, never the review list.
  if [[ "$MAX_REVIEWS_PER_PR" -eq 0 ]]; then
    emit false "$NO_BUDGET"
  else
    emit true "first review on opened"
  fi
  exit 0
  ;;
labeled)
  # The on-demand hatch for a PR the caller's own `if:` skips. A human adds the
  # label, so it buys one read per add and needs no head-commit bound.
  if [[ "$LABEL" == "$REVIEW_LABEL" ]]; then
    emit true "the $REVIEW_LABEL label asks for a review"
  else
    emit false "'$LABEL' is not the $REVIEW_LABEL opt-in label"
  fi
  exit 0
  ;;
ready_for_review | synchronize) ;;
*)
  emit false "no automatic review on '$ACTION'"
  exit 0
  ;;
esac

# Trigger 1: full re-read on [opus-review] in the head commit title, on a PUSH alone, so
# one tagged commit buys one read. Fetch the commit by SHA: the PR-commits list caps at 250.
if [[ "$ACTION" == "synchronize" ]]; then
  # Captured, not piped to grep, whose early exit SIGPIPEs the still-writing gh under pipefail.
  # A failed read is DISCARDED: a non-2xx prints the API's error body on STDOUT,
  # which must not be searched as the commit subject.
  message="$(gh api "repos/$REPO/commits/$HEAD_SHA" --jq '.commit.message' 2>/dev/null)" || message=""
  subject="${message%%$'\n'*}"
  # INVARIANT — this keeps an untrusted author from buying a paid read per push:
  # only an author pr_author_facts trusts may opt in by the title. A failed read
  # counts as untrusted.
  if grep -qiF "$KEYWORD" <<<"$subject"; then
    facts="$(pr_author_facts "$REPO" "${PR:-}" 2>/dev/null)" || facts="null"
    if [[ "$(jq -r '.trusted // false' <<<"$facts" 2>/dev/null)" == "true" ]]; then
      emit true "$KEYWORD in head commit title"
      exit 0
    fi
    echo "ignoring $KEYWORD: the author's association is $(jq -r '.association // "unreadable"' <<<"$facts" 2>/dev/null), so only the $REVIEW_LABEL label opts this PR in"
  fi
fi

# A budget of 0 is decided by the constant alone, with no paginated read.
if [[ "$MAX_REVIEWS_PER_PR" -eq 0 ]]; then
  emit false "$NO_BUDGET"
  exit 0
fi

# The exit STATUS is captured apart from the result: a successful "" means nobody ever
# looked, while a failed "" must keep the fail-safe of not reviewing.
reviews_rc=0
count=0
spent="$(real_reviewer_reviews "$owner" "$name" "${PR:-}" 2>/dev/null)" || reviews_rc=$?
# A jq failure leaves the count as unknown as a failed walk.
[[ "$reviews_rc" -ne 0 ]] || count="$(jq -rs 'length' <<<"$spent")" || reviews_rc=$?

# Trigger 2: any review state spends one budgeted read. A count under the budget
# re-arms `opened` when it spent no read (an incomplete read, a cancelled job).
if [[ "$reviews_rc" -ne 0 ]]; then
  emit false "could not read $REPO#${PR:-} reviews (exhausted the retry ladder, rc=$reviews_rc) — not reviewing rather than guessing"
elif [[ "$count" -lt "$MAX_REVIEWS_PER_PR" ]]; then
  # recheck=true: a still-generating review is invisible here, so the review job
  # re-asks once its concurrency group serializes behind it.
  emit true "$REVIEWER has spent $count of $MAX_REVIEWS_PER_PR read(s) on this PR — running one on this $ACTION" true
else
  latest="$(latest_of_reviews <<<"$spent")"
  state="$(jq -r '.state // ""' <<<"$latest")"
  reviewed_sha="$(jq -r '.reviewedSha // ""' <<<"$latest")"
  emit false "$REVIEWER has spent all $MAX_REVIEWS_PER_PR read(s) on this PR (latest: $state, at ${reviewed_sha:-an unrecorded commit}) — a $ACTION is not re-read; push a commit titled $KEYWORD for a full re-read"
fi
