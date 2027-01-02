# shellcheck shell=bash
# Whether a review, thread or comment is the automated reviewer's.
#
# PROBLEM CLASS — two API dialects spell the same bot two ways. REST returns
# `github-actions[bot]`; GraphQL returns `github-actions`. A filter that matches
# nothing does not fail loudly.
#
# Call reviewer_login_init first.

[[ -n "${_REVIEWER_LOGIN_SOURCED:-}" ]] && return 0
_REVIEWER_LOGIN_SOURCED=1

# login_bare_jq <jq-path> — a null login becomes "", which never equals a real login.
login_bare_jq() {
  local login_path="${1:?login_bare_jq: a jq path to the login is required}"
  printf '%s' "(((${login_path}) // \"\") | ascii_downcase | sub(\"\\\\[bot\\\\]\$\"; \"\"))"
}

reviewer_login_select() {
  local login_path="${1:?reviewer_login_select: a jq path to the login is required}"
  printf '%s' "select($(login_bare_jq "$login_path") == $(login_bare_jq env.REVIEWER_LOGIN_BARE))"
}

# The default is the GITHUB_TOKEN identity every reviewer script posts under.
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
