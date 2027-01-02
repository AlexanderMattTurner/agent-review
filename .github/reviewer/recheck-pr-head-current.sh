#!/usr/bin/env bash
# A review job's last look before the paid model read: is the head this run was
# dispatched for still the PR's live head? Emits stale=true/false to GITHUB_OUTPUT.
# A moved head has its own synchronize run, which owns the read.
#
# Fails toward REVIEWING: an unanswerable query emits stale=false, because a lost read
# is worse than one duplicate.
#
# Env: GH_TOKEN, REPO, PR, EVENT_HEAD_SHA.
set -euo pipefail

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.github/reviewer/lib-ci-retry.sh
source "$_SCRIPT_DIR/lib-ci-retry.sh"
REPO="${REPO:?REPO (owner/name) required}"
PR="${PR:?PR (number) required}"
EVENT_HEAD_SHA="${EVENT_HEAD_SHA:?EVENT_HEAD_SHA required}"

emit() {
  # $1 stale, $2 reason
  echo "stale=$1" >>"$GITHUB_OUTPUT"
  echo "head-check: stale=$1 ($2)"
}

live_rc=0
# `gh pr view` uses GraphQL, whose budget is apart from the REST one.
live="$(retry_stdout gh pr view "$PR" --repo "$REPO" --json headRefOid --jq .headRefOid)" || live_rc=$?
if [[ "$live_rc" -ne 0 ]]; then
  emit false "could not read $REPO#$PR's live head (exhausted the retry ladder, rc=$live_rc) — reviewing rather than risking a read the PR still owes"
elif [[ -z "$live" ]]; then
  emit false "the live-head read succeeded but returned nothing — reviewing rather than risking a read the PR still owes"
elif [[ "$live" != "$EVENT_HEAD_SHA" ]]; then
  emit true "the head moved ($EVENT_HEAD_SHA -> $live) — the synchronize run queued behind this group reviews the live head"
else
  emit false "$EVENT_HEAD_SHA is still the live head"
fi
