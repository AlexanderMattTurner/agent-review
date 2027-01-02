#!/usr/bin/env bash
# kcov-exclude: a behavioral suite runs it as `bash <script>`, so no run is traced.
# Run review-findings-gate.sh for EVERY pull request a merge-group batch carries, and
# exit non-zero when any of them is red or undecided.
#
# PROBLEM CLASS — a merge-queue job that gates only the pull request its ref names.
#
# Env: GH_TOKEN, GH_REPO, MG_BASE_REF, MG_HEAD_SHA, MG_REF, SEVERITY_CONFIG, and the
# gate's own optional settings. REPORT_SHA must be unset: in the queue the job's own
# conclusion is the report.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[[ -z "${REPORT_SHA:-}" ]] || {
  echo "REPORT_SHA is set, but the merge-queue leg reports through its exit code" >&2
  exit 1
}

prs="$(bash "$here/merge-group-prs.sh")"
red=()
while IFS= read -r pr; do
  [[ -n "$pr" ]] || continue
  if ! PR="$pr" bash "$here/review-findings-gate.sh" </dev/null; then
    red+=("$pr")
  fi
done <<<"$prs"

if ((${#red[@]} > 0)); then
  echo "::error::the review gate is red for pull request(s): ${red[*]}" >&2
  exit 1
fi
echo "the review gate is green for every pull request in the batch" >&2
