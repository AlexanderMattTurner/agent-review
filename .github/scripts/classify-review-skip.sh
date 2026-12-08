#!/usr/bin/env bash
# Decide whether the Claude reviewer skips this pull request, by reading its
# COMMITS rather than the account that opened it.
#
# The skip class routes a pull request to auto-approve-skipped-pr.sh, which posts
# an approving review under the reviewer's identity. So every field the class
# reads must be one the pull request cannot choose. The pull request's TITLE is
# not, which is why no title reaches here. Nor is the OPENER on its own: the head
# branch of a same-repo bot pull request is pushable by any collaborator, and the
# caller re-runs this on `synchronize`, so a human commit pushed onto a
# dependabot branch would take the approval its opener bought.
#
# PAYLOAD_SKIP carries the pull-request half of the class (a same-repo,
# non-draft, bot-opened pull request). This adds two halves the PR cannot forge:
#   * the account that PUSHED the head is a bot. The repository activity log
#     records the pusher of each ref update, and no commit field can claim it.
#     The caller runs under `workflow_run`, whose `sender` is whoever fired the
#     trigger run, so the log is the only place this answer comes from.
#   * every commit on the pull request is authored by a bot account, carries a
#     signature GitHub verified, and was committed by `web-flow`, the account
#     GitHub signs its own server-side commits with. A commit's author is mapped
#     from its author EMAIL, which `git commit --author` sets to any bot's address.
#     A signature GitHub made itself is what a local commit cannot produce.
#
# Fails CLOSED — a head with no push in the log, a truncated commit list, an
# unmapped or unsigned commit, or an unreadable API all print skip=false, which buys a real review rather than an
# unread approval.
#
# Requires: gh authenticated (GH_TOKEN), GH_REPO, PR, PAYLOAD_SKIP, HEAD_SHA,
# HEAD_REF, GITHUB_OUTPUT.
set -euo pipefail

: "${PR:?PR number required}"
: "${GH_REPO:?GH_REPO required}"
: "${PAYLOAD_SKIP:?PAYLOAD_SKIP required}"
: "${HEAD_SHA:?HEAD_SHA required — the head the verdict is for}"
: "${HEAD_REF:?HEAD_REF required — the head branch, in this repository}"

emit() {
  echo "decision: $2" >&2
  echo "skip=$1" >>"$GITHUB_OUTPUT"
  exit 0
}

[[ "$PAYLOAD_SKIP" == "true" ]] ||
  emit false "the event payload puts this PR outside the skip class"

# The newest push that left the branch at HEAD_SHA. A head that the last 100
# pushes do not reach reads as no pusher, which is outside the class.
pusher_type="$(gh api -X GET "repos/$GH_REPO/activity" \
  -f ref="refs/heads/$HEAD_REF" -f per_page=100 \
  --jq '[.[] | select(.after == env.HEAD_SHA)] | first | .actor.type // ""')" ||
  emit false "could not read who pushed $HEAD_REF — reviewing rather than approving unread"

[[ "$pusher_type" == "Bot" ]] ||
  emit false "the head $HEAD_SHA was pushed by ${pusher_type:-no account the activity log names}, not a bot — this PR needs a real read"

# --paginate walks past the 250-commit cap the `pulls/N/commits` list carries, so
# a long PR is answered rather than silently truncated to its first page.
# One verdict per commit: `ok`, or the first reason it is outside the class.
verdicts="$(gh api --paginate "repos/$GH_REPO/pulls/$PR/commits" \
  --jq '.[] | if (.author.type // "unmapped") != "Bot"
              then "authored by \(.author.type // "an unmapped account"), not a bot"
              elif .commit.verification.verified != true
              then "not signed with a signature GitHub verified"
              elif (.committer.login // "") != "web-flow"
              then "committed by \(.committer.login // "an unmapped account"), not signed by GitHub"
              else "ok" end')" ||
  emit false "could not read $GH_REPO#$PR's commits — reviewing rather than approving unread"

[[ -n "$verdicts" ]] ||
  emit false "$GH_REPO#$PR reported no commits — reviewing rather than approving unread"

while IFS= read -r verdict; do
  [[ "$verdict" == "ok" ]] ||
    emit false "a commit on $GH_REPO#$PR is $verdict — this PR needs a real read"
done <<<"$verdicts"

emit true "every commit on $GH_REPO#$PR is bot-authored and signed by GitHub"
