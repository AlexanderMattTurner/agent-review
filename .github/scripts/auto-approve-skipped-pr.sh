#!/usr/bin/env bash
# Post an approving review on a PR the Claude reviewer deliberately SKIPS — a
# bot author on a same-repo head, which is the whole skip set. No TITLE reaches
# this class: a title is author-written, so a title in the skip set would be an
# approval a pull request writes for itself.
#
# A review-required ruleset needs an approving review, and the `Automated review
# posted` gate needs a review by the reviewer with a body. A skipped PR gets
# neither, so it strands on both. This review supplies both at once, because it
# posts with GITHUB_TOKEN and so carries the reviewer identity the gate
# counts. The caller (claude-review.yaml's `auto_approve_skipped` job `if:`) has
# already decided this PR is in the skip set, and that job re-runs
# review-findings-gate.sh afterwards to post the cleared verdict on the head.
#
# The post goes through the shared retry-as-COMMENT helper
# (lib-post-review-with-retry.sh), because an APPROVE can 422 here the same way
# it does in the reviewer's post-pr-review.sh.
#
# It approves each head ONCE. The caller runs on every trigger of a skipped PR,
# a label or a review included, and each run would otherwise add one more
# approval to the same head.
#
# Requires: gh authenticated (GH_TOKEN), GH_REPO, PR, HEAD_SHA.
set -euo pipefail

# shellcheck source=.github/scripts/lib-post-review-with-retry.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib-post-review-with-retry.sh"
# AUTO_APPROVAL_MARKER, so the string this review is recognized by has one
# definition shared with the read that recognizes it.
# shellcheck source=.github/reviewer/lib/pr-reviews.bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/../reviewer/lib" && pwd)/pr-reviews.bash"

: "${PR:?PR number required}"
: "${GH_REPO:?GH_REPO required}"
: "${HEAD_SHA:?HEAD_SHA required — the head this approval is for}"

# A dismissed approval reads DISMISSED, so a push that dismissed it re-approves.
export REVIEWER_LOGIN_BARE="${REVIEWER_LOGIN_BARE:-github-actions}"
approved="$(reviewer_reviews_ndjson "${GH_REPO%%/*}" "${GH_REPO##*/}" "$PR" |
  jq -rs --arg sha "$HEAD_SHA" --arg marker "$AUTO_APPROVAL_MARKER" \
    'any(.[]; .state == "APPROVED" and .reviewedSha == $sha and ((.body // "") | contains($marker)))')"
if [[ "$approved" == "true" ]]; then
  echo "${GH_REPO}#${PR} already carries this approval on ${HEAD_SHA}."
  exit 0
fi

# The marker is what keeps this approval from spending the PR's one whole-diff
# read: without it the reviewer's own decide step reads this back as "already
# reviewed", and the `needs-auto-review` label below buys a run that reviews
# nothing.
BODY="${AUTO_APPROVAL_MARKER}
Automated approval: this PR type isn't Claude-reviewed (bot-authored), so it's approved here to satisfy a review-required ruleset. Add the \`needs-auto-review\` label to have Claude review it anyway."

payload="$(mktemp)"
fallback="$(mktemp)"
trap 'rm -f "$payload" "$fallback"' EXIT
jq -n --arg body "$BODY" '{event: "APPROVE", body: $body}' >"$payload"
printf '%s\n' "$BODY" >"$fallback"

post_review_with_retry "$PR" "$payload" "$fallback"
