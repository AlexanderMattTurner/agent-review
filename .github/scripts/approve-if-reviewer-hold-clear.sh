#!/usr/bin/env bash
# Approve the PR when the automated reviewer's hold is fully cleared, so the
# APPROVE supersedes the hold and satisfies a review-required ruleset. It reads
# the CURRENT state alone, so claude-reviewer-hold-clear.yaml's sweep can run it.
#
# Approves ONLY when the reviewer's LATEST review is a live hold (CHANGES_REQUESTED
# or COMMENTED), no reviewer thread still holds (REVIEW_THREAD_CLEARED), that hold
# opened at least one thread, and one of those is REVIEW_THREAD_SETTLED.
#
# Env: the GH_TOKEN_* ladder rungs (see lib/github-token-ladder.bash), GH_REPO
# (owner/name), PR; REVIEWER_LOGIN optional.
set -euo pipefail

: "${GH_REPO:?GH_REPO required}"
: "${PR:?PR number required}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/github-token-ladder.bash disable=SC1091
source "$SCRIPT_DIR/lib/github-token-ladder.bash"

# Pick a credential with quota before the first call. Red only once EVERY rung
# is spent: nothing left anywhere is a blocker a human has to clear.
GH_TOKEN="$(github_token_with_quota)" || {
  echo "every configured GitHub credential is out of API quota; cannot read this PR's review state, so the reviewer's hold is left in place. Re-run once quota resets, or provision another TEMPLATE_SYNC_TOKEN." >&2
  exit 1
}
export GH_TOKEN
# shellcheck source=lib/reviewer-login.bash disable=SC1091
source "$SCRIPT_DIR/lib/reviewer-login.bash"
reviewer_login_init
# shellcheck source=../reviewer/lib/review-threads.bash disable=SC1091
source "$SCRIPT_DIR/../reviewer/lib/review-threads.bash"

owner="${GH_REPO%%/*}"
name="${GH_REPO##*/}"

# The reviewer's latest real review and the one before it, over every page. A
# body-less review is GitHub's wrapper around a standalone review comment.
# shellcheck disable=SC2016 # GraphQL query + jq program are literal, not shell
reviews_query='query($owner: String!, $name: String!, $pr: Int!, $endCursor: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $pr) {
      reviews(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes { databaseId author { login } state body submittedAt }
      }
    }
  }
}'
latest_review="$(gh api graphql --paginate \
  -f query="$reviews_query" -f owner="$owner" -f name="$name" -F pr="$PR" \
  --jq ".data.repository.pullRequest.reviews.nodes[]
        | ${REVIEWER_MATCH_AUTHOR}
        | select((.body // \"\") != \"\")
        | {state, submittedAt}" |
  jq -cs 'sort_by(.submittedAt) as $r
          | if ($r | length) == 0 then {state: "", submittedAt: "", cycleStart: ""}
            else $r[-1] + {cycleStart: (if ($r | length) > 1 then $r[-2].submittedAt else "" end)}
            end')"
latest_state="$(jq -r '.state' <<<"$latest_review")"

if [[ "$latest_state" != "CHANGES_REQUESTED" && "$latest_state" != "COMMENTED" ]]; then
  echo "reviewer's latest review is '${latest_state:-<none>}' — no live hold to clear; nothing to do" >&2
  exit 0
fi

# HOLD_SINCE names the hold this run may clear. CYCLE_START, the review before it,
# scopes the thread counts below to that hold's cycle; jq reads it from env.
HOLD_SINCE="$(jq -r '.submittedAt // ""' <<<"$latest_review")"
CYCLE_START="$(jq -r '.cycleStart // ""' <<<"$latest_review")"
export CYCLE_START
if [[ -z "$HOLD_SINCE" || "$HOLD_SINCE" == "null" ]]; then
  echo "the reviewer's ${latest_state} review carries no submittedAt, so no thread can be scoped to it; the hold stays in place." >&2
  exit 1
fi

# A thread belongs to the current hold when the review that opened its root
# comment came AFTER the previous real review. The hold itself is the wrong
# boundary: the degraded path posts its finding comments before its review. The root
# comment's createdAt is no boundary either: a comment drafted into a pending review is
# created BEFORE that review is submitted.
thread_in_hold='((.comments.nodes[0].pullRequestReview.submittedAt // "") > env.CYCLE_START)'

# `unresolved` spans the whole PR; the other two are scoped to this hold.
# shellcheck disable=SC2016 # jq program is literal, not shell ($p is a jq var)
counts="$(fetch_review_threads "$owner" "$name" "$PR" \
  "[.[] | ${REVIEWER_MATCH_THREAD_ROOT}]
        | {unresolved: (map(select(${REVIEW_THREAD_CLEARED} | not)) | length),
           in_hold: (map(select(${thread_in_hold})) | length),
           settled_in_hold: (map(select(${thread_in_hold} and ${REVIEW_THREAD_SETTLED})) | length)}" |
  jq -s 'reduce .[] as $p ({unresolved: 0, in_hold: 0, settled_in_hold: 0};
           {unresolved: (.unresolved + $p.unresolved), in_hold: (.in_hold + $p.in_hold),
            settled_in_hold: (.settled_in_hold + $p.settled_in_hold)})')"
unresolved="$(jq -r '.unresolved' <<<"$counts")"
in_hold="$(jq -r '.in_hold' <<<"$counts")"
settled_in_hold="$(jq -r '.settled_in_hold' <<<"$counts")"

if [[ "${unresolved:-0}" -ne 0 ]]; then
  echo "${unresolved} reviewer thread(s) still hold; not approving" >&2
  exit 0
fi

# INVARIANT — an approval needs a settled thread FROM THIS HOLD to rest on. A
# thread-less hold clears on the reviewer's own re-review instead.
if [[ "${in_hold:-0}" -eq 0 ]]; then
  echo "the reviewer's latest hold (${latest_state} at ${HOLD_SINCE}) opened no thread, so no resolution signal exists; a thread-less hold clears on the reviewer's own re-review" >&2
  exit 0
fi

# INVARIANT — this refusal is what keeps a silent Resolve click from clearing the
# hold: a thread settles only with a written reply.
if [[ "${settled_in_hold:-0}" -eq 0 ]]; then
  echo "no thread from the reviewer's latest hold on PR #${PR} was both resolved and replied to; the hold stays until somebody replies with a verdict and resolves one, or the reviewer re-reviews" >&2
  exit 0
fi

cleared_by="every review conversation from the automated reviewer has been resolved, and one that its latest hold opened carries a written reply"

# Dismiss the REVIEWER'S OWN stale CHANGES_REQUESTED, the fallback when the
# approval was structurally refused. Dismissal needs write access, not another
# actor, so it works for GITHUB_TOKEN too. Filtering on the reviewer's login
# keeps a HUMAN's CHANGES_REQUESTED out, and a re-run finds nothing to dismiss.
dismiss_stale_hold() {
  local reason="$1" review_id dismiss_err
  # The most recent CHANGES_REQUESTED, NOT the latest review: a later COMMENTED
  # review does not clear it.
  review_id="$(gh api graphql --paginate \
    -f query="$reviews_query" -f owner="$owner" -f name="$name" -F pr="$PR" \
    --jq ".data.repository.pullRequest.reviews.nodes[]
          | ${REVIEWER_MATCH_AUTHOR}
          | select(.state == \"CHANGES_REQUESTED\")
          | {databaseId, submittedAt}" |
    jq -rs 'if length == 0 then "" else (sort_by(.submittedAt) | last | .databaseId) end')"

  if [[ -z "$review_id" ]]; then
    echo "no active CHANGES_REQUESTED from ${REVIEWER_LOGIN} to dismiss — its hold was a COMMENTED review, which does not block a merge." >&2
    return 0
  fi

  # A failed dismissal is NOT structural, so it is a real error.
  if ! dismiss_err="$(gh api --method PUT \
    "repos/${GH_REPO}/pulls/${PR}/reviews/${review_id}/dismissals" \
    -f message="$reason" -f event=DISMISS 2>&1)"; then
    echo "failed to dismiss the reviewer's stale hold (review ${review_id}): ${dismiss_err}" >&2
    return 1
  fi
  echo "dismissed the reviewer's stale CHANGES_REQUESTED (review ${review_id}) — ${reason}" >&2
}
# Two refusals are STRUCTURAL, so failing on them would red every cleared PR
# forever: GitHub bars an Actions token from approving, and refuses an approval
# of a PR the token's own actor authored. Stand down LOUDLY on both; any OTHER
# failure exits non-zero.
approve_err=""
if ! approve_err="$(gh pr review "$PR" --repo "$GH_REPO" --approve --body \
  "Automated approval: ${cleared_by}, so this satisfies the review-required ruleset. Re-request review if a human should take a closer look." 2>&1)"; then
  if [[ "$approve_err" == *"not permitted to approve pull requests"* ]]; then
    echo "hold is clear, but this token cannot approve: GitHub blocks approvals from GitHub Actions." >&2
    dismiss_stale_hold "${cleared_by}, so this hold no longer reflects the pull request's state." || exit 1
    exit 0
  fi
  if [[ "$approve_err" == *"Can not approve your own pull request"* ]]; then
    echo "hold is clear, but this token's actor authored PR #${PR}, and GitHub refuses a self-approval." >&2
    dismiss_stale_hold "${cleared_by}, so this hold no longer reflects the pull request's state." || exit 1
    exit 0
  fi
  echo "failed to post the clearing approval: ${approve_err}" >&2
  exit 1
fi
echo "${cleared_by} and reviewer was holding (${latest_state}); approved to satisfy the review gate" >&2
