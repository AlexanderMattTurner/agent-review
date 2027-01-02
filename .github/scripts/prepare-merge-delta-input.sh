#!/usr/bin/env bash
# Prepare the input for the merge-delta reviewer: fetch the PR head's commits as
# DATA (never checked out, so no PR-authored code runs), render the --remerge-diff of
# the PR's OWN merge commits, and sanitize it.
#
# Requires: GH_TOKEN, PR, PR_INPUT_DIR; a base checkout with fetch-depth: 0 (so
# the merge-base is present) and node + agent-sanitizer on the module path.
# Emits has_deltas=true|false to GITHUB_OUTPUT. When true, writes into $PR_INPUT_DIR:
#   merge-delta.txt            — the sanitized remerge-diff report
#   merge-delta.report.txt     — what the sanitizer neutralized (if anything)
set -euo pipefail

: "${PR:?PR number required}"
: "${PR_INPUT_DIR:?PR_INPUT_DIR required}"

mkdir -p "$PR_INPUT_DIR"
[[ -d "$PR_INPUT_DIR" ]] || {
  echo "::error::could not create PR_INPUT_DIR ($PR_INPUT_DIR)" >&2
  exit 1
}

emit_output() {
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf '%s\n' "$1" >>"$GITHUB_OUTPUT"
  fi
}

raw="$(mktemp)"
err="$(mktemp)"
trap 'rm -f "$raw" "$err"' EXIT

# Per-command auth keeps the checkout's persist-credentials:false intact. Every PR has a
# refs/pull/N/head, so a failed fetch is never a skip.
auth="AUTHORIZATION: basic $(printf 'x-access-token:%s' "${GH_TOKEN:-}" | base64 | tr -d '\n')"
if ! timeout --kill-after=10 60 git -c "http.https://github.com/.extraheader=${auth}" \
  fetch --no-tags --quiet origin "+refs/pull/${PR}/head:refs/remotes/pr/head"; then
  echo "::error::could not fetch refs/pull/${PR}/head as data — cannot review this PR's merge deltas" >&2
  exit 1
fi
head_sha="$(git rev-parse refs/remotes/pr/head)"
mb="$(git merge-base "$(git rev-parse HEAD)" "$head_sha")" || {
  echo "::error::no merge-base between the base and PR head ${head_sha} — cannot scope the merge deltas" >&2
  exit 1
}

# The renderer raises on a merge it cannot reconstruct (an octopus merge).
if ! BASE_SHA="$mb" HEAD_SHA="$head_sha" \
  python3 .github/scripts/remerge-diff-report.py >"$raw" 2>"$err"; then
  echo "::error::the merge-delta renderer refused or failed — this PR's merges need a manual review, not a silent skip:" >&2
  cat "$err" >&2
  exit 1
fi

if [[ -s "$raw" ]]; then
  if ! node .github/reviewer/sanitize-pr-input.mjs \
    <"$raw" >"${PR_INPUT_DIR}/merge-delta.txt" 2>"$err"; then
    # Workflow commands are off while the error prints: it can quote PR text.
    echo "::error::the sanitizer crashed on the merge deltas:" >&2
    token="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
    echo "::stop-commands::${token}" >&2
    cat "$err" >&2
    echo "::${token}::" >&2
    exit 1
  fi
  mv "$err" "${PR_INPUT_DIR}/merge-delta.report.txt"
  emit_output "has_deltas=true"
else
  emit_output "has_deltas=false"
fi
