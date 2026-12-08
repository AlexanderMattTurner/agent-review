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
# Consumers: post-pr-review.sh (coverage_stamp_of), prepare-pr-review-input.sh
# (pr_author_facts) and .github/scripts/auto-approve-skipped-pr.sh
# (reviewer_reviews_ndjson). The Node scripts read reviews through lib-reviews.mjs,
# which holds the same query and the folds.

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

# COVERAGE STAMP — what a review READ, on the body of every review a read posts.
# One line, produced by `coverage_stamp` and parsed by `coverageOf` in
# lib-reviews.mjs:
#
#   <!-- review-coverage head=<sha> base=<sha> reviewer=<sha> read=first|delta scope=whole|since:<sha> -->
#
# `head` is the commit the diff was fetched at, `base` the merge target, `reviewer`
# the reviewer commit that read it, `read` which budget paid, and `scope` whether
# the read saw the whole diff or only the pushes after <sha>.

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

# pr_author_facts <owner/name> <pr> — one REST read of the PR, as JSON {association,
# trusted, labels}. `trusted` is true only for an `author_association` of OWNER,
# MEMBER or COLLABORATOR. Non-zero once the retry ladder is exhausted.
#
# prepare-pr-review-input.sh caps an untrusted author's read legs with this, and
# decide-pr-review-trigger.mjs asks prAuthorFacts in lib-reviews.mjs, which keeps
# the same trusted set. This copy goes when prepare-pr-review-input.sh moves to Node.
pr_author_facts() {
  # shellcheck disable=SC2016 # `$a` is a jq variable
  retry_stdout gh api "repos/${1}/pulls/${2}" \
    --jq '(.author_association // "") as $a
          | {association: $a, trusted: ($a | IN("OWNER", "MEMBER", "COLLABORATOR")),
             labels: [.labels[]?.name]}'
}
