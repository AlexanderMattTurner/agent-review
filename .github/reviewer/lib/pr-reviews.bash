# shellcheck shell=bash
# kcov-exclude: reads the runner's context, so it has no entry point off a runner.
# Contract: sourced into strict-mode (set -euo pipefail) callers; do not re-set shell options.
#
# The PR review read, in ONE place: the GraphQL document, the reviewer filter, and
# the latest-by-submittedAt fold that answer "what has the automated reviewer
# posted on this PR?". So no caller can ship a `reviews(first: 100)` with no
# cursor, which returns the OLDEST 100 reviews, nor a fold by array order.
# shellcheck source=.github/reviewer/lib-ci-retry.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib-ci-retry.sh"
# shellcheck source=.github/reviewer/lib/review-markers.bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/review-markers.bash"

# $endCursor + pageInfo let `gh api graphql --paginate` walk. Drop either and gh
# returns page one, the OLDEST, so a long-lived PR reports a superseded review.
REVIEWS_QUERY=$(
  cat <<'GRAPHQL'
query($owner: String!, $name: String!, $pr: Int!, $endCursor: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $pr) {
      reviews(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes { author { login } state body submittedAt fullDatabaseId commit { oid } }
      }
    }
  }
}
GRAPHQL
)

# reviewer_reviews_ndjson <owner> <name> <pr> — every one of the reviewer's REAL reviews as
# NDJSON objects {state, body, submittedAt, reviewId, reviewedSha}.
#
# Empty-body reviews are excluded: GitHub synthesizes one around every standalone
# review-comment POST, and counting it would spend a read and satisfy the gate's
# reviewed-at-all condition vacuously. reviewId is fullDatabaseId as a STRING, since
# review ids exceed the Int32 that databaseId errors on. The caller must EXPORT
# REVIEWER_LOGIN_BARE: GraphQL returns an app bot's login WITHOUT the `[bot]` suffix.
reviewer_reviews_ndjson() {
  local owner="$1" name="$2" pr="$3"
  retry_stdout gh api graphql --paginate \
    -f query="$REVIEWS_QUERY" -f owner="$owner" -f name="$name" -F pr="$pr" \
    --jq '.data.repository.pullRequest.reviews.nodes[]
          | select((.author.login // "" | sub("\\[bot\\]$"; "")) == env.REVIEWER_LOGIN_BARE)
          | select((.body // "") != "")
          | {state, body, submittedAt,
             reviewId: (.fullDatabaseId // "" | tostring),
             reviewedSha: (.commit.oid // "")}'
}

# COVERAGE STAMP — what a review READ, on the body of every review a read posts.
# One line, produced by `coverage_stamp` and parsed by `_COVERAGE_CAPTURE`:
#
#   <!-- review-coverage head=<sha> base=<sha> reviewer=<sha> read=first|delta scope=whole|since:<sha> -->
#
# `head` is the commit the diff was fetched at, `base` the merge target, `reviewer`
# the reviewer commit that read it, `read` which budget paid, and `scope` whether
# the read saw the whole diff or only the pushes after <sha>.

# The scope of the give-up notice dispatch-delta-review.sh posts for an ABANDONED
# read. It keeps the head an EARLIER review covered, so it is never the newest
# coverage: that would move `submittedAt` past the failures and re-arm the bound
# that posted it. `coverage_of_reviews` drops it; `delta_read_abandoned` asks for it.
ABANDONED_COVERAGE_SCOPE='failed'

# coverage_stamp <head> <base> <reviewer> <read> <scope> — the stamp line.
coverage_stamp() {
  printf '%shead=%s base=%s reviewer=%s read=%s scope=%s -->\n' \
    "$COVERAGE_MARKER_PREFIX" "$1" "$2" "$3" "$4" "$5"
}

# coverage_stamp_of <coverage.json> — the stamp for the record prepare wrote.
coverage_stamp_of() {
  coverage_stamp \
    "$(jq -r '.head // ""' "$1")" \
    "$(jq -r '.base // ""' "$1")" \
    "$(jq -r '.reviewer // ""' "$1")" \
    "$(jq -r '.read // "first"' "$1")" \
    "$(jq -r '.scope // "whole"' "$1")"
}

# The jq that reads the stamp back off a review body; NOTHING for an unstamped body.
#
# INVARIANT — the LAST stamp in a body is the one read. The poster appends the
# trusted stamp after every model-written string, so a stamp the model echoed from
# the untrusted diff can only come earlier. Taking the first match would let it win.
_COVERAGE_CAPTURE="([capture(\"${COVERAGE_MARKER_PREFIX}head=(?<head>[0-9a-f]+) base=(?<base>[0-9a-f]*) reviewer=(?<reviewer>[0-9a-f]*) read=(?<read>[a-z]+) scope=(?<scope>[^ ]+) -->\"; \"g\")] | last // empty)"

# coverage_of_reviews — stdin is `reviewer_reviews_ndjson` output; prints the
# NEWEST review's coverage as one JSON object {head, base, reviewer, read,
# scope, submittedAt}, or NOTHING when no review carries a stamp.
# An unstamped body with WHOLE_DIFF_READ_MARKER read the whole diff at its own
# `reviewedSha`. A review with neither is not a read, such as a stand-in approval.
coverage_of_reviews() {
  jq -rsc --arg read "$WHOLE_DIFF_READ_MARKER" \
    --arg abandoned "$ABANDONED_COVERAGE_SCOPE" \
    "[.[] | (.body // \"\") as \$b | [\$b | $_COVERAGE_CAPTURE] as \$stamp
           | if (\$stamp | length) > 0
             then (\$stamp[0] | select(.scope != \$abandoned))
                  + {submittedAt: (.submittedAt // \"\")}
             elif ((\$b | contains(\$read)) and ((.reviewedSha // \"\") != \"\"))
             then {head: .reviewedSha, base: \"\", reviewer: \"\", read: \"first\",
                   scope: \"whole\", submittedAt: (.submittedAt // \"\")}
             else empty end]
     | if length == 0 then empty else (sort_by(.submittedAt) | last) end"
}

# review_shortfalls — stdin is `reviewer_reviews_ndjson` output; prints the reads
# that fell short and that no later complete read has made up for, as ONE JSON
# object {kinds, since, latest}, or NOTHING when there are none. `kinds` names how
# each fell short (incomplete, unposted, withheld), `since` is the oldest such
# review's submittedAt and `latest` the newest.
#
# PROBLEM CLASS — a pull request merging with code the reviewer never read, or
# with findings that hold nothing because GitHub refused to post them as threads.
# The summary review of such a read carries INCOMPLETE_READ_MARKER,
# UNPOSTED_FINDINGS_MARKER or READ_WITHHELD_MARKER, and the gate holds on this.
#
# A later read CLEARS a shortfall only when it carries the read marker, no
# shortfall marker, and either a whole-diff scope or follows an UNSTAMPED
# shortfall. An unstamped shortfall advanced no coverage, so the next read covers
# what it missed; a stamped one did, so only a whole read sees those findings again.
review_shortfalls() {
  jq -rsc --arg read "$WHOLE_DIFF_READ_MARKER" --arg abandoned "$ABANDONED_COVERAGE_SCOPE" \
    --arg incomplete "$INCOMPLETE_READ_MARKER" --arg unposted "$UNPOSTED_FINDINGS_MARKER" \
    --arg withheld "$READ_WITHHELD_MARKER" \
    "[.[] | (.body // \"\") as \$b | ([\$b | $_COVERAGE_CAPTURE] | first) as \$stamp
          | {at: (.submittedAt // \"\"), stamped: (\$stamp != null),
             scope: (\$stamp.scope // \"whole\"), read: (\$b | contains(\$read)),
             kinds: [(if (\$b | contains(\$incomplete)) then \"incomplete\" else empty end),
                     (if (\$b | contains(\$unposted)) then \"unposted\" else empty end),
                     (if (\$b | contains(\$withheld)) then \"withheld\" else empty end)]}]
     | [.[] | select(.read and (.kinds | length) == 0 and .scope != \$abandoned)] as \$clean
     | [.[] | select((.kinds | length) > 0) | . as \$s
            | select(any(\$clean[]; .at > \$s.at and (.scope == \"whole\" or (\$s.stamped | not))) | not)]
     | if length == 0 then empty
       else {kinds: ([.[].kinds[]] | unique), since: (map(.at) | min), latest: (map(.at) | max)} end"
}

# delta_reviews_count — stdin is `reviewer_reviews_ndjson` output; how many
# ACCUMULATED-delta reads this PR has spent, which is the budget
# `max-delta-reviews-per-pr` bounds.
delta_reviews_count() {
  jq -rs "[.[] | (.body // \"\") | $_COVERAGE_CAPTURE | select(.read == \"delta\")] | length"
}

# delta_read_abandoned — stdin is `reviewer_reviews_ndjson` output; prints `true`
# when a give-up notice says the accumulated read was abandoned, else `false`.
# Abandonment is TERMINAL, whatever the budget: counted as one spent read, a
# budget above 1 would leave the gate waiting for a read nobody will ask for.
delta_read_abandoned() {
  jq -rs --arg abandoned "$ABANDONED_COVERAGE_SCOPE" \
    "[.[] | (.body // \"\") | $_COVERAGE_CAPTURE
           | select(.read == \"delta\" and .scope == \$abandoned)] | length > 0"
}

# resolve_delta_review_budget — bind MAX_DELTA_REVIEWS_PER_PR from the environment
# when it is non-empty, else from `max_delta_reviews_per_pr` in SEVERITY_CONFIG,
# else leave it EMPTY, which the gate reads as "no accumulated read runs here".
#
# PROBLEM CLASS — the merge-queue leg and the pull-request leg of the review gate
# disagreeing about the accumulated-read budget. A queue leg above the PR leg lets
# a PR enter the queue green and then reds its merge group, so both legs read it here.
#
# Assigns a global, so call it plainly and never under `$(…)`.
resolve_delta_review_budget() {
  MAX_DELTA_REVIEWS_PER_PR="${MAX_DELTA_REVIEWS_PER_PR:-}"
  if [[ -z "$MAX_DELTA_REVIEWS_PER_PR" && -f "${SEVERITY_CONFIG:-}" ]]; then
    MAX_DELTA_REVIEWS_PER_PR="$(jq -r '.max_delta_reviews_per_pr // empty' "$SEVERITY_CONFIG")"
  fi
  [[ -z "$MAX_DELTA_REVIEWS_PER_PR" || "$MAX_DELTA_REVIEWS_PER_PR" =~ ^(0|[1-9][0-9]{0,2})$ ]] || {
    echo "max-delta-reviews-per-pr must be a whole number from 0 to 999 with no leading zero, not '$MAX_DELTA_REVIEWS_PER_PR'" >&2
    exit 1
  }
}

# require_delta_review_budget — resolve the budget, or refuse.
require_delta_review_budget() {
  resolve_delta_review_budget
  : "${MAX_DELTA_REVIEWS_PER_PR:?MAX_DELTA_REVIEWS_PER_PR required — review.yaml passes its max-delta-reviews-per-pr input, or the severity config names max_delta_reviews_per_pr}"
}

# real_reviewer_reviews <owner> <name> <pr> — the reviews that SPEND this PR's
# read budget, as NDJSON, oldest page first. Non-zero once retries exhaust.
#
# The filter SELECTS IN: a consumer posts reviews under this same bot identity that
# no reviewer run produced (a hold-clear approval, a stand-in approval), and counted
# as reads they would silently eat the budget. `reviewer_reviews_ndjson` still
# returns everything, because the gate asks whether ANY review exists.
#
# READS_MARKED_FROM (RFC3339) is when the caller started running a reviewer that
# stamps markers. An older review counts as a read, so a pin bump does not buy a
# second whole-diff read on every open PR; so does one with no submittedAt. Empty
# trusts the markers alone. The stand-in approval never counts: that would latch a
# skipped PR unread. An ACCUMULATED-delta read never counts either: it spends
# `max-delta-reviews-per-pr`, not the first-read budget.
real_reviewer_reviews() {
  reviewer_reviews_ndjson "$@" |
    jq -rc --arg read "$WHOLE_DIFF_READ_MARKER" \
      --arg marked_from "${READS_MARKED_FROM:-}" --arg approval "$AUTO_APPROVAL_MARKER" \
      "select((.body // \"\") as \$b
              | ([\$b | $_COVERAGE_CAPTURE | select(.read == \"delta\")] | length == 0)
              and ((\$b | contains(\$read))
                or (\$marked_from != \"\" and ((\$b | contains(\$approval)) | not)
                    and ((.submittedAt // \"\") < \$marked_from))))"
}

# require_review_budget — bind MAX_REVIEWS_PER_PR from the environment, or refuse.
# REQUIRED, with no default: review.yaml's `max-reviews-per-pr` input owns it.
#
# The pattern refuses every spelling `[[ -lt ]]` misreads. A LEADING ZERO is octal,
# so `08` errors and evaluates FALSE. A value past 63 bits wraps NEGATIVE, so decide
# would never review, with a green job. Three digits is far past any real budget.
require_review_budget() {
  MAX_REVIEWS_PER_PR="${MAX_REVIEWS_PER_PR:?MAX_REVIEWS_PER_PR required — review.yaml passes its max-reviews-per-pr input}"
  [[ "$MAX_REVIEWS_PER_PR" =~ ^(0|[1-9][0-9]{0,2})$ ]] || {
    echo "max-reviews-per-pr must be a whole number from 0 to 999 with no leading zero, not '$MAX_REVIEWS_PER_PR'" >&2
    exit 1
  }
}

# require_reads_marked_from — bind READS_MARKED_FROM, or refuse. Empty means no
# cutover. `real_reviewer_reviews` STRING-compares it, which orders RFC3339 only in
# UTC with no fraction, and a malformed value fails silently in both directions.
# Called by each consumer, never from `real_reviewer_reviews`, which runs under
# `$(…)` where an `exit` kills only the subshell.
require_reads_marked_from() {
  READS_MARKED_FROM="${READS_MARKED_FROM:-}"
  [[ -z "$READS_MARKED_FROM" ]] ||
    [[ "$READS_MARKED_FROM" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || {
    echo "reads-marked-from must be an RFC3339 UTC timestamp like 2026-09-10T00:00:00Z, not '$READS_MARKED_FROM'" >&2
    exit 1
  }
}

# pr_author_facts <owner/name> <pr> — one REST read of the PR, as JSON {association,
# trusted, labels}. `trusted` is true only for an `author_association` of OWNER,
# MEMBER or COLLABORATOR. Non-zero once the retry ladder is exhausted.
#
# PROBLEM CLASS — deciding in more than one place which pull request author may
# spend the caller's credentials. Every such decision asks here.
pr_author_facts() {
  # shellcheck disable=SC2016 # `$a` is a jq variable
  retry_stdout gh api "repos/${1}/pulls/${2}" \
    --jq '(.author_association // "") as $a
          | {association: $a, trusted: ($a | IN("OWNER", "MEMBER", "COLLABORATOR")),
             labels: [.labels[]?.name]}'
}

# latest_of_reviews — the newest of the NDJSON reviews on stdin as one JSON
# object, or NOTHING when there are none. The fold spans the whole walk, sorted by
# submittedAt, because page one of `reviews` is the OLDEST.
latest_of_reviews() {
  jq -rs 'if length == 0 then empty else (sort_by(.submittedAt) | last) end'
}
