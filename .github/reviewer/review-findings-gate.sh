#!/usr/bin/env bash
#
# The review merge gate: a pull request is clear to merge when
#   (a) the reviewer has read it at least once, or owes it no read, AND
#   (b) no reviewer thread that still holds carries a merge-gating finding, AND
#   (c) no push after the covered head is still owed an accumulated read, AND
#   (d) no read fell short, unless a complete read or an answered hold made up for it.
#
# PROBLEM CLASS — auto-merge landing a pull request past the reviewer.
#
# With REPORT_SHA set, this posts a COMMIT STATUS under GATE_CONTEXT and exits 0 whatever
# the verdict. A check run on a bare sha has no `pull_requests`, so a required context
# waits forever. With REPORT_SHA unset it exits 0 when green and 1 otherwise. A read that
# fails exits non-zero.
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
# MUST stay byte-identical to the consumer's required-check context.
GATE_CONTEXT="${GATE_CONTEXT:-$(jq -er '.gate_context' "$SEVERITY_CONFIG")}"
: "${GATE_CONTEXT:?no gate_context in $SEVERITY_CONFIG and none passed}"

# A consumer whose reviewer runs under a GitHub App or a PAT passes REVIEWER_LOGIN. Without it
# this gate reads zero reviews and holds every pull request.
REVIEWER_LOGIN_BARE="${REVIEWER_LOGIN:-github-actions}"
REVIEWER_LOGIN_BARE="${REVIEWER_LOGIN_BARE%'[bot]'}"
export REVIEWER_LOGIN_BARE

# GitHub caps a status description at 140 characters and REJECTS any non-BMP code point, such
# as an emoji in a filename.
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

# The evaluation never reached its POST, and a REQUIRED context must not stay at "Expected".
if [[ -n "${GATE_UNREPORTED:-}" ]]; then
  : "${REPORT_SHA:?REPORT_SHA required to report an unevaluated gate}"
  post_verdict failure \
    "the gate evaluation did not complete — re-run it by removing and re-adding the ${RECHECK_LABEL:-recheck-review-gate} label"
  echo "posted failure status '${GATE_CONTEXT}' on ${REPORT_SHA}: evaluation did not complete" >&2
  exit 0
fi

owner="${GH_REPO%%/*}"
name="${GH_REPO##*/}"

# Clause (c) reads the LIVE head, not REPORT_SHA, which the merge-queue leg does not set. An
# unreadable head leaves the verdict alone: it must not invent a hold.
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

# Clause (d). INVARIANT — this refusal keeps unread code from merging. A withheld read has no
# hold thread, so only a later complete read lifts it.
shortfall_hold_reason() {
  local shortfall kinds since latest overridden what=""
  # Each read states its own status: a command substitution clears `set -e`, and a failure
  # read as "no shortfall" would green the gate.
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
# A skipped pull request still runs clause (b): it can carry a finding thread.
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
uncovered)
  case "${UNREVIEWED_STATE:-pending}" in
  pending | failure) state="${UNREVIEWED_STATE:-pending}" ;;
  *) state=failure ;;
  esac
  ;;
unreviewed)
  # ALLOWLISTED, never spliced: this state must never be `success`.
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
