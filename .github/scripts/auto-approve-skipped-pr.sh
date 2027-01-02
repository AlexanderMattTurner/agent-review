#!/usr/bin/env bash
# Post an approving review on a PR the Claude reviewer deliberately SKIPS: a bot author
# on a same-repo head. The caller's job `if:` already decided the PR is in the skip set.
#
# It satisfies a review-required ruleset and the `Automated review posted` gate.
#
# Requires: gh authenticated (GH_TOKEN), GH_REPO, PR.
set -euo pipefail

# shellcheck source=.github/scripts/lib-post-review-with-retry.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib-post-review-with-retry.sh"
# shellcheck source=.github/reviewer/lib/pr-reviews.bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/../reviewer/lib" && pwd)/pr-reviews.bash"

: "${PR:?PR number required}"
: "${GH_REPO:?GH_REPO required}"

# Without the marker the reviewer's decide step reads this approval as "already
# reviewed", and the `needs-auto-review` label buys a run that reviews nothing.
BODY="${AUTO_APPROVAL_MARKER}
Automated approval: this PR type isn't Claude-reviewed (bot-authored), so it's approved here to satisfy a review-required ruleset. Add the \`needs-auto-review\` label to have Claude review it anyway."

payload="$(mktemp)"
fallback="$(mktemp)"
trap 'rm -f "$payload" "$fallback"' EXIT
jq -n --arg body "$BODY" '{event: "APPROVE", body: $body}' >"$payload"
printf '%s\n' "$BODY" >"$fallback"

post_review_with_retry "$PR" "$payload" "$fallback"
