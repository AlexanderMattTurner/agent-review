# shellcheck shell=bash
# kcov-exclude: a GitHub Actions step body no test runs — it reads runner-only context or provisions the runner itself.
# Contract: sourced into strict-mode (set -euo pipefail) callers; do not re-set shell options.
# The PR review-thread read, in ONE place. INVARIANT: every step that needs a PR's review threads goes through fetch_review_threads, so no caller can ship a `reviewThreads(first: 100)` with no cursor, which silently drops every thread past the first page.
#
# API:
#   fetch_review_threads <owner> <name> <pr> <jq> [comments-per-thread] — walk EVERY page, applying <jq> to each page's nodes ARRAY. Non-zero once retries exhaust.
#   REVIEW_THREAD_SETTLED — jq predicate: resolved, answered by at least one reply, and not resolved by the reviewer. Reads an exported REVIEWER_LOGIN_BARE.
#   REVIEW_THREAD_CLEARED — jq predicate: this thread holds nothing any more. Reads an exported REVIEWER_LOGIN_BARE.
#   unresolved_gating_findings <owner> <name> <pr> <severity-config> — the reviewer's threads that still HOLD a merge, as a JSON array of {path, line}.
#   raise_shortfall_hold <prose-file> — open ONE file-level hold thread for a read that fell short. Requires GH_REPO, PR and HEAD_SHA.
#   shortfall_hold_overridden <owner> <name> <pr> <since> <latest> — `true` when the hold threads raised from <since> on are all settled.

# shellcheck source=.github/reviewer/lib-ci-retry.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib-ci-retry.sh"
# shellcheck source=.github/reviewer/lib/review-markers.bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/review-markers.bash"

# `$endCursor` and `pageInfo` let `gh api graphql --paginate` walk. Drop either and it returns page one forever, so an under-read greens a merge gate that should be red.
# The node selection is the UNION of what the consumers project. `comments` is the one field whose per-page cost grows with its size, so it is a variable: a caller keying on who OPENED each thread takes the root comment alone.
# `resolvedBy` keeps the reviewer from settling its own hold. `comments.totalCount` tells an answered hold from a silent resolve. The root comment's `pullRequestReview.submittedAt` ties a thread to its review.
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

# jq projection: the thread's ROOT comment's author login, `""` when absent, with any `[bot]` suffix stripped so every consumer compares the BARE login.
# shellcheck disable=SC2034 # spliced into the sourcing scripts' projections
REVIEW_THREAD_ROOT_LOGIN='(.comments.nodes[0].author.login // "" | sub("\\[bot\\]$"; ""))'

# jq predicate: the thread's ROOT comment was authored by the automated reviewer. Requires an EXPORTED REVIEWER_LOGIN_BARE.
# shellcheck disable=SC2034 # spliced into the sourcing scripts' projections
REVIEW_THREAD_ROOT_IS_REVIEWER="select($REVIEW_THREAD_ROOT_LOGIN == env.REVIEWER_LOGIN_BARE)"

# The hidden markers a hold thread carries; DEGRADED_REVIEW_MARKER covers an older hold.
_HOLD_THREAD_MARKERS_JSON="$(jq -cn --arg a "$HOLD_THREAD_MARKER" --arg b "$DEGRADED_REVIEW_MARKER" '[$a, $b]')"

# PROBLEM CLASS — a hold thread cleared with no record of who read the unread diff. A finding
# thread clears on any resolution. A hold thread stands in for a read, so it clears only once
# somebody answers it in writing. The merge gate and the hold-clear approver both ask here.
#
# REVIEW_THREAD_SETTLED: resolved, with a reply after the root comment, and not resolved by the
# reviewer. INVARIANT — a silent resolve settles nothing. A bot's resolve reads as nobody and
# counts. An unset REVIEWER_LOGIN_BARE settles nothing. The login fold copies login_bare_jq,
# which lives outside the gate jobs' sparse checkout.
# shellcheck disable=SC2034,SC2016 # spliced into jq programs; `$r` and `$v` belong to jq
REVIEW_THREAD_SETTLED='(.isResolved == true
  and (.comments.totalCount // 0) > 1
  and ((.resolvedBy.login // "" | ascii_downcase | sub("\\[bot\\]$"; "")) as $r
       | (env.REVIEWER_LOGIN_BARE // "" | ascii_downcase | sub("\\[bot\\]$"; "")) as $v
       | $v != "" and $r != $v))'

# REVIEW_THREAD_CLEARED: the thread is resolved, and when its root comment carries a hold marker,
# it is also REVIEW_THREAD_SETTLED.
# shellcheck disable=SC2034,SC2016 # spliced into jq programs; `$b` and `$m` belong to jq
REVIEW_THREAD_CLEARED='(.isResolved == true
  and ((((.comments.nodes[0].body // "") as $b | '"$_HOLD_THREAD_MARKERS_JSON"'
          | any(.[]; . as $m | $b | contains($m))) | not)
       or '"$REVIEW_THREAD_SETTLED"'))'

# Which severities HOLD a merge, as a jq predicate over `$body`. <list> is the jq
# path in the consumer's config that names them (`.gating` by default). Each gates
# on its severity marker as a WHOLE line (a quoted marker does not gate), or on a
# body starting with its icon. An empty list is refused: it would green every finding.
gating_severity_predicate() {
  local config="$1" list="${2:-.gating}" rows predicate="" sev sev_icon
  rows="$(jq -r "${list}[] as \$s | [\$s, (.icons[\$s] // error(\"no icon for gating severity \\(\$s)\"))] | @tsv" "$config")"
  while IFS=$'\t' read -r sev sev_icon; do
    # An empty `gating` list makes the herestring yield ONE blank line, and a
    # blank row would append `startswith("")` — true of every body.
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

# unresolved_gating_findings <owner> <name> <pr> <severity-config> — the
# reviewer's threads that still hold a gating finding (not REVIEW_THREAD_CLEARED),
# as a JSON array of {path, line}. The merge gate and the delta-read dispatcher both
# ask here. A finding stamped DELTA_READ_FINDING_MARKER (only the poster can write
# it) gates by `delta_gating`, else `gating`. Needs an EXPORTED REVIEWER_LOGIN_BARE.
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

# raise_shortfall_hold <prose-file> — the thread whoever drives the PR answers and resolves to
# accept a read that fell short. The gate holds on the summary review's shortfall marker, not
# on this thread, so a failed raise leaves the merge held. It anchors to the first changed file
# with subject_type=file only to get a RESOLVABLE thread, so the thread carries no severity.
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

# shortfall_hold_overridden <owner> <name> <pr> <since> <latest> — prints `true` when somebody
# answered and resolved the shortfall's hold threads, else `false`. INVARIANT — it needs one hold
# thread raised at or after <latest>, and every hold thread from <since> on REVIEW_THREAD_CLEARED,
# so an old resolution vouches for nothing newer. Needs an EXPORTED REVIEWER_LOGIN_BARE.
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
