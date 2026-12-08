#!/usr/bin/env bash
# kcov-exclude: a behavioral suite runs it as `bash <script>`, so no run is traced.
# Fetch the untrusted PR diff + metadata and run them through the
# agent-sanitizer (sanitize-pr-input.mjs) BEFORE the review agent sees them.
# The agent reads only the sanitized files this writes, never the raw
# `gh pr diff`, so an injection payload hidden in the diff cannot reach it intact.
#
# Above MAX_DIFF_LINES the diff no longer fits one model context, so this
# SHARDS it per-file and emits the shard list for parallel reads. No size skips
# the read. A diff GitHub refuses to serve (over 300 files, or too large) is built
# from a git fetch of the merge base and the head instead, then routed by size
# like any other.
#
# A READ=delta run covers only the pushes after SINCE. An author outside the
# repository may start at most MAX_UNTRUSTED_READ_LEGS read legs.
# ROOT_CAUSE_EVIDENCE=true (optional) also writes $PR_INPUT_DIR/evidence.md.
#
# Requires: gh authenticated (GH_TOKEN/GH_REPO), node + `pnpm install` done.
# Env: PR, PR_INPUT_DIR, HEAD_SHA, MAX_UNTRUSTED_READ_LEGS; READ (first|delta,
# default first), SINCE (the covered head a delta read starts after),
# REVIEWER_SHA, ELIDE_COMMAND, REVIEW_LABEL and the size bounds below are optional.
# Emits to GITHUB_OUTPUT: diff_lines, sharded, stale, withheld, shards,
# shard_count (the last two written by shard-pr-diff.py). Writes into
# $PR_INPUT_DIR: diff.txt/meta.txt, context.txt, coverage.json,
# sanitizer-report.txt, shards/, and withheld.txt for a withheld read.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Every `gh` read below retries: one transient 5xx here reds the required gate.
# shellcheck source=.github/reviewer/lib-ci-retry.sh disable=SC1091
source "$here/lib-ci-retry.sh"
# shellcheck source=.github/reviewer/lib/review-threads.bash disable=SC1091
source "$here/lib/review-threads.bash"
# shellcheck source=.github/reviewer/lib/pr-reviews.bash disable=SC1091
source "$here/lib/pr-reviews.bash"

: "${PR:?PR number required}"
: "${PR_INPUT_DIR:?PR_INPUT_DIR required}"
: "${GH_REPO:?GH_REPO required — owner/name for the review-thread read}"
: "${HEAD_SHA:?HEAD_SHA required — the head this read covers}"
READ="${READ:-first}"
SINCE="${SINCE:-}"
REVIEWER_SHA="${REVIEWER_SHA:-}"

# The single-context cap: about 13.6 tokens a line, so 12k lines is roughly 163k
# tokens against a 200k window.
MAX_DIFF_LINES="${MAX_DIFF_LINES:-12000}"
# The legs run in parallel, so the review's wall-clock is one leg's read; a
# smaller shard trades that for a finding likelier to fall across a boundary.
SHARD_MAX_LINES="${SHARD_MAX_LINES:-4000}"
# GitHub runs at most 256 jobs from one matrix; past that, shards grow instead.
MAX_SHARDS="${MAX_SHARDS:-256}"
# Required: review.yaml's input owns the number. A leading zero would read as octal.
MAX_UNTRUSTED_READ_LEGS="${MAX_UNTRUSTED_READ_LEGS:?MAX_UNTRUSTED_READ_LEGS required — review.yaml passes its max-untrusted-read-legs input}"
[[ "$MAX_UNTRUSTED_READ_LEGS" =~ ^(0|[1-9][0-9]{0,2})$ ]] || {
  echo "max-untrusted-read-legs must be a whole number from 0 to 999 with no leading zero, not '$MAX_UNTRUSTED_READ_LEGS'" >&2
  exit 1
}
REVIEW_LABEL="${REVIEW_LABEL:-needs-auto-review}"

mkdir -p "$PR_INPUT_DIR" # bare-mkdir-ok: Linux CI runner (no BSD mkdir -p symlink semantics)

emit_output() {
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf '%s\n' "$1" >>"$GITHUB_OUTPUT"
  fi
}

# Materialize the raw diff OUTSIDE the agent-readable input dir, so only the
# SANITIZED diff.txt ever reaches the reviewer.
raw_diff="$(mktemp)"
gh_err="$(mktemp)"
meta_pr="$(mktemp)"
meta_pages="$(mktemp)"
meta_raw="$(mktemp)"
meta_threads="$(mktemp)"
sanitizer_crash="$(mktemp)"
evidence_raw="$(mktemp)"
trap 'rm -f "$raw_diff" "$gh_err" "$meta_pr" "$meta_pages" "$meta_raw" "$meta_threads" "$sanitizer_crash" "$evidence_raw"' EXIT

# GitHub refuses `gh pr diff` above 300 CHANGED FILES or for a diff too large to
# render. That is an ANSWER, not a blip, so it exits 3, which the retry excludes.
gh_pr_diff_once() {
  # `--allow-escape-sequences` is safe here: these bytes reach only the
  # sanitizer below, never a real terminal.
  gh pr diff "$PR" --allow-escape-sequences 2>"$gh_err" && return 0
  # Echoed per attempt, so a retry that succeeds still logs WHAT GitHub answered.
  cat "$gh_err" >&2
  grep -qiE 'exceeded the maximum number of|too_large' "$gh_err" && return 3
  return 1
}

# The diff GitHub would not serve, built by git from the merge base and the head.
# INVARIANT — the PR's commits are DATA here: they land in a scratch bare
# repository with no work tree, and `--no-ext-diff --no-textconv` keeps any diff
# driver from running, so nothing the PR wrote is executed. The compare API names
# the merge base, so this is the same three-dot diff `gh pr diff` serves.
fetch_pr_diff_with_git() {
  local out="$1" base merge_base scratch rc=0
  base="$(retry_stdout gh pr view "$PR" --json baseRefOid --jq .baseRefOid)"
  merge_base="$(retry_stdout gh api "repos/{owner}/{repo}/compare/${base}...${HEAD_SHA}?per_page=1" \
    --jq .merge_base_commit.sha)"
  scratch="$(mktemp -d)"
  git init -q --bare "$scratch"
  # gh is the credential helper, so a private repository fetches with GH_TOKEN.
  retry git -C "$scratch" -c credential.helper= -c 'credential.helper=!gh auth git-credential' \
    fetch -q --no-tags --depth=1 "${GITHUB_SERVER_URL:-https://github.com}/${GH_REPO}.git" \
    "$merge_base" "$HEAD_SHA" || rc=$?
  ((rc != 0)) || git -C "$scratch" diff --no-ext-diff --no-textconv "$merge_base" "$HEAD_SHA" >"$out" || rc=$?
  rm -rf "$scratch"
  return "$rc"
}

fetch_whole_pr_diff() {
  local out="$1" diff_rc=0
  RETRY_EXIT_CODES=1 retry_stdout gh_pr_diff_once >"$out" || diff_rc=$?
  ((diff_rc == 0)) && return 0
  ((diff_rc == 3)) || return "$diff_rc"
  echo "gh pr diff refused this PR's diff; building it with git instead" >&2
  fetch_pr_diff_with_git "$out"
}

fetch_whole_pr_diff "$raw_diff"

# The head, re-read AFTER the diff fetch, so a push inside the fetch window is
# never stamped as covered by a read that never saw it.
pr_state="$(retry_stdout gh pr view "$PR" --json headRefOid,baseRefOid)"
live_head="$(jq -r '.headRefOid // ""' <<<"$pr_state")"
base_sha="$(jq -r '.baseRefOid // ""' <<<"$pr_state")"
if [[ -z "$live_head" ]]; then
  echo "the live-head read returned nothing; refusing to claim coverage of a commit it cannot name" >&2
  exit 1
fi
if [[ "$live_head" != "$HEAD_SHA" ]]; then
  emit_output "stale=true"
  emit_output "sharded=false"
  echo "the head moved ($HEAD_SHA -> $live_head) during the fetch; this run reads nothing" >&2
  exit 0
fi
emit_output "stale=false"

# Printed with workflow commands off: the sanitizer's error can quote the PR's own
# text, and a `::add-mask::` line in that text must not act on this log.
print_untrusted() {
  local token
  token="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  echo "::stop-commands::${token}" >&2
  cat "$1" >&2
  echo "::${token}::" >&2
}

# sanitize_into <diff|metadata> <out> <report> — stdin is the raw text.
# The sanitizer fails open when the package throws on this input, so a non-zero
# exit is a broken install: the job goes red with the reason in the log.
sanitize_into() {
  local what="$1" out="$2" report="$3"
  if ! SANITIZER_CRASH_LOG="$sanitizer_crash" node "$here/sanitize-pr-input.mjs" >"$out" 2>"$report"; then
    echo "::error::the sanitizer crashed on the ${what}" >&2
    print_untrusted "$report"
    exit 1
  fi
  if [[ -s "$sanitizer_crash" ]]; then
    echo "::warning::agent-sanitizer threw on the ${what}; it was passed through as the report describes" >&2
    print_untrusted "$sanitizer_crash"
    : >"$sanitizer_crash"
  fi
}

# The caller's own elider, run BEFORE the sanitizer, whose cost is per byte.
# ELIDE_COMMAND is a command LINE in the CALLER's checkout that rewrites the raw
# diff at `$1` in place; it is never word-split, which would drop its quoting.
if [[ -n "${ELIDE_COMMAND:-}" ]]; then
  bash -c "$ELIDE_COMMAND" -- "$raw_diff"
fi

sanitize_into diff "${PR_INPUT_DIR}/diff.txt" "${PR_INPUT_DIR}/diff.report.txt" <"$raw_diff"

# A delta read narrows the SANITIZED diff to the files the compare API says the
# pushes after SINCE touched. Only `ahead` licenses that: a rebase answers
# `diverged`, and 300 files is GitHub's page limit. Both read the WHOLE diff again.
COVERAGE_SCOPE=whole
if [[ "$READ" == "delta" && -n "$SINCE" ]]; then
  compare_rc=0
  compare="$(retry_stdout gh api "repos/{owner}/{repo}/compare/${SINCE}...${HEAD_SHA}" 2>/dev/null)" || compare_rc=$?
  compare_status=""
  compare_files=0
  if ((compare_rc == 0)); then
    compare_status="$(jq -r '.status // ""' <<<"$compare")"
    compare_files="$(jq -r '[.files[]? | .filename] | length' <<<"$compare")"
  fi
  if ((compare_rc == 0)) && [[ "$compare_status" == "ahead" ]] && ((compare_files > 0 && compare_files < 300)); then
    changed_paths="$(mktemp)"
    narrowed="$(mktemp)"
    jq -r '.files[]? | .filename' <<<"$compare" >"$changed_paths"
    python3 "$here/narrow-diff-to-paths.py" \
      --diff "${PR_INPUT_DIR}/diff.txt" --paths "$changed_paths" --out "$narrowed"
    # A narrowing that kept no file (a revert) would stamp `since:` over an empty
    # read and report the pushes as read, so read the whole diff instead.
    if grep -q '^diff --git ' "$narrowed"; then
      mv "$narrowed" "${PR_INPUT_DIR}/diff.txt"
      COVERAGE_SCOPE="since:${SINCE}"
      echo "delta read: ${compare_files} file(s) changed since ${SINCE}" >&2
    else
      echo "delta read: no file changed since ${SINCE} has a section in this diff, so this reads the whole diff again" >&2
    fi
    rm -f "$changed_paths" "$narrowed"
  else
    echo "delta read: compare says '${compare_status:-unreadable}' over ${compare_files} file(s), so this reads the whole diff again" >&2
  fi
fi

# The coverage record every later reader trusts, stamped onto the posted review.
jq -n --arg head "$HEAD_SHA" --arg base "$base_sha" --arg reviewer "$REVIEWER_SHA" \
  --arg read "$READ" --arg scope "$COVERAGE_SCOPE" --arg since "$SINCE" \
  '{head: $head, base: $base, reviewer: $reviewer, read: $read, scope: $scope, since: $since}' \
  >"${PR_INPUT_DIR}/coverage.json"

# The base tree's OTHER mentions of the identifiers this diff changes. The
# workspace is the trusted default branch, so this needs no sanitizer pass.
python3 "$here/build-review-context.py" \
  --diff "${PR_INPUT_DIR}/diff.txt" --out "${PR_INPUT_DIR}/context.txt" --repo-dir .

# Advisory evidence that quotes PR text, so it takes the sanitizer pass. A builder
# that dies leaves a file saying so, never a red prepare job.
if [[ "${ROOT_CAUSE_EVIDENCE:-false}" == true ]]; then
  if ! python3 "$here/build-review-evidence.py" --pr "$PR" --head "$HEAD_SHA" --out "$evidence_raw"; then
    echo "::warning::build-review-evidence.py failed, so every evidence section is not known" >&2
    printf '# Root-cause evidence for PR #%s\n\n- not known: the evidence builder failed; the prepare job log says why.\n' \
      "$PR" >"$evidence_raw"
  fi
  sanitize_into evidence "${PR_INPUT_DIR}/evidence.md" "${PR_INPUT_DIR}/evidence.report.txt" <"$evidence_raw"
fi

# Counted on the SANITIZED diff, and after the elision, so every downstream
# budget is spent on lines a review can act on.
diff_lines="$(wc -l <"${PR_INPUT_DIR}/diff.txt" | tr -d '[:space:]')"
emit_output "diff_lines=$diff_lines"

# The files API stops at 3000 entries, so `changedFiles` says when the list is
# short. The payloads go to FILES, not jq's argv, which dies with E2BIG at ~2 MB.
retry_stdout gh pr view "$PR" --json title,body,author,baseRefName,changedFiles >"$meta_pr"
retry_stdout gh api --paginate --slurp "repos/{owner}/{repo}/pulls/${PR}/files" >"$meta_pages"
# The RESOLVED review threads, as untrusted as the body.
fetch_review_threads "${GH_REPO%%/*}" "${GH_REPO#*/}" "$PR" \
  '[.[] | select(.isResolved) | {path, line, comments: [.comments.nodes[] | {author: .author.login, body}]}]' 20 |
  jq -s 'add // []' >"$meta_threads"
jq -n --slurpfile pr "$meta_pr" --slurpfile pages "$meta_pages" --slurpfile threads "$meta_threads" \
  '$pr[0] + {resolved_threads: $threads[0], files: [$pages[0][][] | {path: .filename, additions, deletions, status}]}' >"$meta_raw"
sanitize_into metadata "${PR_INPUT_DIR}/meta.txt" "${PR_INPUT_DIR}/meta.report.txt" <"$meta_raw"

report="${PR_INPUT_DIR}/sanitizer-report.txt"
{
  if [[ -s "${PR_INPUT_DIR}/diff.report.txt" ]]; then
    echo "## Diff"
    cat "${PR_INPUT_DIR}/diff.report.txt"
  fi
  if [[ -s "${PR_INPUT_DIR}/meta.report.txt" ]]; then
    echo "## Metadata"
    cat "${PR_INPUT_DIR}/meta.report.txt"
  fi
  if [[ -s "${PR_INPUT_DIR}/evidence.report.txt" ]]; then
    echo "## Evidence"
    cat "${PR_INPUT_DIR}/evidence.report.txt"
  fi
} >"$report"

# An empty report means nothing was neutralized, and the reviewer then says nothing about it.
if [[ -s "$report" ]]; then
  echo "sanitizer neutralized injection-shaped content; see ${report}" >&2
fi

# Size routing below happens AFTER sanitization and elision, so the shards are slices of exactly
# what the reviewer would otherwise read.
# PROBLEM CLASS — an author outside the repository spending the caller's credentials.
# INVARIANT — this refusal bounds that spend: past MAX_UNTRUSTED_READ_LEGS, an
# author GitHub does not name OWNER, MEMBER or COLLABORATOR gets no read until the pull request carries REVIEW_LABEL, which
# only a person with triage access can add. The gate holds on the withheld read.
withhold_untrusted_fan_out() {
  local legs="$1" facts association
  if ((legs <= MAX_UNTRUSTED_READ_LEGS)); then
    emit_output "withheld=false"
    return 0
  fi
  # Plain assignments, so a failed read stops the run rather than reading as trusted.
  facts="$(pr_author_facts "$GH_REPO" "$PR")"
  association="$(jq -r '.association' <<<"$facts")"
  if jq -e --arg label "$REVIEW_LABEL" '.trusted or any(.labels[]; . == $label)' <<<"$facts" >/dev/null; then
    emit_output "withheld=false"
    return 0
  fi
  printf "The diff needs %d read legs, and an author whose association is %s may start at most %d. A maintainer adds the \`%s\` label to start the read.\n" \
    "$legs" "${association:-unknown}" "$MAX_UNTRUSTED_READ_LEGS" "$REVIEW_LABEL" >"${PR_INPUT_DIR}/withheld.txt"
  emit_output "withheld=true"
  echo "withheld the read: ${legs} legs for an author whose association is ${association:-unknown}, over the cap of ${MAX_UNTRUSTED_READ_LEGS}" >&2
}

if ((diff_lines <= MAX_DIFF_LINES)); then
  emit_output "sharded=false"
  withhold_untrusted_fan_out 1
  exit 0
fi

python3 "$here/shard-pr-diff.py" \
  --diff "${PR_INPUT_DIR}/diff.txt" \
  --out-dir "${PR_INPUT_DIR}/shards" \
  --max-lines "$SHARD_MAX_LINES" \
  --max-shards "$MAX_SHARDS"

emit_output "sharded=true"
echo "diff ${diff_lines} lines exceeds MAX_DIFF_LINES=${MAX_DIFF_LINES}; sharded for a fan-out review" >&2
# A plain assignment, so an unreadable manifest stops the run here instead of
# counting as zero legs, which no cap would withhold.
legs="$(jq -e '.shards | length' "${PR_INPUT_DIR}/shards/manifest.json")"
withhold_untrusted_fan_out "$legs"
