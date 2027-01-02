#!/usr/bin/env bash
# Ask for the ACCUMULATED review of every open pull request whose head is $SHA,
# the moment that head's checks finish.
#
# PROBLEM CLASS — a merge gate that waits on a TIMER rather than on the condition
# it gates.
#
# This script only SELECTS; every readiness question stays in dispatch-delta-review.sh.
#
# Env: GH_TOKEN, GH_REPO (owner/name), SHA. REVIEW_WORKFLOW and
#      MAX_DELTA_REVIEWS_PER_PR enable the read, as they do for the sweep.
set -euo pipefail

: "${GH_REPO:?GH_REPO required}"
: "${SHA:?SHA required — the head the completed checks ran on}"
: "${REVIEW_WORKFLOW:?REVIEW_WORKFLOW required — the caller workflow file the dispatch starts}"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
severity_config="$(cd "$here/../.." && pwd)/config/review-severities.json"

# GitHub keeps a commit associated with its pull request forever, so compare the head.
associated="$(gh api "repos/${GH_REPO}/commits/${SHA}/pulls" --paginate)"
pr_numbers="$(
  jq -r --arg sha "$SHA" '.[]
    | select(.state == "open")
    | select(.draft == false)
    | select(.user.type != "Bot")
    | select(.head.sha == $sha)
    | .number' <<<"$associated"
)"
prs=()
if [[ -n "$pr_numbers" ]]; then
  mapfile -t prs <<<"$pr_numbers"
fi
if [[ "${#prs[@]}" -eq 0 ]]; then
  echo "no open pull request is headed by ${SHA:0:7}; no accumulated review asked for" >&2
  exit 0
fi

status=0
for pr in "${prs[@]}"; do
  echo "::group::PR #${pr}"
  # One failure must not stop the rest, but the run must still go red.
  if ! PR="$pr" SEVERITY_CONFIG="$severity_config" \
    bash "$here/../reviewer/dispatch-delta-review.sh"; then
    echo "dispatch-delta-review-for-sha: PR #${pr} accumulated review could not be evaluated" >&2
    status=1
  fi
  echo "::endgroup::"
done

exit "$status"
