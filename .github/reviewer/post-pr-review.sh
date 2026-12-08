#!/usr/bin/env bash
# kcov-exclude: a behavioral suite runs it as `bash <script>`, so no run is traced.
# Post the review agent's structured findings as ONE GitHub PR review with inline, line-anchored
# comments and (where offered) one-click suggested edits. post-pr-review.mjs builds the reviews-API
# payload from review.json; this posts it.
#
# The reviews API is ALL-OR-NOTHING, so one refused comment would throw away the whole read.
# A rejection therefore DEGRADES: each finding posts as its own comment, and the summary posts
# as a COMMENT review, which records the read. A finding still refused posts its text as a PR
# comment, goes to REVIEWER_SHORTFALL_FILE, and puts UNPOSTED_FINDINGS_MARKER on the summary,
# which holds the merge. A read that fell short also opens the hold thread.
#
# Requires: gh authenticated (GH_TOKEN), GH_REPO, PR, PR_INPUT_DIR; node with the scripts on the
# module path. HEAD_SHA (the PR head sha) pins the review to the reviewed commit, and the degraded
# path and the hold thread need it to anchor a comment at all. REVIEWER_SHORTFALL_FILE is optional.
set -euo pipefail

: "${PR:?PR number required}"
: "${GH_REPO:?GH_REPO required}"
: "${PR_INPUT_DIR:?PR_INPUT_DIR required}"

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.github/reviewer/lib/pr-reviews.bash
source "$_SCRIPT_DIR/lib/pr-reviews.bash"
# shellcheck source=.github/reviewer/lib/review-threads.bash
source "$_SCRIPT_DIR/lib/review-threads.bash"

# The coverage stamp prepare wrote, stamped beside the read marker on BOTH posting paths.
# Required: an unstamped delta review would read as covering the whole diff.
COVERAGE_FILE="${PR_INPUT_DIR}/coverage.json"
[[ -f "$COVERAGE_FILE" ]] || {
  echo "::error::missing ${COVERAGE_FILE} — refusing to post a review that cannot say what it read" >&2
  exit 1
}
COVERAGE_STAMP="$(coverage_stamp_of "$COVERAGE_FILE")"
# What the summary review carries to record the read. A sharded read that lost a leg
# (INCOMPLETE_FILE) carries only INCOMPLETE_READ_MARKER, so it spends no budget and
# claims no head, and the merge gate holds on it until a complete read.
INCOMPLETE_FILE="${PR_INPUT_DIR}/incomplete-read.txt"
READ_STAMP="${WHOLE_DIFF_READ_MARKER}"$'\n'"${COVERAGE_STAMP}"
[[ ! -f "$INCOMPLETE_FILE" ]] || READ_STAMP="$INCOMPLETE_READ_MARKER"
REVIEW_READ="$(jq -r '.read // "first"' "$COVERAGE_FILE")"

# raise_hold_if_short <refused-findings> — open the hold thread for a read that fell short,
# AFTER the review that carries its shortfall marker: shortfall_hold_overridden accepts only
# a thread at least as new as that review.
raise_hold_if_short() {
  local refused="$1" prose
  [[ -f "$INCOMPLETE_FILE" ]] || ((refused > 0)) || return 0
  prose="$(mktemp)"
  {
    printf '**The automated reviewer fell short on this read, so the merge is held.**\n\n'
    if [[ -f "$INCOMPLETE_FILE" ]]; then
      printf -- '- Some files went unread.\n'
    fi
    if ((refused > 0)); then
      printf -- '- %d finding(s) could not be posted as review threads; their text is in a comment on this pull request or the run log.\n' "$refused"
    fi
    printf "\nA complete read clears this hold. A maintainer asks for one with the review label, or a commit titled \`[opus-review]\` from a trusted author.\n\nTo merge without it, the agent or person driving this pull request may settle this thread:\n\n"
    if [[ -f "$INCOMPLETE_FILE" ]]; then
      printf -- '- Read the parts of the diff the reviewer did not read.\n'
    fi
    if ((refused > 0)); then
      printf -- '- Read the findings that could not be posted, and fix each real one.\n'
    fi
    printf -- '- Reply to this thread with a verdict and the evidence for it.\n- Resolve this thread.\n\nA resolve with no reply leaves the hold in place.\n'
  } >"$prose"
  raise_shortfall_hold "$prose"
  rm -f "$prose"
}

# The reviewer posts with the workflow GITHUB_TOKEN; GraphQL drops the `[bot]` suffix.
export REVIEWER_LOGIN_BARE="github-actions"

# Exported for the `gh --jq` program that keeps the degraded path idempotent.
export DEGRADED_REVIEW_MARKER

# Whether this PR already carries a completed degraded review, keyed on marker AND authorship,
# so a comment quoting the marker cannot skip a real post. A failed read answers "not posted",
# which records the read again rather than losing it. A run that crashed between the comments and
# the summary leaves no marker, so its comments duplicate.
degraded_review_already_posted() {
  local reviews
  reviews="$(retry_stdout gh api --paginate "repos/${GH_REPO}/pulls/${PR}/reviews" \
    --jq '.[] | select((.user.login // "" | sub("\\[bot\\]$"; "")) == env.REVIEWER_LOGIN_BARE)
              | select((.body // "") | contains(env.DEGRADED_REVIEW_MARKER)) | .id')"
  [[ -n "${reviews%%$'\n'*}" ]]
}

# GitHub refuses an issue-comment body over 65536 characters, so the salvaged text is packed
# into as few comments as fit. Overridable so a test can reach the multi-part path.
SALVAGE_BODY_LIMIT="${SALVAGE_BODY_LIMIT:-60000}"
SALVAGE_MARKER="<!-- salvaged-review-findings -->"

# Post the refused findings' text as PR comments, which carry no anchor to refuse. Prints each
# comment's URL, and appends each refused part's number to <lost-parts>.
post_salvaged_findings() {
  local dir="$1" lost="$2" lost_parts="$3" chunk part=0 size=0 file file_size
  chunk="$(mktemp)"
  : >"$chunk"
  for file in "$dir"/*; do
    [[ -e "$file" ]] || break
    file_size="$(wc -c <"$file")"
    if ((size > 0 && size + file_size > SALVAGE_BODY_LIMIT)); then
      part=$((part + 1))
      _post_one_salvage_comment "$chunk" "$part" "$lost" "$lost_parts"
      : >"$chunk"
      size=0
    fi
    if ((file_size > SALVAGE_BODY_LIMIT)); then
      # A finding over the limit is truncated, not dropped. The cut drops the last line, so it
      # never ends on a partial UTF-8 sequence. A tenth of the limit is held back for the marker.
      head -c "$((SALVAGE_BODY_LIMIT - SALVAGE_BODY_LIMIT / 10))" "$file" | head -n -1 >>"$chunk"
      printf '\n<sub>[truncated — this finding is in full in the run log]</sub>\n\n' >>"$chunk"
    else
      cat "$file" >>"$chunk"
    fi
    size=$((size + file_size))
  done
  if ((size > 0)); then
    part=$((part + 1))
    _post_one_salvage_comment "$chunk" "$part" "$lost" "$lost_parts"
  fi
  rm -f "$chunk"
}

_post_one_salvage_comment() {
  local findings="$1" part="$2" lost="$3" lost_parts="$4" body
  body="$(mktemp)"
  {
    printf '%s\n\n' "$SALVAGE_MARKER"
    printf '🔴 **%d finding(s) GitHub would not anchor to this diff — part %d.**\n\n' "$lost" "$part"
    printf '<sub>These have no review thread of their own, so they do not hold the merge. Read them before you merge.</sub>\n\n'
    cat "$findings"
  } >"$body"
  # A refused part must not stop the parts after it, and must not pass for posted either.
  # echo-fallback-ok: the warning goes to stderr, so no URL list is fed a benign string
  retry_stdout gh api -X POST "repos/${GH_REPO}/issues/${PR}/comments" \
    -F body=@"$body" --jq '.html_url' ||
    {
      echo "::warning::GitHub refused salvage part ${part}; those findings survive only in the run log above" >&2
      echo "$part" >>"$lost_parts"
    }
  rm -f "$body"
}

# Post every finding as its own review comment, then the summary as the COMMENT review that records
# the read. Comments go FIRST: a crash between the two must leave the PR unreviewed, not reviewed
# with its findings missing.
post_review_comment_by_comment() {
  local one salvage_dir salvage_links salvage_lost total=0 failed=0 comment payload_comments
  if degraded_review_already_posted; then
    echo "degraded review already posted for PR ${PR}; not re-posting" >&2
    return 0
  fi
  # Captured, not piped, so an unreadable payload fails instead of reading as "zero findings".
  payload_comments="$(jq -c '.comments[]' "${PR_INPUT_DIR}/review-payload.json")" || {
    echo "::error::could not read the review payload's comments" >&2
    return 1
  }
  one="$(mktemp)"
  salvage_dir="$(mktemp -d)"
  # An empty capture is zero findings, but a here-string feeds one empty LINE.
  [[ -z "$payload_comments" ]] || while IFS= read -r comment; do
    total=$((total + 1))
    # The comment object VERBATIM plus the anchor commit, so every field rides along.
    jq -n --argjson c "$comment" --arg sha "$HEAD_SHA" '$c + {commit_id: $sha}' >"$one"
    # No `retry`: gh spells a 422 like a 502, so a refused anchor would sleep out the ladder.
    # `</dev/null` keeps gh off the loop's stdin. A lost finding raises the hold below.
    gh api -X POST "repos/${GH_REPO}/pulls/${PR}/comments" --input "$one" \
      >/dev/null </dev/null || {
      failed=$((failed + 1))
      echo "::warning::GitHub refused this finding; its text survives only here:" >&2
      cat "$one" >&2
      # A rendering jq cannot do falls back to the raw payload.
      jq -r '"#### `" + .path + "`" + (if .line then ":" + (.line | tostring) else "" end)
             + "\n\n" + .body + "\n"' "$one" \
        >"${salvage_dir}/$(printf '%05d' "$failed")" ||
        cp "$one" "${salvage_dir}/$(printf '%05d' "$failed")"
    }
  done <<<"$payload_comments"
  rm -f "$one"
  echo "posted $((total - failed)) of ${total} findings as individual review comments" >&2

  # The refused findings' own text, onto the PR. Never fatal: it must not cost the summary review.
  salvage_links=""
  salvage_lost="$(mktemp)"
  ((failed == 0)) ||
    salvage_links="$(post_salvaged_findings "$salvage_dir" "$failed" "$salvage_lost")" ||
    salvage_links=""
  rm -rf "$salvage_dir"

  # Re-deciding severities here would be a second copy of the gate's predicate.
  # One line for report-reviewer-shortfall.sh. ANY lost finding is reported, whatever its severity.
  if ((failed > 0)); then
    local where="the run log"
    # A PARTIAL loss still names the run log: the links alone would read as the whole set.
    if [[ -n "$salvage_links" ]]; then
      where="$(tr '\n' ' ' <<<"$salvage_links")"
      [[ ! -s "$salvage_lost" ]] || where+="and the run log"
    fi
    printf '%d of %d findings could not be posted as review threads, so the merge is held; their text is in %s\n' \
      "$failed" "$total" "${where% }" >>"${REVIEWER_SHORTFALL_FILE:-/dev/stderr}"
  fi
  rm -f "$salvage_lost"

  # The summary review carries no comments, so no anchor can refuse it: this post MUST succeed,
  # and a failure is a hard red. A refused finding adds UNPOSTED_FINDINGS_MARKER, which holds.
  local body shortfall_marker=""
  ((failed == 0)) || shortfall_marker=$'\n'"$UNPOSTED_FINDINGS_MARKER"
  body="$(mktemp)"
  {
    printf '%s\n%s%s\n\n' "$DEGRADED_REVIEW_MARKER" "$READ_STAMP" "$shortfall_marker"
    printf '<sub>GitHub refused this review as one payload, so %d of its %d findings were posted as individual comments.</sub>\n\n' "$((total - failed))" "$total"
    cat "${PR_INPUT_DIR}/review-summary.txt"
  } >"$body"
  retry gh api -X POST "repos/${GH_REPO}/pulls/${PR}/reviews" \
    -f "event=COMMENT" -F body=@"$body" >/dev/null
  rm -f "$body"
  echo "recorded the read as a COMMENT review" >&2
  raise_hold_if_short "$failed"
}

# A non-zero exit from the reader means the reviewer wrote no valid review.json: a RED step,
# so a broken reviewer cannot masquerade as a clean pass.
if ! status="$(REVIEW_READ="$REVIEW_READ" node "$_SCRIPT_DIR/post-pr-review.mjs")"; then
  echo "::error::the reviewer wrote no valid review.json — it likely crashed; see the reader's diagnostics above" >&2
  exit 1
fi
if [[ "$status" != "PAYLOAD" ]]; then
  echo "no structured review to post" >&2
  exit 0
fi

# The read stamp goes on the payload's own summary body, the ONE post that records the read.
stamped_payload="$(mktemp)"
jq --arg stamp "$READ_STAMP" '.body = ((.body // "") + "\n\n" + $stamp)' \
  "${PR_INPUT_DIR}/review-payload.json" >"$stamped_payload"

api_err="$(mktemp)"
trap 'rm -f "$api_err" "$stamped_payload"' EXIT
if gh api -X POST "repos/${GH_REPO}/pulls/${PR}/reviews" \
  --input "$stamped_payload" >/dev/null 2>"$api_err"; then
  echo "posted structured review with inline comments" >&2
  raise_hold_if_short 0
  exit 0
fi

# gh names which comment GitHub refused, so the reason goes onto the log.
cat "$api_err" >&2
echo "::warning::the reviews API rejected the whole structured review; posting its findings comment-by-comment instead" >&2
: "${HEAD_SHA:?HEAD_SHA required to anchor the degraded review comments}"
post_review_comment_by_comment
