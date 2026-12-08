#!/usr/bin/env bash
# Arm a pull request's merge as the merge-bot GitHub App, so the App authors the
# merge commit instead of a person.
#
# PROBLEM CLASS — GitHub stamps a merge commit with the "last known timezone" of
# whoever armed the merge, which publishes a person's UTC offset in the history.
# An App has no timezone, so its merges carry +0000. An App's merge also starts
# the push workflows, which a merge armed with GITHUB_TOKEN does not.
#
# The script reads the pull request's STATE, not the event that started the run.
# merge-bot.yaml runs on `workflow_run`, and the trigger run's own data belongs
# to the pull request author. Two states lead to an arming:
#   * a person armed auto-merge: the App takes the arming over and keeps the
#     person's merge method, title and body;
#   * the `merge-bot` label is on the pull request and auto-merge is off: the App
#     arms from scratch, if the person who added the label last may merge.
#
# Env: GH_TOKEN (the App's token), GH_REPO, PR_NUMBER, BOT_LOGIN (the App's REST
# login, `<slug>[bot]`), LABEL_ADDER (who added the `merge-bot` label last;
# empty when the label is absent).
set -euo pipefail

: "${GH_REPO:?GH_REPO required}"
: "${PR_NUMBER:?PR_NUMBER required}"
: "${BOT_LOGIN:?BOT_LOGIN required}"
LABEL_ADDER="${LABEL_ADDER:-}"

read_pr() { gh api "repos/${GH_REPO}/pulls/${PR_NUMBER}"; }

pr="$(read_pr)"
if [[ "$(jq -r '.state' <<<"$pr")" != "open" ]]; then
  echo "PR #${PR_NUMBER} is not open; nothing to arm."
  exit 0
fi

armed_by="$(jq -r '.auto_merge.enabled_by.login // ""' <<<"$pr")"
if [[ "$armed_by" == "$BOT_LOGIN" ]]; then
  echo "PR #${PR_NUMBER} is already armed by ${BOT_LOGIN}."
  exit 0
fi

merge_args=(--auto)
armed_by_type="$(jq -r '.auto_merge.enabled_by.type // ""' <<<"$pr")"
if [[ -n "$armed_by" && "$armed_by_type" != "User" ]]; then
  echo "PR #${PR_NUMBER} is armed by ${armed_by}, a ${armed_by_type} account; leaving that arming alone."
  exit 0
fi
if [[ -n "$armed_by" ]]; then
  # A person who may merge armed this PR, so the App takes it over with their
  # choices kept. REST spells the method as the flag does.
  merge_args+=("--$(jq -r '.auto_merge.merge_method' <<<"$pr")")
  # null means "GitHub's default"; an empty string is a body the person cleared.
  if jq -e '.auto_merge.commit_title != null' <<<"$pr" >/dev/null; then
    merge_args+=(--subject "$(jq -r '.auto_merge.commit_title' <<<"$pr")")
  fi
  if jq -e '.auto_merge.commit_message != null' <<<"$pr" >/dev/null; then
    merge_args+=(--body "$(jq -r '.auto_merge.commit_message' <<<"$pr")")
  fi
  gh pr merge "$PR_NUMBER" --disable-auto
elif [[ -n "$LABEL_ADDER" ]]; then
  # A triage-role user may add a label, and that role may not merge. Only a
  # person who could merge by hand may arm from scratch.
  permission="$(gh api "repos/${GH_REPO}/collaborators/${LABEL_ADDER}/permission" | jq -r '.permission')"
  if [[ "$permission" != "admin" && "$permission" != "write" ]]; then
    echo "::error::${LABEL_ADDER} has '${permission}' access to ${GH_REPO}, which cannot merge; not arming PR #${PR_NUMBER}."
    exit 1
  fi
  merge_args+=("--$(gh repo view "$GH_REPO" --json mergeCommitAllowed,squashMergeAllowed,rebaseMergeAllowed | jq -r '
    if .mergeCommitAllowed then "merge" elif .squashMergeAllowed then "squash"
    elif .rebaseMergeAllowed then "rebase" else error("the repository allows no merge method") end')")
else
  echo "Auto-merge on PR #${PR_NUMBER} is off and the merge-bot label is absent; nothing to arm."
  exit 0
fi

# The read-back below is the verdict, so a refusal here is reported, not fatal.
if ! gh pr merge "$PR_NUMBER" "${merge_args[@]}"; then
  echo "::warning::gh pr merge exited non-zero on PR #${PR_NUMBER}; reading the PR back." >&2
fi

pr="$(read_pr)"
if [[ "$(jq -r '.merged' <<<"$pr")" == "true" ]]; then
  echo "PR #${PR_NUMBER} merged."
  exit 0
fi
if [[ "$(jq -r '.auto_merge.enabled_by.login // ""' <<<"$pr")" == "$BOT_LOGIN" ]]; then
  echo "PR #${PR_NUMBER} is armed by ${BOT_LOGIN}. The required checks still gate the merge."
  exit 0
fi
now_off=""
[[ -z "$armed_by" ]] || now_off=" ${armed_by} had armed its auto-merge, which is now OFF: arm it again by hand."
echo "::error::PR #${PR_NUMBER} is not armed by ${BOT_LOGIN}.${now_off} Read the gh error above. The usual causes: 'Allow auto-merge' is off in the settings of ${GH_REPO}, or the App lacks contents, pull requests or workflows write access there."
exit 1
