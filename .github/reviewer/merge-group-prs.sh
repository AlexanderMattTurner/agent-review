#!/usr/bin/env bash
# Print every pull request number a merge-group batch carries, one per line.
#
# PROBLEM CLASS — the queue's ref names only the LAST pull request of a batch.
#
# THE RANGE STARTS AT THE BASE BRANCH, never at merge_group.base_sha, which GitHub
# sets to the PREVIOUS QUEUE ENTRY under batching.
#
# Env: GH_TOKEN, GH_REPO, MG_BASE_REF, MG_HEAD_SHA, MG_REF.
set -euo pipefail

# shellcheck source=.github/reviewer/lib-ci-retry.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-ci-retry.sh"

: "${GH_REPO:?GH_REPO required}"
: "${MG_BASE_REF:?MG_BASE_REF required — the BASE BRANCH of the batch; merge_group.base_sha is the previous queue entry}"
: "${MG_HEAD_SHA:?MG_HEAD_SHA required}"
: "${MG_REF:?MG_REF required}"

# The queue builds the head commit itself, so the API may link no pull request to it.
# ANCHORED, or `feature/pr-123-work` matches.
if [[ ! "$MG_REF" =~ /pr-([0-9]+)-[0-9a-fA-F]+$ ]]; then
  echo "cannot parse a pull request number from merge-group ref '${MG_REF}'" >&2
  exit 1
fi
numbers="${BASH_REMATCH[1]}"

base_branch="${MG_BASE_REF#refs/heads/}"
shas="$(retry_stdout gh api "repos/${GH_REPO}/compare/${base_branch}...${MG_HEAD_SHA}" \
  --paginate --jq '.commits[].sha')"
while IFS= read -r sha; do
  [[ -n "$sha" ]] || continue
  found="$(retry_stdout gh api --paginate "repos/${GH_REPO}/commits/${sha}/pulls" --jq '.[].number')"
  [[ -z "$found" ]] || numbers+=$'\n'"$found"
done <<<"$shas"

# The queue's own membership: a stacked draft on a queued branch is not in it.
# shellcheck disable=SC2016 # a GraphQL document, not shell
queue_query='query($owner: String!, $name: String!, $branch: String!, $endCursor: String) {
  repository(owner: $owner, name: $name) {
    mergeQueue(branch: $branch) {
      entries(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes { pullRequest { number } }
      }
    }
  }
}'
queued="$(retry_stdout gh api graphql --paginate -f query="$queue_query" \
  -f owner="${GH_REPO%%/*}" -f name="${GH_REPO##*/}" -f branch="$base_branch" \
  --jq '.data.repository.mergeQueue.entries.nodes[].pullRequest.number')"
seed="${numbers%%$'\n'*}"
numbers="$(awk -v seed="$seed" 'NR == FNR { queued[$0] = 1; next }
  $0 == seed || ($0 in queued)' <(printf '%s\n' "$queued") <(printf '%s\n' "$numbers"))"

# `sort -u` would reorder the seed.
awk '!seen[$0]++' <<<"$numbers"
