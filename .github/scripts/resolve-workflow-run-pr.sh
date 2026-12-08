#!/usr/bin/env bash
# Find the open pull request that a `workflow_run` event is about, and read its
# state from the GitHub API. Writes the answer to GITHUB_OUTPUT.
#
# PROBLEM CLASS — a privileged run that trusts what the run that started it says.
# A pull request author writes the trigger workflow in their own branch, so its
# name, title, artifacts, logs and outputs are theirs. This script reads only the
# three fields GitHub sets on the event (head sha, head branch, head repository),
# and asks the API for the rest. `workflow_run.pull_requests` is empty for a
# fork's pull request, so the lookup goes through `pulls?head=<owner>:<branch>`.
#
# A head that moved since the trigger ran is STALE: this run exits 0 with
# found=false, and the run that the newer push starts answers for the new head.
#
# Env: GH_TOKEN, REPO (owner/name of the base), and either PR_NUMBER (a dispatch
# names its pull request, whose live head is used) or RUN_HEAD_SHA,
# RUN_HEAD_BRANCH and RUN_HEAD_REPO. Optional: PR_STATE (open, the default, or
# closed), LABEL (a label name; when the pull request carries it, report who
# added it last and when).
# Outputs: found, pr, head_sha, head_ref, head_repo, draft, author_type,
# author_association, labels (a JSON array), closed_at, label_added_at,
# label_added_by. On found=false only `found` and `labels=[]` are written.
set -euo pipefail

# shellcheck source=.github/scripts/lib-ci-retry.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib-ci-retry.sh"

: "${REPO:?REPO (owner/name) required}"
: "${GITHUB_OUTPUT:?GITHUB_OUTPUT required}"
PR_STATE="${PR_STATE:-open}"
LABEL="${LABEL:-}"
case "$PR_STATE" in
open | closed) ;;
*)
  echo "::error::PR_STATE must be open or closed, not '${PR_STATE}'" >&2
  exit 1
  ;;
esac

# A value with a newline in it could write a second `key=value` line, so it
# stops the run instead.
out() {
  if [[ "$2" == *$'\n'* ]]; then
    echo "::error::the API returned a ${1} with a newline in it; refusing to write it as an output" >&2
    exit 1
  fi
  printf '%s=%s\n' "$1" "$2" >>"$GITHUB_OUTPUT"
}

none() {
  out found false
  out labels '[]'
  echo "::notice::$1"
  exit 0
}

if [[ -n "${PR_NUMBER:-}" ]]; then
  [[ "$PR_NUMBER" =~ ^[1-9][0-9]{0,9}$ ]] || {
    echo "::error::PR_NUMBER must be a pull request number, not '${PR_NUMBER}'" >&2
    exit 1
  }
  pr_json="$(retry_stdout gh api "repos/${REPO}/pulls/${PR_NUMBER}")"
  state="$(jq -r '.state' <<<"$pr_json")"
  [[ "$state" == "$PR_STATE" ]] ||
    none "${REPO}#${PR_NUMBER} is ${state}, not ${PR_STATE}; nothing to do"
else
  : "${RUN_HEAD_SHA:?RUN_HEAD_SHA required (github.event.workflow_run.head_sha)}"
  : "${RUN_HEAD_BRANCH:?RUN_HEAD_BRANCH required (github.event.workflow_run.head_branch)}"
  [[ "$RUN_HEAD_SHA" =~ ^[0-9a-f]{40}$ ]] || {
    echo "::error::RUN_HEAD_SHA must be a 40-character commit sha, not '${RUN_HEAD_SHA}'" >&2
    exit 1
  }
  # GitHub sends no head repository once a fork is deleted, and such a pull
  # request has no head left to read.
  [[ -n "${RUN_HEAD_REPO:-}" ]] ||
    none "the triggering run names no head repository (a deleted fork); nothing to read"
  # `-X GET` sends each `-f` as an encoded query parameter, so a branch name with
  # `&` or `#` in it stays one value.
  list="$(retry_stdout gh api -X GET "repos/${REPO}/pulls" \
    -f state="$PR_STATE" -f head="${RUN_HEAD_REPO%%/*}:${RUN_HEAD_BRANCH}" -f per_page=100)"
  matches="$(jq -c --arg sha "$RUN_HEAD_SHA" --arg repo "$RUN_HEAD_REPO" \
    '[.[] | select(.head.sha == $sha
                   and ((.head.repo.full_name // "") | ascii_downcase) == ($repo | ascii_downcase))]' <<<"$list")"
  # A branch can be closed as one pull request and opened again as another at the
  # same head. Among CLOSED ones the latest close is the event this run is for.
  if [[ "$PR_STATE" == "closed" ]]; then
    matches="$(jq -c 'sort_by(.closed_at // "") | .[-1:]' <<<"$matches")"
  fi
  case "$(jq 'length' <<<"$matches")" in
  0)
    if [[ "$(jq 'length' <<<"$list")" -gt 0 ]]; then
      none "${RUN_HEAD_REPO}:${RUN_HEAD_BRANCH} heads a pull request at $(jq -r '[.[].head.sha] | join(", ")' <<<"$list"), not ${RUN_HEAD_SHA}; the run for the newer head answers for it"
    fi
    none "no ${PR_STATE} pull request in ${REPO} has ${RUN_HEAD_REPO}:${RUN_HEAD_BRANCH} at ${RUN_HEAD_SHA} as its head"
    ;;
  1) pr_json="$(jq -c '.[0]' <<<"$matches")" ;;
  *)
    # One head, several pull requests (one branch proposed to two bases). A
    # verdict for one would land on the sha both share, so refuse rather than pick.
    echo "::error::${RUN_HEAD_REPO}:${RUN_HEAD_BRANCH} at ${RUN_HEAD_SHA} heads $(jq -r '[.[].number | "#\(.)"] | join(", ")' <<<"$matches") in ${REPO}; close all but one" >&2
    exit 1
    ;;
  esac
fi

pr="$(jq -r '.number' <<<"$pr_json")"
labels="$(jq -c '[.labels[]?.name]' <<<"$pr_json")"
out found true
out pr "$pr"
out head_sha "$(jq -r '.head.sha' <<<"$pr_json")"
out head_ref "$(jq -r '.head.ref' <<<"$pr_json")"
out head_repo "$(jq -r '.head.repo.full_name // ""' <<<"$pr_json")"
out draft "$(jq -r '.draft // false' <<<"$pr_json")"
out author_type "$(jq -r '.user.type // ""' <<<"$pr_json")"
out author_association "$(jq -r '.author_association // ""' <<<"$pr_json")"
out labels "$labels"
out closed_at "$(jq -r '.closed_at // ""' <<<"$pr_json")"

added=""
if [[ -n "$LABEL" ]] && jq -e --arg l "$LABEL" 'index($l) != null' <<<"$labels" >/dev/null; then
  # Events come oldest first on every page, so the last line is the latest add.
  added="$(retry_stdout gh api --paginate "repos/${REPO}/issues/${pr}/events?per_page=100" \
    --jq '.[] | select(.event == "labeled" and .label.name == env.LABEL) | "\(.created_at) \(.actor.login // "")"')"
  added="${added##*$'\n'}"
  if [[ -z "$added" ]]; then
    echo "::warning::${REPO}#${pr} carries ${LABEL}, but no event says who added it" >&2
  fi
fi
out label_added_at "${added%% *}"
out label_added_by "${added#* }"
echo "resolved ${REPO}#${pr} at $(jq -r '.head.sha' <<<"$pr_json")"
