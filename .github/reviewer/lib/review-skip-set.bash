# shellcheck shell=bash
# Contract: sourced into strict-mode (set -euo pipefail) callers; do not re-set shell options.
#
# PROBLEM CLASS — a merge gate that waits for a review nothing will ever post.
# A reviewer configured to skip some pull requests never reviews them, so a bare
# "wait for the first review" holds them pending forever. This file is the ONE
# definition of the skipped set.
#
# THE SET IS EMPTY BY DEFAULT. A waiver is a claim about the CONSUMER'S reviewer,
# not a judgement that the pull requests are safe, and the title arm keys on text
# the AUTHOR writes. A draft is never in the set: it is read on `ready_for_review`.

# shellcheck source=.github/reviewer/lib-ci-retry.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib-ci-retry.sh"

# The Conventional-Commit types the consumer's reviewer skips by title, as a
# JSON array; `!` and `(scope)` forms match too. Assigned in its own statement:
# inside `: "${VAR:='[...]'}"` the inner quotes are literal, and jq rejects it.
if [[ -z "${REVIEW_SKIP_TYPES:-}" ]]; then
  REVIEW_SKIP_TYPES='[]'
fi
# Whether the consumer's reviewer skips a BOT-authored pull request.
: "${REVIEW_SKIP_BOT_AUTHORS:=false}"
# The label that takes a pull request back out of the set (`review-label`).
: "${REVIEW_LABEL:=needs-auto-review}"

# The types are program TEXT, so a malformed value would reshape the predicate.
jq -e 'type == "array" and all(.[]; type == "string")' >/dev/null <<<"$REVIEW_SKIP_TYPES" || {
  echo "REVIEW_SKIP_TYPES must be a JSON array of strings, got: ${REVIEW_SKIP_TYPES}" >&2
  exit 1
}
case "$REVIEW_SKIP_BOT_AUTHORS" in
true | false) ;;
*)
  echo "REVIEW_SKIP_BOT_AUTHORS must be true or false, got: ${REVIEW_SKIP_BOT_AUTHORS}" >&2
  exit 1
  ;;
esac

# pr_review_is_skipped <owner> <name> <pr> — exit 0 when the consumer's reviewer
# owes this pull request no review. Reads the PR itself, not a webhook payload, so
# every event gets the same answer. An empty set answers with no API call.
pr_review_is_skipped() {
  local owner="$1" name="$2" pr="$3" verdict program
  [[ "$REVIEW_SKIP_BOT_AUTHORS" == true || "$REVIEW_SKIP_TYPES" != "[]" ]] || return 1
  # `gh api` passes no jq variables, so the validated type list and bot flag are
  # spliced in. The flag goes in BARE: the quoted STRING "false" is truthy in jq.
  # The LABEL is read from `env`, because a `"` in it would reshape the predicate.
  # shellcheck disable=SC2016
  program='(.title | ascii_downcase) as $title
    | if any(.labels[]?; .name == env.REVIEW_LABEL) then "reviewed"
      elif .user.type == "Bot" and '"$REVIEW_SKIP_BOT_AUTHORS"' then "skipped"
      elif any('"$REVIEW_SKIP_TYPES"'[]; . as $t | $title | test("^" + $t + "(\\(.*\\))?!?:")) then "skipped"
      else "reviewed"
      end'
  verdict="$(REVIEW_LABEL="$REVIEW_LABEL" retry_stdout gh api "repos/${owner}/${name}/pulls/${pr}" --jq "$program")"
  [[ "$verdict" == "skipped" ]]
}
