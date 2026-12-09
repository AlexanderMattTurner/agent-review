#!/usr/bin/env bash
# Post an approving review on a PR the Claude reviewer deliberately SKIPS — a
# bot author on a same-repo head, which is the whole skip set. No TITLE reaches
# this class: a title is author-written, so a title in the skip set would be an
# approval a pull request writes for itself.
#
# A skipped PR otherwise strands on both a review-required ruleset and the
# `Automated review posted` gate. This review, posted with GITHUB_TOKEN under the
# reviewer identity, satisfies both. The caller's job `if:` already decided the PR is
# in the skip set, and that job re-runs review-findings-gate.sh afterwards. An APPROVE
# can 422 here, so the post goes through the retry-as-COMMENT helper.
#
# Requires: gh authenticated (GH_TOKEN), GH_REPO, PR.
set -euo pipefail

# shellcheck source=.github/scripts/lib-post-review-with-retry.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib-post-review-with-retry.sh"
# AUTO_APPROVAL_MARKER has one definition shared with the read that recognizes it.
# shellcheck source=.github/reviewer/lib/pr-reviews.bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/../reviewer/lib" && pwd)/pr-reviews.bash"

: "${PR:?PR number required}"
: "${GH_REPO:?GH_REPO required}"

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
