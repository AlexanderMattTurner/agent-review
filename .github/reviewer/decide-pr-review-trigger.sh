#!/usr/bin/env bash
# kcov-exclude: a step body with a behavioral suite that runs the real script
#   against stubbed CLIs on PATH, asserting branches without tracing a run.
# Decide whether the PR reviewer (the `review` job in review.yaml) runs for this
# pull request. Writes run=true/false to GITHUB_OUTPUT. The model is the reusable
# workflow's `model` input and is not decided here.
#
# Budget: `max-reviews-per-pr` whole-diff reads per PR, 1 by default. A later push
# is not re-read once they are spent. The review-findings gate holds the merge on
# the threads that read opened; resolving an addressed one is the session's own
# job, not an automated re-read. [opus-review] is the escape valve for a head that
# needs a fresh look.
#
# Runs for every PR whatever its base, so a stacked child cannot merge with the
# review gate red.
#
# A DRAFT is reviewed like any other PR. The ready-PR cap drafts most PRs within
# seconds of `opened`, so a reviewer that waited for `ready_for_review` gave feedback
# only once the work was finished — when it is worth the least.
#
# The `workflow_run` arm decides from the PR's STATE, never from the event that
# started the trigger run: the author writes that trigger, so it can fire on any
# event at any time. Each arm is bounded by what the API says has been read:
#   (1) "[opus-review]" in the head commit TITLE, from a trusted author
#       (pr_author_facts): one read per tagged head, so no review covers it yet;
#   (2) the REVIEW_LABEL label on the PR: one read per time a person added it, so
#       no read was submitted after LABEL_ADDED_AT;
#   (3) the PR has spent fewer reads than the budget, which is the first read on
#       `opened` and its re-arm after an incomplete read or a cancelled job.
# Each emits recheck=true, because a run for a later event can decide the same
# read while this one is still reading. `optin` names arm (1) or (2), so the
# re-check asks that arm's question instead of the budget's.
#
# `dispatch` is the other arm and the only one that reads a PR twice: the sweep
# asks for the ACCUMULATED read of the pushes that landed after the covered head,
# once the PR is otherwise ready to merge (dispatch-delta-review.sh owns that
# question). It spends `max-delta-reviews-per-pr`, never the first-read budget, so
# a delta read cannot starve a PR of its first pass. A dispatch for a PR nothing
# has read yet is its FIRST read, under the first-read budget.
#
# Security: the untrusted head is never checked out or executed, and is matched
# only as fixed DATA strings (never eval).
#
# Env: GH_TOKEN, ACTION (workflow_run or dispatch), REPO, HEAD_SHA, PR,
#      REVIEW_LABEL, MAX_REVIEWS_PER_PR, MAX_DELTA_REVIEWS_PER_PR; LABEL_ADDED_AT
#      (empty while the label is absent) and READS_MARKED_FROM are optional.
# On the `dispatch` arm HEAD_SHA is empty and read from the API instead: the head
# to review is whichever one is live now.
set -euo pipefail

KEYWORD="[opus-review]"
# The label that asks for a review the caller's own `if:` would skip.
REVIEW_LABEL="${REVIEW_LABEL:-needs-auto-review}"
# When the PR's latest add of REVIEW_LABEL happened, from the resolver; empty
# while the label is absent.
LABEL_ADDED_AT="${LABEL_ADDED_AT:-}"
REVIEWER="github-actions[bot]"                   # posts with GITHUB_TOKEN, so every review from this bot is one whole-diff read of this PR
export REVIEWER_LOGIN_BARE="${REVIEWER%'[bot]'}" # bare, since GraphQL omits the REST `[bot]` suffix

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.github/reviewer/lib/pr-reviews.bash
source "$_SCRIPT_DIR/lib/pr-reviews.bash"
# How many whole-diff reads this PR may spend on the AUTOMATIC arms. The
# `[opus-review]` head-commit opt-in and the review label are not BOUNDED by it —
# each fires whatever the count says — but a read either one posts still counts,
# because the number bounds what one PR costs. A caller that wants no automatic
# read at all passes 0.
require_review_budget
# The separate budget for the accumulated read, for the reason its own arm gives.
require_delta_review_budget
# The cutover date the count is read against; empty means the stamp alone decides.
require_reads_marked_from
# Written once: both arms that short-circuit on a budget of 0 say the same thing,
# and a reader greps the decision line to find where it was made.
NO_BUDGET="max-reviews-per-pr is 0, so no automatic review runs on this PR"
REPO="${REPO:?REPO (owner/name) required}"
owner="${REPO%%/*}"
name="${REPO##*/}"

# What the review job reads back: which PR and head to read, which budget pays,
# and where an accumulated read starts. Written on EVERY decision, so a job that
# runs never has to re-derive them from an event payload the dispatch arm has not
# got.
READ_KIND="first"
SINCE=""
OPTIN=""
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
    echo "optin=$OPTIN"
    echo "label_at=$LABEL_ADDED_AT"
  } >>"$GITHUB_OUTPUT"
  echo "decision: run=$run recheck=$recheck read=$READ_KIND optin=${OPTIN:-none} head=${HEAD_SHA:-unknown} ($reason)"
}

case "$ACTION" in
dispatch)
  # The accumulated read. The sweep already decided this PR is worth one; this
  # re-asks the two questions that can have changed since — is the covered head
  # still behind the live one, and is the delta budget still unspent — because the
  # dispatch and this run are minutes apart and a push or another run can land in
  # between. It reads the live head itself: a dispatch carries no event payload.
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
    # Nothing has read this PR, so this is its FIRST read and the first-read
    # budget is what bounds it. That is the re-arm for a PR whose `opened` run
    # produced no review at all.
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
workflow_run)
  # The resolver read HEAD_SHA from the API and checked it is the live head.
  : "${HEAD_SHA:?HEAD_SHA required on the workflow_run arm}"
  ;;
*)
  emit false "no automatic review on '$ACTION'"
  exit 0
  ;;
esac

# Trigger 1: full re-read on [opus-review] in the head commit title. One tagged
# head buys one read: once a review covers that head, the keyword buys nothing
# more. Fetch that commit DIRECTLY by SHA, not the PR-commits list, which the API
# caps at 250 even with --paginate: on a heavily-revised PR the head falls off it
# and the opt-in silently fails.
#
# A failed read is DISCARDED, not matched: empty the capture rather than
# suppressing the status. A non-2xx prints the API's own error body on STDOUT, so
# a bare `|| true` would leave that body in `message` and search it as the "commit
# subject", matching the keyword against a complaint. Only an empty subject makes
# the stated behaviour true: a transient commit-fetch failure opts nothing in, so
# no spurious re-review fires. Captured into a variable rather than piped to grep,
# whose early exit SIGPIPEs the still-writing `gh` under pipefail.
message="$(gh api "repos/$REPO/commits/$HEAD_SHA" --jq '.commit.message' 2>/dev/null)" || message=""
subject="${message%%$'\n'*}"
# INVARIANT — this is what keeps an untrusted author from buying a paid read per
# push: the author writes the commit title, so only an author pr_author_facts
# trusts may opt in by it. Anyone else falls through to the budget below, and the
# review label, which needs triage access, stays their way in. A failed read
# counts as untrusted.
if grep -qiF "$KEYWORD" <<<"$subject"; then
  facts="$(pr_author_facts "$REPO" "${PR:-}" 2>/dev/null)" || facts="null"
  if [[ "$(jq -r '.trusted // false' <<<"$facts" 2>/dev/null)" != "true" ]]; then
    echo "ignoring $KEYWORD: the author's association is $(jq -r '.association // "unreadable"' <<<"$facts" 2>/dev/null), so only the $REVIEW_LABEL label opts this PR in"
  else
    covered_rc=0
    covered="$(reviewer_reviews_ndjson "$owner" "$name" "${PR:-}" 2>/dev/null | reviews_cover_head "$HEAD_SHA")" || covered_rc=$?
    if [[ "$covered_rc" -ne 0 ]]; then
      emit false "could not read $REPO#${PR:-} reviews (rc=$covered_rc) — not reviewing rather than reading $HEAD_SHA a second time"
      exit 0
    fi
    if [[ "$covered" != "true" ]]; then
      OPTIN="keyword"
      emit true "$KEYWORD in head commit title" true
      exit 0
    fi
    echo "ignoring $KEYWORD: a review already read $HEAD_SHA"
  fi
fi

# Trigger 2: the on-demand hatch, for a caller whose own `if:` skips some PRs (a
# low-risk title, a bot author) and for a read the untrusted-author cap withheld.
# A person adds the label, so it buys one read per add: a read submitted after
# the latest add has answered it.
if [[ -n "$LABEL_ADDED_AT" ]]; then
  answered_rc=0
  answered="$(real_reviewer_reviews "$owner" "$name" "${PR:-}" 2>/dev/null | reviews_since "$LABEL_ADDED_AT")" || answered_rc=$?
  if [[ "$answered_rc" -ne 0 ]]; then
    emit false "could not read $REPO#${PR:-} reviews (rc=$answered_rc) — not reviewing rather than guessing whether the $REVIEW_LABEL label was answered"
    exit 0
  fi
  if [[ "$answered" != "true" ]]; then
    OPTIN="label"
    emit true "the $REVIEW_LABEL label, added at $LABEL_ADDED_AT, asks for a review" true
    exit 0
  fi
  echo "the $REVIEW_LABEL label added at $LABEL_ADDED_AT was answered by a later read"
fi

# A budget of 0 is decided by the constant alone, so this arm pays no paginated read.
if [[ "$MAX_REVIEWS_PER_PR" -eq 0 ]]; then
  emit false "$NO_BUDGET"
  exit 0
fi

# Consumed only by trigger 3. The exit STATUS is captured separately from the state, because
# the two empty results mean opposite things: a successful "" is the strongest reason to
# review (nobody ever looked), while a failed "" must keep the fail-safe of not reviewing.
# Folded together they would review on every API blip, and a malformed jq filter would read as
# "never reviewed" and review forever. The shared library owns the pagination and the
# latest-by-`submittedAt` fold, so this is one call and not a page walk written twice.
reviews_rc=0
count=0
spent="$(real_reviewer_reviews "$owner" "$name" "${PR:-}" 2>/dev/null)" || reviews_rc=$?
# Folded inside the same status capture: a jq failure here means the count is as
# unknown as a failed walk, and left outside it `set -e` would abort before either
# branch below wrote a decision.
[[ "$reviews_rc" -ne 0 ]] || count="$(jq -rs 'length' <<<"$spent")" || reviews_rc=$?

# Trigger 3: any state — APPROVED, DISMISSED, or a still-live CHANGES_REQUESTED / COMMENTED —
# means the reviewer looked, so it spends one of the budgeted reads; past the budget only
# `$KEYWORD` or the label buys another pass. A count of 0 after a SUCCESSFUL query means no
# first pass ever ran, so this run is it: the first read of a new PR, and the re-arm when an
# earlier read posted nothing (an incomplete read, a cancelled job).
if [[ "$reviews_rc" -ne 0 ]]; then
  emit false "could not read $REPO#${PR:-} reviews (exhausted the retry ladder, rc=$reviews_rc) — not reviewing rather than guessing"
elif [[ "$count" -lt "$MAX_REVIEWS_PER_PR" ]]; then
  # recheck=true: a still-generating review is invisible here; the review job re-asks after the
  # concurrency group serializes behind it. A run inside the reviewer's own window would
  # otherwise buy a second whole-diff read of the same head.
  emit true "$REVIEWER has spent $count of $MAX_REVIEWS_PER_PR read(s) on this PR — running one on $HEAD_SHA" true
else
  # The latest verdict is read HERE alone, off the walk already in hand, because
  # only this message names it.
  latest="$(latest_of_reviews <<<"$spent")"
  state="$(jq -r '.state // ""' <<<"$latest")"
  reviewed_sha="$(jq -r '.reviewedSha // ""' <<<"$latest")"
  emit false "$REVIEWER has spent all $MAX_REVIEWS_PER_PR read(s) on this PR (latest: $state, at ${reviewed_sha:-an unrecorded commit}) — $HEAD_SHA is not re-read; push a commit titled $KEYWORD for a full re-read"
fi
