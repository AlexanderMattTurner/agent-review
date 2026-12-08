# shellcheck shell=bash
# Contract: sourced into strict-mode (set -euo pipefail) callers; do not re-set shell options.
#
# The hidden HTML-comment markers the reviewer stamps on its reviews and threads,
# bound as bash variables from lib/shared-names.json.
#
# PROBLEM CLASS — a review marker spelled once in bash and again in JavaScript.
# lib-reviews.mjs and post-pr-review.mjs read the same table, so a rename cannot
# leave a bash reader looking for a string no writer emits.
#
# The values are fixed data, so a missing file or key fails loudly here rather than
# binding an empty marker that every `contains` test would match.

_REVIEW_MARKERS_JSON="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/shared-names.json"

# _review_marker <key> — one value from `.review_markers`, or exit non-zero.
_review_marker() {
  jq -er --arg k "$1" '.review_markers[$k] | select(type == "string" and length > 0)' \
    "$_REVIEW_MARKERS_JSON"
}

# shellcheck disable=SC2034 # read by the sourcing scripts
{
  WHOLE_DIFF_READ_MARKER="$(_review_marker whole_diff_read)"
  DEGRADED_REVIEW_MARKER="$(_review_marker degraded_review)"
  INCOMPLETE_READ_MARKER="$(_review_marker incomplete_read)"
  UNPOSTED_FINDINGS_MARKER="$(_review_marker unposted_findings)"
  HOLD_THREAD_MARKER="$(_review_marker hold_thread)"
  AUTO_APPROVAL_MARKER="$(_review_marker automated_approval)"
  COVERAGE_MARKER_PREFIX="$(_review_marker coverage_prefix)"
}
