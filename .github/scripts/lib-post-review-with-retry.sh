#!/usr/bin/env bash
# PROBLEM CLASS: `gh api POST .../reviews` can 422 on APPROVE (and occasionally
# REQUEST_CHANGES) under GITHUB_TOKEN when the repo does not allow Actions to
# cast a formal vote, while COMMENT always succeeds.
#
# post_review_with_retry <pr> <payload_json_path> <fallback_comment_path>
# payload_json_path is a JSON object with at least {event, body}.
# fallback_comment_path is posted as a plain PR comment only if both the
# original event and the COMMENT retry are rejected.
post_review_with_retry() {
  local pr="$1" payload="$2" fallback="$3"

  if gh api -X POST "repos/${GH_REPO}/pulls/${pr}/reviews" --input "$payload" >/dev/null; then
    echo "posted review" >&2
    return 0
  fi

  local event
  event="$(jq -r '.event' "$payload")"
  if [[ "$event" != "COMMENT" ]]; then
    echo "::warning::reviews API rejected a ${event} review; retrying as COMMENT" >&2
    local comment_payload
    comment_payload="$(mktemp)"
    jq '.event = "COMMENT"' "$payload" >"$comment_payload"
    if gh api -X POST "repos/${GH_REPO}/pulls/${pr}/reviews" --input "$comment_payload" >/dev/null; then
      rm -f "$comment_payload"
      echo "posted review as COMMENT (original event ${event} was rejected)" >&2
      return 0
    fi
    rm -f "$comment_payload"
  fi

  echo "::warning::reviews API rejected the review; posting a summary comment instead" >&2
  gh pr comment "$pr" --body-file "$fallback"
}
