#!/usr/bin/env bash
# Fold the merge-delta reviewer's findings INTO the remerge-diff sticky comment as a
# delimited block ($STICKY_REVIEW_START..$STICKY_REVIEW_END), which remerge-diff-comment.sh
# preserves when it refreshes the deltas. The model's text derives from the untrusted
# merge delta, so it passes through the sanitizer before it reaches a posted comment.
# Advisory only: this posts a comment, never a REQUEST_CHANGES review.
#
# Runs whenever the prepare step SUCCEEDED, so the block stays truthful: merge-review.md
# present gives the findings, absent says the head has no hand-authored merge deltas.
#
# Fallback: with no remerge-diff comment (a fork PR, or a race), the review lives on its
# OWN sticky. A concern creates that fallback; a clean verdict only updates one.
#
# Requires: GH_TOKEN, GH_REPO, PR, PR_INPUT_DIR; node with the sanitizer on the
# module path.
set -euo pipefail

: "${PR:?PR number required}"
: "${GH_REPO:?GH_REPO required}"
: "${PR_INPUT_DIR:?PR_INPUT_DIR required}"

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/lib" && pwd)"
# shellcheck source=.github/scripts/lib/merge-delta-verdict.bash
source "${LIB_DIR}/merge-delta-verdict.bash"
# shellcheck source=.github/scripts/lib/sticky-comment.bash
source "${LIB_DIR}/sticky-comment.bash"

review="${PR_INPUT_DIR}/merge-review.md"

had_deltas=true
[[ -s "$review" ]] || had_deltas=false

block="$(mktemp)"
{
  printf '%s\n' "$STICKY_REVIEW_START"
  printf '## Merge-resolution review\n\n'
  if [[ "$had_deltas" == "true" ]]; then
    # Clean the model output before it reaches the comment: a `<!--` it echoed from the
    # merge deltas could otherwise close this block early with a forged $STICKY_REVIEW_END.
    node .github/reviewer/lib-model-text.mjs <"$review"
  else
    printf 'No merge-resolution deltas on the current head.\n'
  fi
  printf '\n<sub>Advisory review of this PR'\''s hand-authored merge-resolution deltas (git show --remerge-diff) — the one channel an evil merge can hide in. Non-blocking.</sub>\n'
  printf '%s\n' "$STICKY_REVIEW_END"
} >"$block"

# The shared predicate reads the verdict, so a review that quotes the all-clear among
# findings is a concern here, exactly as it is to the resolver's self-review.
is_concern=false
if [[ "$had_deltas" == "true" ]] && ! review_is_clean "$review"; then
  is_concern=true
fi

# Capture each listing on its own line so an auth/list failure is
# distinguishable from "no such comment" — masking both would double-post.
delta_list="$(sticky_comment_ids "$GH_REPO" "$PR" "$STICKY_DELTA_MARKER")"
delta_id="${delta_list%%$'\n'*}"

if [[ -n "$delta_id" ]]; then
  # $(cat) trims trailing blanks, so repeated refreshes never accumulate them.
  stripped="$(mktemp)"
  merged="$(mktemp)"
  gh api "repos/${GH_REPO}/issues/comments/${delta_id}" --jq .body |
    sticky_strip_review_block >"$stripped"
  {
    printf '%s\n\n' "$(cat "$stripped")"
    cat "$block"
  } >"$merged"
  gh api -X PATCH "repos/${GH_REPO}/issues/comments/${delta_id}" -F body=@"$merged" >/dev/null
  rm -f "$stripped" "$merged"

  # Delete any standalone review sticky, so the review shows in exactly one place.
  orphans="$(sticky_comment_ids "$GH_REPO" "$PR" "$STICKY_REVIEW_START")"
  while IFS= read -r orphan; do
    [[ -n "$orphan" ]] || continue
    gh api -X DELETE "repos/${GH_REPO}/issues/comments/${orphan}" >/dev/null
  done <<<"$orphans"
  rm -f "$block"
  exit 0
fi

review_list="$(sticky_comment_ids "$GH_REPO" "$PR" "$STICKY_REVIEW_START")"
existing="${review_list%%$'\n'*}"

if [[ -n "$existing" ]]; then
  gh api -X PATCH "repos/${GH_REPO}/issues/comments/${existing}" -F body=@"$block" >/dev/null
elif [[ "$is_concern" == "true" ]]; then
  gh api -X POST "repos/${GH_REPO}/issues/${PR}/comments" -F body=@"$block" >/dev/null
fi
rm -f "$block"
