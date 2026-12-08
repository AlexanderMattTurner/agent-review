#!/usr/bin/env bash
# kcov-exclude: a GitHub Actions step body with a behavioral suite: the suite runs the real
#   script as `bash <script>` against a localhost GitHub, so the branches are asserted but
#   no run is ever traced.
# Post the review agent's structured findings as ONE GitHub PR review with inline, line-anchored
# comments and (where offered) one-click suggested edits. post-pr-review.mjs builds the reviews-API
# payload from review.json; this posts it.
#
# The reviews API is ALL-OR-NOTHING, so one comment GitHub refuses throws away a read that costs
# tens of dollars — and throws it away INVISIBLY, because an issue comment is not a review:
# decide-pr-review-trigger.sh then reads the PR as never reviewed and the next push buys the whole
# read again, while review-findings-gate.sh holds the merge on a review sitting right there. A
# rejection therefore DEGRADES: each finding posts as its own comment, so a bad anchor costs one
# finding, and the summary posts as a real COMMENT review, which is what records the read. Any
# finding still refused is a reviewer defect: its text posts as a PR comment, one line naming
# the loss goes to REVIEWER_SHORTFALL_FILE for report-reviewer-shortfall.mjs, and the summary
# carries UNPOSTED_FINDINGS_MARKER, on which review-findings-gate.sh holds the merge. A read that
# fell short (findings refused, or files unread) also opens the hold thread a person may resolve.
#
# Requires: gh authenticated (GH_TOKEN), GH_REPO, PR, PR_INPUT_DIR; node with the scripts on the
# module path. HEAD_SHA (the PR head sha) pins the review to the reviewed commit, and the degraded
# path and the hold thread need it to anchor a comment at all. REVIEWER_SHORTFALL_FILE is optional.
set -euo pipefail

: "${PR:?PR number required}"
: "${GH_REPO:?GH_REPO required}"
: "${PR_INPUT_DIR:?PR_INPUT_DIR required}"

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# WHOLE_DIFF_READ_MARKER — stamped on the summary review below. It is what makes this
# read spend the PR's budget; an unstamped review counts for nothing, so a crash before
# the summary leaves the read unrecorded and the next push buys it again.
# shellcheck source=.github/reviewer/lib/pr-reviews.bash
source "$_SCRIPT_DIR/lib/pr-reviews.bash"
# shellcheck source=.github/reviewer/lib/review-threads.bash
source "$_SCRIPT_DIR/lib/review-threads.bash"

# The coverage stamp, off the record prepare wrote: which commits this read
# covered and which budget paid. Stamped beside the read marker on BOTH posting
# paths, so a reader can tell an unresolved finding from a push nobody read.
# Required, never defaulted: a review with no stamp reads as covering the commit
# GitHub recorded it against, which for a delta read is a claim over the whole
# diff.
COVERAGE_FILE="${PR_INPUT_DIR}/coverage.json"
[[ -f "$COVERAGE_FILE" ]] || {
  echo "::error::missing ${COVERAGE_FILE} — refusing to post a review that cannot say what it read" >&2
  exit 1
}
COVERAGE_STAMP="$(coverage_stamp_of "$COVERAGE_FILE")"
# What the summary review carries to record the read. A sharded read that lost a leg
# (merge-shard-reviews.mjs wrote INCOMPLETE_FILE) carries neither the read marker nor
# the coverage stamp, so it spends no budget and claims no head, and the next push
# buys a whole read. report-reviewer-shortfall.mjs names the files no leg read, and
# the merge gate holds on the marker until a complete read.
INCOMPLETE_FILE="${PR_INPUT_DIR}/incomplete-read.txt"
READ_STAMP="${WHOLE_DIFF_READ_MARKER}"$'\n'"${COVERAGE_STAMP}"
[[ ! -f "$INCOMPLETE_FILE" ]] || READ_STAMP="$INCOMPLETE_READ_MARKER"
# Which budget paid, for the reader that marks each finding of an accumulated read.
REVIEW_READ="$(jq -r '.read // "first"' "$COVERAGE_FILE")"

# raise_hold_if_short <refused-findings> — open the hold thread for a read that fell short,
# AFTER the review that carries its shortfall marker: shortfall_hold_overridden accepts only
# a thread at least as new as that review. A failed raise is a red step, and the merge stays
# held on the marker, because only a written answer on a thread can stand in for the read.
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

# The reviewer posts with the workflow GITHUB_TOKEN, so its threads are authored by this bot, and
# GraphQL returns an app bot's login without the REST `[bot]` suffix.
export REVIEWER_LOGIN_BARE="github-actions"

# DEGRADED_REVIEW_MARKER (lib/review-markers.bash) is stamped on the summary review, and read back
# below to keep the degraded path idempotent. Exported because the jq program that looks for it
# runs in a `gh` process.
export DEGRADED_REVIEW_MARKER

# Whether this head already carries a completed degraded review by the reviewer, keyed on marker AND
# authorship — the same precision as the gate's own read, so a non-reviewer comment quoting the
# marker cannot skip a real post. It covers the re-run of a job that got all the way through; a run
# that crashed between the comments and the summary leaves no marker, so its comments do duplicate —
# the deliberate cost of posting the comments first. Called as an `if` condition, so a read that
# fails outright answers "not posted" — the direction that records the read again rather than losing
# it.
degraded_review_already_posted() {
  local reviews
  reviews="$(retry_stdout gh api --paginate "repos/${GH_REPO}/pulls/${PR}/reviews" \
    --jq '.[] | select((.user.login // "" | sub("\\[bot\\]$"; "")) == env.REVIEWER_LOGIN_BARE)
              | select((.body // "") | contains(env.DEGRADED_REVIEW_MARKER)) | .id')"
  [[ -n "${reviews%%$'\n'*}" ]]
}

# GitHub refuses an issue-comment body over 65536 characters, and one comment per finding would
# send a notification per finding, so the salvaged text is packed into as few comments as fit.
# Overridable so a test can reach the multi-part path without an absurd review.json.
SALVAGE_BODY_LIMIT="${SALVAGE_BODY_LIMIT:-60000}"
SALVAGE_MARKER="<!-- salvaged-review-findings -->"

# Post the refused findings' text as PR comments — an issue comment carries no anchor, so nothing
# in the diff can refuse it. Prints each comment's URL on stdout for the shortfall report to link,
# and appends the number of each part GitHub refused to LOST_PARTS, so the report can keep the
# run-log fallback for a PARTIAL loss — links alone would read as the complete set. The gate reads
# review THREADS, so these comments gate nothing.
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
      # A finding over the limit is truncated rather than dropped: GitHub refuses the whole comment
      # on the overflow, and half a finding still names which one to go read in the log. The cut
      # drops the last line, so it never ends the body on the partial UTF-8 sequence a byte cut can
      # leave — an invalid byte is what gets the comment refused, which is what this path avoids.
      # A tenth of the limit is held back for the marker, so the cut body plus it still fits.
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
  # A refused part must not stop the parts after it, and must not pass for posted either: the report
  # links what landed, so a silent loss leaves a reader a list that looks complete and is not.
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
# the read. Comments go FIRST: a crash between the two halves must leave the PR unreviewed (red
# gate, another read) rather than reviewed with its findings missing (green gate, nobody holding the
# merge).
post_review_comment_by_comment() {
  local one salvage_dir salvage_links salvage_lost total=0 failed=0 comment payload_comments
  if degraded_review_already_posted; then
    echo "degraded review already posted for PR ${PR}; not re-posting" >&2
    return 0
  fi
  # Captured, not piped: a here-string keeps jq's exit status, where a process substitution discards
  # it and an unreadable payload would degrade to "zero findings" — a read recorded as clean that
  # nobody made.
  payload_comments="$(jq -c '.comments[]' "${PR_INPUT_DIR}/review-payload.json")" || {
    echo "::error::could not read the review payload's comments" >&2
    return 1
  }
  one="$(mktemp)"
  salvage_dir="$(mktemp -d)"
  # An empty capture is zero findings, but a here-string feeds one empty LINE.
  [[ -z "$payload_comments" ]] || while IFS= read -r comment; do
    total=$((total + 1))
    # The comment object VERBATIM plus the anchor commit, never rebuilt field by field, so
    # start_line and start_side on a multi-line finding ride along and every value keeps the JSON
    # type the reviews payload gave it.
    jq -n --argjson c "$comment" --arg sha "$HEAD_SHA" '$c + {commit_id: $sha}' >"$one"
    # No `retry`: it re-runs on ANY nonzero and gh spells a 422 and a 502 the same way, so a refused
    # anchor would sleep out the whole ladder — 30 seconds each over sixty findings is the job's
    # timeout. `</dev/null` keeps gh off the loop's stdin, the comment stream it would otherwise
    # eat. A blip that loses one finding raises the hold below, so it is visible and never silent.
    gh api -X POST "repos/${GH_REPO}/pulls/${PR}/comments" --input "$one" \
      >/dev/null </dev/null || {
      failed=$((failed + 1))
      # A refused finding has no thread, so its text has to survive somewhere else: this log line,
      # which dies with the run, and the salvage comment below, which does not.
      echo "::warning::GitHub refused this finding; its text survives only here:" >&2
      cat "$one" >&2
      # A rendering jq cannot do falls back to the raw payload: the text is what must survive,
      # and a half-formatted finding still names itself.
      jq -r '"#### `" + .path + "`" + (if .line then ":" + (.line | tostring) else "" end)
             + "\n\n" + .body + "\n"' "$one" \
        >"${salvage_dir}/$(printf '%05d' "$failed")" ||
        cp "$one" "${salvage_dir}/$(printf '%05d' "$failed")"
    }
  done <<<"$payload_comments"
  rm -f "$one"
  echo "posted $((total - failed)) of ${total} findings as individual review comments" >&2

  # The refused findings' own text, onto the PR. A run log ages out and needs an Actions reader; a
  # PR comment is where the PR's author is already looking. Never fatal: losing the salvage must not
  # cost the summary review below, which is what records that the read happened at all.
  salvage_links=""
  salvage_lost="$(mktemp)"
  ((failed == 0)) ||
    salvage_links="$(post_salvaged_findings "$salvage_dir" "$failed" "$salvage_lost")" ||
    salvage_links=""
  rm -rf "$salvage_dir"

  # One line for report-reviewer-shortfall.mjs. ANY lost finding is reported — which severities
  # gate is review-findings-gate.sh's question, and re-deciding it here would be a second copy of
  # that predicate, free to disagree with it.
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

  # The summary review carries no comments, so nothing in it can be refused for a bad anchor: this
  # is the post that MUST succeed, and a failure here is a hard red — an unrecorded read is one the
  # next push pays for again. A refused finding adds UNPOSTED_FINDINGS_MARKER to it, which is what
  # holds the merge: the finding has no thread of its own to hold it.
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

# A non-zero exit from the reader means the reviewer wrote no valid review.json: it crashed before
# writing its verdict. Surface that as a RED step, so a broken reviewer cannot masquerade as a clean
# pass. The `if !` form suspends `set -e` for the substitution, so the script reacts to the failure
# instead of dying on it.
if ! status="$(REVIEW_READ="$REVIEW_READ" node "$_SCRIPT_DIR/post-pr-review.mjs")"; then
  echo "::error::the reviewer wrote no valid review.json — it likely crashed; see the reader's diagnostics above" >&2
  exit 1
fi
if [[ "$status" != "PAYLOAD" ]]; then
  echo "no structured review to post" >&2
  exit 0
fi

# The read stamp goes on the payload's own summary body, so the ONE post that records
# this read is the one that carries it. jq rather than a rebuild: every other field,
# and every comment, rides through untouched with the type the payload gave it.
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

# The rejection reason onto the log, where the next reader of the warning needs it: gh names which
# comment GitHub refused, and without it the degraded path fires with nothing recording why.
cat "$api_err" >&2
echo "::warning::the reviews API rejected the whole structured review; posting its findings comment-by-comment instead" >&2
: "${HEAD_SHA:?HEAD_SHA required to anchor the degraded review comments}"
post_review_comment_by_comment
