#!/usr/bin/env bash
# Decide whether the Claude reviewer skips this pull request. A skip posts an approving
# review, so every field read here must be one the pull request cannot choose: not its
# title, and not its opener alone.
#
# SENDER_TYPE is the type of the account that fired this event. An author email is free to
# set, but a local commit cannot produce GitHub's own signature.
#
# An unmapped or unsigned commit, or an unreadable API, prints skip=false.
#
# Requires: gh authenticated (GH_TOKEN), GH_REPO, PR, PAYLOAD_SKIP (the event-payload half),
# SENDER_TYPE, GITHUB_OUTPUT.
set -euo pipefail

: "${PR:?PR number required}"
: "${GH_REPO:?GH_REPO required}"
: "${PAYLOAD_SKIP:?PAYLOAD_SKIP required}"
: "${SENDER_TYPE?SENDER_TYPE required — the type of the account that fired the event}"

emit() {
  echo "decision: $2" >&2
  echo "skip=$1" >>"$GITHUB_OUTPUT"
  exit 0
}

[[ "$PAYLOAD_SKIP" == "true" ]] ||
  emit false "the event payload puts this PR outside the skip class"

[[ "$SENDER_TYPE" == "Bot" ]] ||
  emit false "this event was fired by a ${SENDER_TYPE:-unknown} account, not a bot — this PR needs a real read"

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

# GitHub lists at most 250 commits of a pull request, so later ones would go unread.
[[ "$(wc -l <<<"$verdicts")" -lt 250 ]] ||
  emit false "$GH_REPO#$PR reaches GitHub's 250-commit list limit — reviewing rather than approving unread"

while IFS= read -r verdict; do
  [[ "$verdict" == "ok" ]] ||
    emit false "a commit on $GH_REPO#$PR is $verdict — this PR needs a real read"
done <<<"$verdicts"

emit true "every commit on $GH_REPO#$PR is bot-authored and signed by GitHub"
