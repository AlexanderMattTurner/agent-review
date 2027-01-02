# shellcheck shell=bash
# kcov-exclude: it reads runner-only context, so no test runs it.
# Contract: sourced into strict-mode (set -euo pipefail) callers; do not re-set shell options.
#
# INVARIANT — every read of a PR's review threads goes through fetch_review_threads <owner>
# <name> <pr> <jq> [comments-per-thread]. It applies <jq> to each page's nodes ARRAY. The jq
# predicates need an EXPORTED REVIEWER_LOGIN_BARE.

# shellcheck source=.github/reviewer/lib-ci-retry.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib-ci-retry.sh"
# shellcheck source=.github/reviewer/lib/review-markers.bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/review-markers.bash"

# Without `$endCursor` and `pageInfo`, `--paginate` reads page one alone, and the merge gate goes
# green when it should be red.
REVIEW_THREADS_QUERY=$(
  cat <<'GRAPHQL'
query($owner: String!, $name: String!, $pr: Int!, $comments: Int!, $endCursor: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $pr) {
      reviewThreads(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes {
          id
          isResolved
          resolvedBy { login }
          path
          line
          comments(first: $comments) { totalCount nodes { author { login } body pullRequestReview { submittedAt } } }
        }
      }
    }
  }
}
GRAPHQL
)

# shellcheck disable=SC2034 # spliced into the sourcing scripts' projections
REVIEW_THREAD_ROOT_LOGIN='(.comments.nodes[0].author.login // "" | sub("\\[bot\\]$"; ""))'

# shellcheck disable=SC2034 # spliced into the sourcing scripts' projections
REVIEW_THREAD_ROOT_IS_REVIEWER="select($REVIEW_THREAD_ROOT_LOGIN == env.REVIEWER_LOGIN_BARE)"

# DEGRADED_REVIEW_MARKER covers older holds.
_HOLD_THREAD_MARKERS_JSON="$(jq -cn --arg a "$HOLD_THREAD_MARKER" --arg b "$DEGRADED_REVIEW_MARKER" '[$a, $b]')"

# PROBLEM CLASS — a hold thread cleared with no record of who read the unread diff.
#
# INVARIANT — a silent resolve settles nothing: somebody must reply, and the reviewer cannot
# settle its own hold. A bot's resolve reads as nobody and counts.
# shellcheck disable=SC2034,SC2016 # spliced into jq programs; `$r` and `$v` belong to jq
REVIEW_THREAD_SETTLED='(.isResolved == true
  and (.comments.totalCount // 0) > 1
  and ((.resolvedBy.login // "" | ascii_downcase | sub("\\[bot\\]$"; "")) as $r
       | (env.REVIEWER_LOGIN_BARE // "" | ascii_downcase | sub("\\[bot\\]$"; "")) as $v
       | $v != "" and $r != $v))'

# A hold thread must also be SETTLED.
# shellcheck disable=SC2034,SC2016 # spliced into jq programs; `$b` and `$m` belong to jq
REVIEW_THREAD_CLEARED='(.isResolved == true
  and ((((.comments.nodes[0].body // "") as $b | '"$_HOLD_THREAD_MARKERS_JSON"'
          | any(.[]; . as $m | $b | contains($m))) | not)
       or '"$REVIEW_THREAD_SETTLED"'))'

# A marker counts only as a WHOLE line, so a quoted one does not gate. An empty list is
# refused, or every finding would pass.
gating_severity_predicate() {
  local config="$1" list="${2:-.gating}" rows predicate="" sev sev_icon
  rows="$(jq -r "${list}[] as \$s | [\$s, (.icons[\$s] // error(\"no icon for gating severity \\(\$s)\"))] | @tsv" "$config")"
  while IFS=$'\t' read -r sev sev_icon; do
    # An empty list yields ONE blank line, whose `startswith("")` matches every body.
    [[ -n "$sev" && -n "$sev_icon" ]] || continue
    [[ -n "$predicate" ]] && predicate+=" or "
    predicate+="(\$body | split(\"\\n\") | any(. == \"$(severity_marker "$sev")\"))"
    predicate+=" or (\$body | startswith(\"${sev_icon}\"))"
  done <<<"$rows"
  [[ -n "$predicate" ]] || {
    echo "no gating severities at ${list} in $config — refusing to answer a question that can never gate" >&2
    return 1
  }
  printf '%s' "$predicate"
}

# unresolved_gating_findings <owner> <name> <pr> <severity-config> — a JSON array of {path, line}.
# A finding stamped DELTA_READ_FINDING_MARKER gates by `delta_gating`.
unresolved_gating_findings() {
  local owner="$1" name="$2" pr="$3" config="$4" predicate delta_predicate
  predicate="$(gating_severity_predicate "$config")"
  delta_predicate="$(gating_severity_predicate "$config" '(.delta_gating // .gating)')"
  fetch_review_threads "$owner" "$name" "$pr" \
    "[.[] | select($REVIEW_THREAD_CLEARED | not)
          | $REVIEW_THREAD_ROOT_IS_REVIEWER
          | . + {rootBody: (.comments.nodes[0].body // \"\")}
          | select(.rootBody as \$body
                   | if (\$body | split(\"\\n\") | any(. == \"${DELTA_READ_FINDING_MARKER}\"))
                     then (${delta_predicate}) else (${predicate}) end)
          | {path, line}]" |
    jq -s 'add // []'
}

# The gate holds on the summary review's shortfall marker, not on this thread. The file anchor
# only makes the thread RESOLVABLE.
raise_shortfall_hold() {
  local prose="$1" anchor_path body
  : "${HEAD_SHA:?HEAD_SHA required to anchor the hold thread}"
  anchor_path="$(retry_stdout gh api "repos/${GH_REPO}/pulls/${PR}/files?per_page=1" --jq '.[0].filename')"
  body="$(mktemp)"
  {
    cat "$prose"
    printf '\n<sub>PR-wide hold: anchored to this file only to open a resolvable thread.</sub>\n\n%s\n' "$HOLD_THREAD_MARKER"
  } >"$body"
  retry gh api -X POST "repos/${GH_REPO}/pulls/${PR}/comments" \
    -f "commit_id=${HEAD_SHA}" -f "path=${anchor_path}" -f "subject_type=file" \
    -F body=@"$body" >/dev/null
  rm -f "$body"
  echo "raised the reviewer's hold thread on ${anchor_path} (head ${HEAD_SHA})" >&2
}

# shortfall_hold_overridden <owner> <name> <pr> <since> <latest> — INVARIANT: one hold thread must
# be raised at or after <latest>, so an old resolution vouches for nothing newer.
shortfall_hold_overridden() {
  local owner="$1" name="$2" pr="$3" since="$4" latest="$5"
  SHORTFALL_SINCE="$since" HOLD_THREAD_MARKER="$HOLD_THREAD_MARKER" \
    fetch_review_threads "$owner" "$name" "$pr" \
    "[.[] | $REVIEW_THREAD_ROOT_IS_REVIEWER
          | (.comments.nodes[0].pullRequestReview.submittedAt // \"\") as \$at
          | select((.comments.nodes[0].body // \"\") | contains(env.HOLD_THREAD_MARKER))
          | select(\$at >= env.SHORTFALL_SINCE)
          | {at: \$at, holds: ($REVIEW_THREAD_CLEARED | not)}]" |
    jq -rs --arg latest "$latest" \
      'add // [] | length > 0 and (map(.at) | max) >= $latest and all(.[]; .holds | not)'
}

fetch_review_threads() {
  local owner="$1" name="$2" pr="$3" projection="$4" comments="${5:-1}"
  retry_stdout gh api graphql --paginate \
    -f query="$REVIEW_THREADS_QUERY" \
    -f owner="$owner" -f name="$name" -F pr="$pr" -F comments="$comments" \
    --jq ".data.repository.pullRequest.reviewThreads.nodes | $projection"
}
