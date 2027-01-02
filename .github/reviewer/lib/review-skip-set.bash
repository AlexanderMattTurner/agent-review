# shellcheck shell=bash
# Contract: sourced into strict-mode (set -euo pipefail) callers; do not re-set shell options.
#
# PROBLEM CLASS — a merge gate that waits for a review nothing will ever post.
#
# THE SET IS EMPTY BY DEFAULT: the title arm keys on text the AUTHOR writes.

# shellcheck source=.github/reviewer/lib-ci-retry.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib-ci-retry.sh"

# Inside `: "${VAR:='[...]'}"` the inner quotes are literal, and jq rejects them.
if [[ -z "${REVIEW_SKIP_TYPES:-}" ]]; then
  REVIEW_SKIP_TYPES='[]'
fi
: "${REVIEW_SKIP_BOT_AUTHORS:=false}"
: "${REVIEW_LABEL:=needs-auto-review}"

# The types are spliced into a jq program.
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

# pr_review_is_skipped <owner> <name> <pr>
pr_review_is_skipped() {
  local owner="$1" name="$2" pr="$3" verdict program
  [[ "$REVIEW_SKIP_BOT_AUTHORS" == true || "$REVIEW_SKIP_TYPES" != "[]" ]] || return 1
  # The flag goes in BARE: the quoted STRING "false" is truthy in jq. The LABEL is
  # read from `env`, because a `"` in it would reshape the predicate.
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
