#!/usr/bin/env bash
# Sweep every open, non-draft, human-authored PR and re-run the reviewer evaluations
# that no workflow event re-runs:
#   * the reviewer's hold — approve-if-reviewer-hold-clear.sh;
#   * the `Automated review posted` merge gate — review-findings-gate.sh;
#   * the ACCUMULATED review of the pushes since the last one — dispatch-delta-
#     review.sh, only when REVIEW_WORKFLOW names the workflow to dispatch.
# GitHub fires no event when a review thread is resolved, so without this sweep a PR
# whose author resolves every finding without pushing stays red. This script only
# SELECTS PRs; each verdict stays in the script that owns it.
#
# Env: GH_TOKEN, GH_REPO (owner/name); REVIEWER_LOGIN optional (passed through).
#      REVIEW_WORKFLOW and MAX_DELTA_REVIEWS_PER_PR enable the accumulated read.
set -euo pipefail

: "${GH_REPO:?GH_REPO required}"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The severity SSOT both the gate and the dispatcher read, resolved once.
severity_config="$(cd "$here/../.." && pwd)/config/review-severities.json"

# Capture into a variable so a `gh` failure trips set -e rather than sweeping nothing.
readonly SWEEP_PR_LIMIT=200
prs_json="$(gh pr list --repo "$GH_REPO" --state open --limit "$SWEEP_PR_LIMIT" \
  --json number,isDraft,author,headRefOid)"
# A full page means some open PRs are never swept, so say so.
if [[ "$(jq 'length' <<<"$prs_json")" -ge "$SWEEP_PR_LIMIT" ]]; then
  echo "::warning::sweep-reviewer-holds: open-PR page hit the ${SWEEP_PR_LIMIT} cap; PRs beyond this are not swept. Raise SWEEP_PR_LIMIT or paginate." >&2
fi
# One TAB-separated line per PR (number, head), so selection costs one request.
pr_rows="$(
  jq -r '.[] | select(.isDraft == false) | select(.author.is_bot == false)
         | [.number, .headRefOid] | @tsv' \
    <<<"$prs_json"
)" || {
  echo "::error::sweep-reviewer-holds: jq failed to filter the open-PR list" >&2
  exit 1
}
prs=()
if [[ -n "$pr_rows" ]]; then
  mapfile -t prs <<<"$pr_rows"
fi

status=0
for row in "${prs[@]}"; do
  IFS=$'\t' read -r pr head_sha <<<"$row"
  echo "::group::PR #${pr}"
  # One failing PR must not abort the sweep; the final exit status surfaces it.
  if ! PR="$pr" bash "$here/approve-if-reviewer-hold-clear.sh"; then
    echo "sweep: PR #${pr} could not be evaluated" >&2
    status=1
  fi
  # The gate is a separate verdict, so it runs even when the approval failed. A missing
  # head is skipped loudly: a status on the wrong sha is worse than none.
  if [[ -z "$head_sha" ]]; then
    echo "::warning::sweep-reviewer-holds: PR #${pr} reported no head sha; its review gate is not re-evaluated" >&2
    status=1
  elif ! PR="$pr" REPORT_SHA="$head_sha" \
    SEVERITY_CONFIG="$severity_config" \
    UNREVIEWED_STATE=failure \
    bash "$here/../reviewer/review-findings-gate.sh"; then
    echo "sweep: PR #${pr} review gate could not be re-evaluated" >&2
    status=1
  fi
  # Every readiness question lives in the dispatcher; this loop only offers it the PR.
  if [[ -n "${REVIEW_WORKFLOW:-}" ]] &&
    ! PR="$pr" SEVERITY_CONFIG="$severity_config" \
      bash "$here/../reviewer/dispatch-delta-review.sh"; then
    echo "sweep: PR #${pr} accumulated review could not be evaluated" >&2
    status=1
  fi
  echo "::endgroup::"
done

exit "$status"
