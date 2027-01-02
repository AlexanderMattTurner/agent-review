#!/usr/bin/env bash
# kcov-exclude: a behavioral suite runs it as `bash <script>`, so no run is traced.
# Decide whether the PR reviewer (the `review` job in review.yaml) runs for this
# pull_request_target event. Writes run=true/false to GITHUB_OUTPUT.
#
# Runs for every PR whatever its base, so a stacked child cannot merge with the
# gate red, and for a DRAFT too. `opened` fires whenever the budget is at least 1.
#
# `dispatch` asks for the ACCUMULATED read of the pushes after the covered head. It
# spends `max-delta-reviews-per-pr`, never the first-read budget. On a PR nothing
# has read yet it is the FIRST read.
#
# Security: under pull_request_target the untrusted head is never checked out or
# executed, and is matched only as fixed DATA strings (never eval).
#
# Env: GH_TOKEN, ACTION, REPO, HEAD_SHA, PR, LABEL, REVIEW_LABEL,
#      MAX_REVIEWS_PER_PR, MAX_DELTA_REVIEWS_PER_PR; READS_MARKED_FROM is optional.
# On the `dispatch` arm HEAD_SHA is empty, and the live head comes from the API.
set -euo pipefail

KEYWORD="[opus-review]"
# An empty name would match the empty LABEL of every other event.
REVIEW_LABEL="${REVIEW_LABEL:-needs-auto-review}"
LABEL="${LABEL:-}"
REVIEWER="github-actions[bot]"                   # posts with GITHUB_TOKEN, so every review from this bot is one whole-diff read of this PR
export REVIEWER_LOGIN_BARE="${REVIEWER%'[bot]'}" # bare, since GraphQL omits the REST `[bot]` suffix

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.github/reviewer/lib/pr-reviews.bash
source "$_SCRIPT_DIR/lib/pr-reviews.bash"
# [opus-review] and the label ignore this budget, but their reads count.
require_review_budget
require_delta_review_budget
require_reads_marked_from
NO_BUDGET="max-reviews-per-pr is 0, so no automatic review runs on this PR"
REPO="${REPO:?REPO (owner/name) required}"
owner="${REPO%%/*}"
name="${REPO##*/}"

# Written on EVERY decision: the dispatch arm has no event payload.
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
  # The head and the delta budget can change in the minutes since the sweep dispatched.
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
  # GitHub fires `opened` once per PR, so no review can exist yet.
  if [[ "$MAX_REVIEWS_PER_PR" -eq 0 ]]; then
    emit false "$NO_BUDGET"
  else
    emit true "first review on opened"
  fi
  exit 0
  ;;
labeled)
  # A human adds the label, so it needs no head-commit bound.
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

# Trigger 1: [opus-review] in the head commit title, on a PUSH alone, so one tagged commit
# buys one read. Fetch the commit by SHA: the PR-commits list caps at 250.
if [[ "$ACTION" == "synchronize" ]]; then
  # Captured, not piped to grep, whose early exit SIGPIPEs gh under pipefail. A failed read
  # is DISCARDED, because gh prints the API's error body on STDOUT.
  message="$(gh api "repos/$REPO/commits/$HEAD_SHA" --jq '.commit.message' 2>/dev/null)" || message=""
  subject="${message%%$'\n'*}"
  # INVARIANT — only an author pr_author_facts trusts may opt in by the title. Otherwise an
  # untrusted author buys a paid read per push. A failed read counts as untrusted.
  if grep -qiF "$KEYWORD" <<<"$subject"; then
    facts="$(pr_author_facts "$REPO" "${PR:-}" 2>/dev/null)" || facts="null"
    if [[ "$(jq -r '.trusted // false' <<<"$facts" 2>/dev/null)" == "true" ]]; then
      emit true "$KEYWORD in head commit title"
      exit 0
    fi
    echo "ignoring $KEYWORD: the author's association is $(jq -r '.association // "unreadable"' <<<"$facts" 2>/dev/null), so only the $REVIEW_LABEL label opts this PR in"
  fi
fi

if [[ "$MAX_REVIEWS_PER_PR" -eq 0 ]]; then
  emit false "$NO_BUDGET"
  exit 0
fi

# A successful "" means nobody ever looked; a failed "" starts no review.
reviews_rc=0
count=0
spent="$(real_reviewer_reviews "$owner" "$name" "${PR:-}" 2>/dev/null)" || reviews_rc=$?
[[ "$reviews_rc" -ne 0 ]] || count="$(jq -rs 'length' <<<"$spent")" || reviews_rc=$?

# Trigger 2: a run that posted no read spent no budget, so the next push re-arms it.
if [[ "$reviews_rc" -ne 0 ]]; then
  emit false "could not read $REPO#${PR:-} reviews (exhausted the retry ladder, rc=$reviews_rc) — not reviewing rather than guessing"
elif [[ "$count" -lt "$MAX_REVIEWS_PER_PR" ]]; then
  # recheck=true: a review still being written is invisible here.
  emit true "$REVIEWER has spent $count of $MAX_REVIEWS_PER_PR read(s) on this PR — running one on this $ACTION" true
else
  latest="$(latest_of_reviews <<<"$spent")"
  state="$(jq -r '.state // ""' <<<"$latest")"
  reviewed_sha="$(jq -r '.reviewedSha // ""' <<<"$latest")"
  emit false "$REVIEWER has spent all $MAX_REVIEWS_PER_PR read(s) on this PR (latest: $state, at ${reviewed_sha:-an unrecorded commit}) — a $ACTION is not re-read; push a commit titled $KEYWORD for a full re-read"
fi
