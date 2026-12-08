#!/usr/bin/env bash
#
# The review merge gate, as ONE stateless predicate: a pull request is clear to
# merge when
#   (a) the automated reviewer has read it at least once, or owes it no read at
#       all, AND
#   (b) no reviewer-rooted review thread that still holds (REVIEW_THREAD_CLEARED
#       in lib/review-threads.bash) carries a merge-gating finding, AND
#   (c) no push after the covered head is still owed an accumulated read, AND
#   (d) no read fell short — files went unread, findings could not be posted as
#       threads, or the read was withheld — unless a later complete read made up
#       for it, or somebody replied to the hold thread and resolved it.
#
# PROBLEM CLASS — auto-merge landing a pull request past the reviewer. The cheap
# checks finish in about ninety seconds while a model review takes minutes.
#
# Clause (a) is PR-SCOPED, not head-scoped: the reviewer does not read every
# push, so a head-scoped clause would hold a reviewed pull request forever.
# Clause (c) says OUT LOUD when the head is past the commit the last read covered, from the
# coverage stamp, while an accumulated read is still owed; it is OFF when no delta budget is configured. A DISMISSED review
# counts as a read: a hold sweeper dismisses CHANGES_REQUESTED to clear a hold,
# and a dismissal moves no thread. The SKIP SET (lib/review-skip-set.bash) is
# clause (a)'s complement; clause (b) still runs for it. Clause (d) derives from
# the summary review's markers, never the hold thread, so a failed raise holds.
#
# WHICH THREADS GATE comes from the SEVERITY_CONFIG the CONSUMER passes.
#
# Two modes, one predicate:
#   * REPORT_SHA set — post the verdict as a COMMIT STATUS under GATE_CONTEXT on
#     that sha, and exit 0 whatever the verdict. The status is the output.
#   * REPORT_SHA unset — exit 0 when green, 1 otherwise. The merge queue leg
#     uses this: the job's own conclusion IS the report there.
#
# A STATUS, not a check run: a check run POSTed for a bare sha lands in a suite
# with no `pull_requests`, so the required context waits forever. GATE_UNREPORTED
# set skips the predicate and posts RED on REPORT_SHA. Can't-verify is RED: an
# exhausted retry ladder propagates as a non-zero exit (set -e).
#
# Env: GH_TOKEN, GH_REPO (owner/name), PR, GATE_CONTEXT, SEVERITY_CONFIG.
# Optional: REPORT_SHA, RUN_URL, GATE_UNREPORTED, UNREVIEWED_STATE (pending or
# failure), MAX_DELTA_REVIEWS_PER_PR (clause (c); else SEVERITY_CONFIG's
# max_delta_reviews_per_pr; off when neither names one), RECHECK_LABEL,
# REVIEWER_LOGIN, REVIEW_LABEL, REVIEW_SKIP_TYPES, REVIEW_SKIP_BOT_AUTHORS.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.github/reviewer/lib/review-threads.bash
source "$SCRIPT_DIR/lib/review-threads.bash"
# shellcheck source=.github/reviewer/lib/pr-reviews.bash
source "$SCRIPT_DIR/lib/pr-reviews.bash"
# shellcheck source=.github/reviewer/lib/review-skip-set.bash
source "$SCRIPT_DIR/lib/review-skip-set.bash"

: "${GH_REPO:?GH_REPO required}"
: "${PR:?PR number required}"
: "${GH_TOKEN:?GH_TOKEN required}"
: "${SEVERITY_CONFIG:?SEVERITY_CONFIG required — the severity SSOT of the consumer}"
[[ -f "$SEVERITY_CONFIG" ]] || {
  echo "missing $SEVERITY_CONFIG — the gate cannot know which severities gate; failing closed" >&2
  exit 1
}
# MUST stay byte-identical to the consumer's required-check context, so it comes
# from the SSOT; a caller may still override it for a second gate of its own.
GATE_CONTEXT="${GATE_CONTEXT:-$(jq -er '.gate_context' "$SEVERITY_CONFIG")}"
: "${GATE_CONTEXT:?no gate_context in $SEVERITY_CONFIG and none passed}"

# The reviewer posts as github-actions[bot]; a consumer whose reviewer runs under
# a GitHub App or a PAT passes REVIEWER_LOGIN; leave it unset there and this gate reads zero
# reviews and holds every pull request. ONE login, not a set: no other bot
# stamps this reviewer's severity markers.
REVIEWER_LOGIN_BARE="${REVIEWER_LOGIN:-github-actions}"
REVIEWER_LOGIN_BARE="${REVIEWER_LOGIN_BARE%'[bot]'}"
export REVIEWER_LOGIN_BARE

# GitHub caps a status description at 140 characters and REJECTS any non-BMP code
# point, which would hang the pull request at "Expected". A red reason names
# paths, so an emoji in a filename is dropped here. The log keeps the full reason.
post_verdict() {
  local state="$1" description="$2"
  local stripped
  stripped="$(jq -rn --arg d "$description" '$d | explode | map(select(. <= 65535)) | implode')"
  if [[ "$stripped" != "$description" ]]; then
    echo "stripped non-BMP characters from the status description; the log line above carries the full reason" >&2
    description="$stripped"
  fi
  if ((${#description} > 140)); then
    description="${description:0:137}..."
  fi
  retry gh api --method POST "repos/${GH_REPO}/statuses/${REPORT_SHA}" \
    -f "state=${state}" \
    -f "context=${GATE_CONTEXT}" \
    -f "description=${description}" \
    -f "target_url=${RUN_URL:-}" >/dev/null
}

# GATE_UNREPORTED mode: the evaluation never reached its POST, so report red
# rather than leave a REQUIRED context at "Expected" with nothing to act on.
if [[ -n "${GATE_UNREPORTED:-}" ]]; then
  : "${REPORT_SHA:?REPORT_SHA required to report an unevaluated gate}"
  post_verdict failure \
    "the gate evaluation did not complete — re-run it by removing and re-adding the ${RECHECK_LABEL:-recheck-review-gate} label"
  echo "posted failure status '${GATE_CONTEXT}' on ${REPORT_SHA}: evaluation did not complete" >&2
  exit 0
fi

owner="${GH_REPO%%/*}"
name="${GH_REPO##*/}"

# Clause (c): rewrite a green verdict when the LIVE head is past what any review
# covered. It reads the LIVE head, not REPORT_SHA: the merge-queue leg does not set it, and a
# sweep may have read it a minute ago. A head this cannot read leaves the verdict alone: a can't-verify must
# not invent a hold, and the reviewed-at fact is already true.
uncovered_verdict() {
  resolve_delta_review_budget
  [[ -n "$MAX_DELTA_REVIEWS_PER_PR" ]] || return 0
  local coverage covered deltas live live_rc=0
  coverage="$(coverage_of_reviews <<<"$reviews")"
  [[ -n "$coverage" ]] || return 0
  covered="$(jq -r '.head // ""' <<<"$coverage")"
  [[ -n "$covered" ]] || return 0
  live="$(retry_stdout gh pr view "$PR" --repo "$GH_REPO" --json headRefOid --jq .headRefOid 2>/dev/null)" || live_rc=$?
  [[ "$live_rc" -eq 0 && -n "$live" && "$live" != "$covered" ]] || return 0
  deltas="$(delta_reviews_count <<<"$reviews")"
  if [[ "$(delta_read_abandoned <<<"$reviews")" == "true" ]]; then
    reason="reviewed at ${covered:0:7}; the accumulated read was abandoned, so the pushes after it were NOT read"
  elif [[ "$deltas" -lt "$MAX_DELTA_REVIEWS_PER_PR" ]]; then
    verdict=uncovered
    reason="reviewed at ${covered:0:7}; the pushes since it are waiting for the accumulated review"
  else
    reason="reviewed at ${covered:0:7}; the accumulated read is spent, so the pushes after it were NOT read"
  fi
}

# Clause (d): prints why a read that fell short still holds the merge, or nothing.
# INVARIANT — this is the refusal that keeps unread code from merging. Only a
# later complete read or shortfall_hold_overridden lifts it. A withheld read has
# no hold thread, so only the read a trusted person opts it into lifts that one.
shortfall_hold_reason() {
  local shortfall kinds since latest overridden what=""
  # Each read states its own status: a command substitution clears `set -e`, and a
  # failure read as "no shortfall" would green the gate over unread code.
  shortfall="$(review_shortfalls <<<"$reviews")" || return 1
  [[ -n "$shortfall" ]] || return 0
  kinds="$(jq -r '.kinds | join(" ")' <<<"$shortfall")" || return 1
  if [[ "$kinds" == "withheld" ]]; then
    echo "read withheld: too many read legs for an author outside the repo; a maintainer adds the ${REVIEW_LABEL} label to start the read"
    return 0
  fi
  since="$(jq -r .since <<<"$shortfall")" || return 1
  latest="$(jq -r .latest <<<"$shortfall")" || return 1
  overridden="$(shortfall_hold_overridden "$owner" "$name" "$PR" "$since" "$latest")" || return 1
  [[ "$overridden" != true ]] || return 0
  [[ " $kinds " != *" incomplete "* ]] || what+="files went unread; "
  [[ " $kinds " != *" unposted "* ]] || what+="findings could not be posted as threads; "
  [[ " $kinds " != *" withheld "* ]] || what+="a read was withheld; "
  echo "reviewer fell short (${what%; }): a complete read, or a reply with a verdict and then a resolve on the hold thread, clears it"
}

reviews="$(reviewer_reviews_ndjson "$owner" "$name" "$PR")"
# Clause (a). `read_owed` false still runs clause (b): a skipped pull request can
# carry a finding thread, since the degraded path posts comments before its review.
read_owed=false
if [[ -z "$reviews" ]] && ! pr_review_is_skipped "$owner" "$name" "$PR"; then
  read_owed=true
fi
if [[ "$read_owed" == true ]]; then
  verdict=unreviewed
  reason="waiting for the automated review of this pull request"
else
  gating="$(unresolved_gating_findings "$owner" "$name" "$PR" "$SEVERITY_CONFIG")"
  count="$(jq 'length' <<<"$gating")"
  shortfall="$(shortfall_hold_reason)"
  if [[ -n "$shortfall" ]]; then
    verdict=red
    reason="$shortfall"
    [[ "$count" -eq 0 ]] || reason+="; ${count} reviewer finding(s) also gate the merge"
  elif [[ "$count" -eq 0 ]]; then
    verdict=green
    if [[ -z "$reviews" ]]; then
      reason="the reviewer owes this pull request no review, and no unresolved thread carries a gating finding"
    else
      reason="the reviewer has reviewed this PR and no unresolved thread carries a gating finding"
    fi
    uncovered_verdict
  else
    verdict=red
    where="$(jq -r '[.[] | (.path // "(general)") + (if .line then ":" + (.line|tostring) else "" end)] | join(", ")' <<<"$gating")"
    reason="${count} reviewer finding(s) still gate the merge: ${where} — fix each one or reply with a verdict, then resolve its thread"
  fi
fi

echo "review-findings gate on ${GH_REPO}#${PR}: ${verdict} — ${reason}" >&2

if [[ -z "${REPORT_SHA:-}" ]]; then
  [[ "$verdict" == "green" ]] || exit 1
  exit 0
fi

case "$verdict" in
green) state=success ;;
# A head nobody has read is reported exactly like a pull request nobody has read:
# the same "nothing looked at this" fact, and the same consumer-chosen state.
uncovered)
  case "${UNREVIEWED_STATE:-pending}" in
  pending | failure) state="${UNREVIEWED_STATE:-pending}" ;;
  *) state=failure ;;
  esac
  ;;
# The state for "nothing has read this yet" is the consumer's call; both block.
unreviewed)
  # ALLOWLISTED, never spliced: this state must never be `success`. Anything else
  # fails CLOSED to `failure`.
  case "${UNREVIEWED_STATE:-pending}" in
  pending | failure) state="${UNREVIEWED_STATE:-pending}" ;;
  *)
    echo "::warning::unreviewed-state '${UNREVIEWED_STATE}' is not pending or failure — reporting failure" >&2
    state=failure
    ;;
  esac
  ;;
*) state=failure ;;
esac
post_verdict "$state" "$reason"
echo "posted ${state} status '${GATE_CONTEXT}' on ${REPORT_SHA}" >&2
