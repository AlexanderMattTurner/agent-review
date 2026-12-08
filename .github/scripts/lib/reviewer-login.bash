# shellcheck shell=bash
# One source of truth for "is this review / thread / comment the automated
# reviewer's?", the identity predicate several scripts key their safety on.
#
# PROBLEM CLASS — two API dialects spell the same bot two ways. REST returns
# `github-actions[bot]`; GraphQL returns `github-actions`. A filter that matches
# nothing does not fail loudly: it answers "no reviewer thread" or "no live hold".
#
# Usage:
#   source "$SCRIPT_DIR/lib/reviewer-login.bash"
#   reviewer_login_init
#   … --jq "[.data.…nodes[] | ${REVIEWER_MATCH_THREAD_ROOT}] | length"

[[ -n "${_REVIEWER_LOGIN_SOURCED:-}" ]] && return 0
_REVIEWER_LOGIN_SOURCED=1

# login_bare_jq <jq-path> — a jq expression reducing the login at <jq-path> to
# the one spelling both dialects agree on: `[bot]` stripped and case folded. A
# null login becomes "", which never equals a real login.
login_bare_jq() {
  local login_path="${1:?login_bare_jq: a jq path to the login is required}"
  printf '%s' "(((${login_path}) // \"\") | ascii_downcase | sub(\"\\\\[bot\\\\]\$\"; \"\"))"
}

# reviewer_login_select <jq-path> — a jq `select(…)` that keeps only the elements
# whose login at <jq-path> is the reviewer's, in either dialect's spelling.
reviewer_login_select() {
  local login_path="${1:?reviewer_login_select: a jq path to the login is required}"
  printf '%s' "select($(login_bare_jq "$login_path") == $(login_bare_jq env.REVIEWER_LOGIN_BARE))"
}

# reviewer_login_init — set and export REVIEWER_LOGIN / REVIEWER_LOGIN_BARE from
# the caller's environment (default: the GITHUB_TOKEN identity every reviewer
# script posts under), then define the three select clauses in use.
reviewer_login_init() {
  REVIEWER_LOGIN="${REVIEWER_LOGIN:-github-actions[bot]}"
  REVIEWER_LOGIN_BARE="${REVIEWER_LOGIN%'[bot]'}"
  export REVIEWER_LOGIN REVIEWER_LOGIN_BARE

  # GraphQL review / comment node.
  REVIEWER_MATCH_AUTHOR="$(reviewer_login_select .author.login)"
  # GraphQL review THREAD: the root comment's author owns the thread.
  REVIEWER_MATCH_THREAD_ROOT="$(reviewer_login_select .comments.nodes[0].author.login)"
  # REST review object.
  REVIEWER_MATCH_USER="$(reviewer_login_select .user.login)"
  export REVIEWER_MATCH_AUTHOR REVIEWER_MATCH_THREAD_ROOT REVIEWER_MATCH_USER
}
