# shellcheck shell=bash
# kcov-exclude: a GitHub Actions step body that no test runs: it reads the runner's context
#   — GITHUB_*, a job-scoped GH_TOKEN, an actions/ working directory — or provisions the
#   runner itself, so it has no entry point off a runner.
# Contract: sourced into strict-mode (set -euo pipefail) callers; do not re-set shell options.
#
# The PR review read, in ONE place: the GraphQL document, the reviewer filter, and
# the latest-by-submittedAt fold that together answer "what has the automated
# reviewer posted on this PR?". Every step that asks that question goes through
# these helpers, so no caller can ship a `reviews(first: 100)` with no cursor — a
# query that returns the OLDEST 100 reviews and reports a stale state as the live
# one — nor a fold that picks by array order instead of submittedAt.
#
# Consumers: decide-pr-review-trigger.sh, recheck-pr-review-owed.sh,
# review-findings-gate.sh, dispatch-delta-review.sh, post-pr-review.sh, and
# .github/scripts/auto-approve-skipped-pr.sh.

# retry_stdout: sourced here rather than assumed, so a consumer gets the retry
# ladder by sourcing this file alone. lib-ci-retry.sh guards against double-source.
# shellcheck source=.github/reviewer/lib-ci-retry.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib-ci-retry.sh"
# shellcheck source=.github/reviewer/lib/review-markers.bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/review-markers.bash"

# $endCursor + pageInfo are what make `gh api graphql --paginate` able to walk:
# gh feeds the previous page's endCursor back in and stops on hasNextPage=false.
# Drop either and gh has no cursor to advance, so it returns page one forever —
# and page one of `reviews` is the OLDEST page, so an unpaginated query on a
# long-lived PR reports a superseded review as the current state.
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
# Empty-body reviews are excluded HERE, in the one shared read: GitHub synthesizes a
# body-less COMMENTED review around every standalone review-comment POST, and counting one
# as a review both spends a read from this PR's budget and satisfies the review-findings
# gate's reviewed-at-all condition vacuously. The real reviewer never posts an empty body.
#
# reviewId is fullDatabaseId AS A STRING ("" when GitHub omits it), not databaseId: review
# database ids exceed Int32, which GraphQL's Int-typed databaseId errors on.
#
# The caller must EXPORT REVIEWER_LOGIN_BARE: the jq reads it out of `env`, and GraphQL
# returns an app bot's login WITHOUT the REST `[bot]` suffix.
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

# The markers that say a review SPENT this PR's read budget come from
# review-markers.bash. WHOLE_DIFF_READ_MARKER goes on the summary review
# post-pr-review.sh posts once the agent has read the diff. AUTO_APPROVAL_MARKER is on
# the stand-in approval auto-approve-skipped-pr.sh posts, the one non-read this
# library can name.
#
# COVERAGE STAMP — what a review READ, on the body of every review a read posts.
# One line, produced by `coverage_stamp` and parsed by `coverage_of_reviews`
# below, so the format has one home:
#
#   <!-- review-coverage head=<sha> base=<sha> reviewer=<sha> read=first|delta scope=whole|since:<sha> -->
#
# `head` is the commit the diff was fetched at, `base` the merge target, `reviewer`
# the reviewer commit that read it, `read` which budget paid, and `scope` whether
# the read saw the whole diff or only the pushes after <sha>.

# The scope of a stamp posted by a read that was ABANDONED — the give-up notice
# in dispatch-delta-review.sh. It is the one stamp that keeps the head an EARLIER
# review covered, because nothing read the new one, so it must never be taken for
# the newest coverage: doing so would move `submittedAt` past the failures that
# caused it and re-arm the very bound that posted it. `coverage_of_reviews` drops
# it and `delta_read_abandoned` is how a caller asks for it instead.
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

# The jq that reads the stamp back off a review body. It emits NOTHING for a body
# without one, so an unstamped review drops out of every fold below rather than
# folding in as an empty record.
#
# INVARIANT — the LAST stamp in a body is the one read. The poster appends the
# trusted stamp after every model-written string, so a stamp the model echoed from
# the untrusted diff can only come earlier. Taking the first match would let it win.
_COVERAGE_CAPTURE="([capture(\"${COVERAGE_MARKER_PREFIX}head=(?<head>[0-9a-f]+) base=(?<base>[0-9a-f]*) reviewer=(?<reviewer>[0-9a-f]*) read=(?<read>[a-z]+) scope=(?<scope>[^ ]+) -->\"; \"g\")] | last // empty)"

# coverage_of_reviews — stdin is `reviewer_reviews_ndjson` output; prints the
# NEWEST review's coverage as one JSON object {head, base, reviewer, read,
# scope, submittedAt}, or NOTHING when no review carries a stamp.
#
# The FALLBACK covers a review posted before this reviewer stamped coverage: a
# body carrying WHOLE_DIFF_READ_MARKER read the whole diff at its own
# `reviewedSha`, which GitHub records on every review. A review with neither is
# not a read and is skipped, so a stand-in approval never reports a covered head.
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
# A later read CLEARS a shortfall only when its own review carries the read
# marker, no shortfall marker, and either a whole-diff scope or a shortfall review
# with no coverage stamp. An unstamped shortfall advanced no coverage, so the next
# read starts at the older covered head and reads what it missed. A stamped one
# (findings refused) did advance it, so only a whole read sees those findings
# again. The abandoned-read notice carries no read marker, so it clears nothing.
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
#
# Abandonment is TERMINAL, whatever the budget. Counting the notice as one spent
# read would leave a budget above 1 with room, so the gate would wait for a read
# the dispatcher has already refused to ask for again — the deadlock the notice
# exists to end, arriving one budget unit later.
delta_read_abandoned() {
  jq -rs --arg abandoned "$ABANDONED_COVERAGE_SCOPE" \
    "[.[] | (.body // \"\") | $_COVERAGE_CAPTURE
           | select(.read == \"delta\" and .scope == \$abandoned)] | length > 0"
}

# reviews_cover_head <sha> — stdin is `reviewer_reviews_ndjson` output; prints
# `true` when some review READ the commit <sha>, by its coverage stamp or, for a
# review older than the stamp, by the read marker and the commit GitHub recorded.
# A give-up notice read nothing, so its stamp covers no head.
reviews_cover_head() {
  jq -rs --arg sha "$1" --arg read "$WHOLE_DIFF_READ_MARKER" \
    --arg abandoned "$ABANDONED_COVERAGE_SCOPE" \
    "any(.[]; (.body // \"\") as \$b | [\$b | $_COVERAGE_CAPTURE] as \$stamp
         | if (\$stamp | length) > 0
           then (\$stamp[0].head == \$sha and \$stamp[0].scope != \$abandoned)
           else ((\$b | contains(\$read)) and (.reviewedSha // \"\") == \$sha) end)"
}

# reviews_since <timestamp> — stdin is `real_reviewer_reviews` output; prints
# `true` when one of those reads was submitted after <timestamp>. Both sides are
# GitHub's RFC3339 UTC form, so string order is time order.
reviews_since() {
  jq -rs --arg at "$1" 'any(.[]; (.submittedAt // "") > $at)'
}

# resolve_delta_review_budget — bind MAX_DELTA_REVIEWS_PER_PR from the environment
# when it is non-empty, else from `max_delta_reviews_per_pr` in SEVERITY_CONFIG,
# else leave it EMPTY, which the gate reads as "no accumulated read runs here".
#
# PROBLEM CLASS — the merge-queue leg and the pull-request leg of the review gate
# disagreeing about the accumulated-read budget. Each leg is a separate workflow,
# so a number restated in both drifts. A queue leg above the pull-request leg lets
# a pull request enter the queue green and then reds its merge group: the same
# state exits 0 at budget 1 and 1 at budget 2. Both legs read the consumer's
# severity SSOT here instead, as they already do for `gate_context`.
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

# require_delta_review_budget — resolve the budget, or refuse. Same
# required-with-no-default shape and same pattern as the first-read budget above,
# so neither script can read a value the other rejects.
require_delta_review_budget() {
  resolve_delta_review_budget
  : "${MAX_DELTA_REVIEWS_PER_PR:?MAX_DELTA_REVIEWS_PER_PR required — review.yaml passes its max-delta-reviews-per-pr input, or the severity config names max_delta_reviews_per_pr}"
}

# real_reviewer_reviews <owner> <name> <pr> — the reviews that SPEND this PR's
# read budget, as NDJSON, one object per line, oldest page first. A caller that
# wants both a COUNT and the latest verdict reads this once and folds the result
# locally, so two questions cost one paginated walk. Non-zero only once the retry
# ladder is exhausted.
#
# The filter SELECTS IN rather than excluding known non-reads, and the direction is
# the point: a consumer repository posts reviews under this same bot identity that
# no reviewer run produced — an approval once a hold clears, a stand-in approval on
# a skipped PR — and this reviewer cannot enumerate them. Counted as reads they eat
# a budget the caller paid for, silently, and a PR at `max-reviews-per-pr: 2` gets
# one read. Selecting in makes an unknown review cost nothing.
#
# `reviewer_reviews_ndjson` above keeps returning everything: the review-findings
# gate asks whether a review EXISTS for the ruleset, and a stand-in approval is
# exactly that.
#
# READS_MARKED_FROM is the caller's own history, as an RFC3339 timestamp: the moment
# it started running a reviewer that stamps these markers. A review older than it was
# posted by a reviewer that stamped nothing, so the markers alone report that pull
# request as never read — and its next push buys a second whole-diff read. Every open
# pull request a consumer has would buy one the day it bumps its pin. Empty (the
# default) trusts the markers alone, which is right for a consumer with no such
# history. A review with no submittedAt counts as a read, the same fail-safe direction.
# The stand-in approval is excluded even before the cutover: it is the one non-read
# this library can name, and counting it latches a skipped pull request unread — its
# `synchronize` never buys the first pass once it leaves the skip class.
# An ACCUMULATED-delta read is excluded too, and by its own stamp rather than by
# omission: it spends `max-delta-reviews-per-pr`, and counting it here would let one
# delta read latch the first-read budget full on a pull request that never got a
# first pass.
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
# REQUIRED, with no default: review.yaml's `max-reviews-per-pr` input owns the
# number, and a per-script default is a copy that drifts out of sight of the
# caller. Both consumers call this, so neither can read the value the other's
# rejects.
#
# The pattern refuses every spelling `[[ -lt ]]` reads as something other than
# the number written. A LEADING ZERO, which `^[0-9]+$` admits, is read as octal:
# `08` errors on the invalid digit and evaluates FALSE. A value past 63 bits
# wraps NEGATIVE: `[[ 0 -lt 9223372036854775808 ]]` is false, so decide would
# never review with a green job and no notice. Three digits is the ceiling,
# which is far past any budget a PR can spend.
require_review_budget() {
  MAX_REVIEWS_PER_PR="${MAX_REVIEWS_PER_PR:?MAX_REVIEWS_PER_PR required — review.yaml passes its max-reviews-per-pr input}"
  [[ "$MAX_REVIEWS_PER_PR" =~ ^(0|[1-9][0-9]{0,2})$ ]] || {
    echo "max-reviews-per-pr must be a whole number from 0 to 999 with no leading zero, not '$MAX_REVIEWS_PER_PR'" >&2
    exit 1
  }
}

# require_reads_marked_from — bind READS_MARKED_FROM, or refuse. Empty is the
# default and means no cutover. The comparison in `real_reviewer_reviews` is a
# STRING compare, which orders RFC3339 correctly only in UTC with no fraction, so
# this is what makes that ordering true. A malformed value fails in both
# directions and both are silent: `yesterday` sorts above every timestamp, so
# every reviewer review reads as a spent read and the pull request is never
# reviewed again; `26-09-10` sorts below, so the caller's double-read stays open.
# Called by both consumers, and never from inside `real_reviewer_reviews`: both
# call that under `$(…)`, where an `exit` kills only the subshell and surfaces as
# the retry ladder's own message.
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
# spend the caller's credentials. prepare-pr-review-input.sh caps an untrusted
# author's read legs, and decide-pr-review-trigger.sh ignores an untrusted
# author's `[opus-review]` commit title. Both ask here, so the two cannot disagree.
pr_author_facts() {
  # shellcheck disable=SC2016 # `$a` is a jq variable
  retry_stdout gh api "repos/${1}/pulls/${2}" \
    --jq '(.author_association // "") as $a
          | {association: $a, trusted: ($a | IN("OWNER", "MEMBER", "COLLABORATOR")),
             labels: [.labels[]?.name]}'
}

# latest_of_reviews — the newest of the NDJSON reviews on stdin as one JSON
# object, or NOTHING when there are none, which a caller reads with `[[ -n … ]]`.
#
# The fold spans the whole walk rather than one page: gh emits each page's --jq
# output after the last, and page one of `reviews` is the OLDEST, so a fold that
# picked by array order would answer with the first review ever posted.
latest_of_reviews() {
  jq -rs 'if length == 0 then empty else (sort_by(.submittedAt) | last) end'
}
