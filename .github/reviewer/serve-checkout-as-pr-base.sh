#!/usr/bin/env bash
# Make `git fetch origin <base>` in the current checkout return the checkout's
# own HEAD, for the base that $GITHUB_EVENT_PATH names.
#
# PROBLEM CLASS — claude-code-action restores CLAUDE.md and .claude/ from the PR's
# base branch, and a stacked PR's author chooses that base. The action re-points
# `origin` itself, but a local `url.<mirror>.insteadOf` rule survives that.
#
# Call it after the last step that fetches from origin for real.
set -euo pipefail

# A payload with no PR base (a dispatch) gets no restore from the action.
base_ref="$(jq -r '.pull_request.base.ref // empty' "${GITHUB_EVENT_PATH:?}")"
[[ -n "$base_ref" ]] || exit 0
mirror="${RUNNER_TEMP:?}/trusted-origin"

[[ -d "${mirror}.git" ]] || git init -q --bare "${mirror}.git"
git -C "${mirror}.git" fetch -q --depth=1 "file://$(git rev-parse --show-toplevel)" "+HEAD:refs/heads/${base_ref}"
# No `.git` on either side, so the prefix matches both the checkout's URL and the
# action's `.git` one.
git config --local "url.file://${mirror}.insteadOf" "${GITHUB_SERVER_URL:?}/${GITHUB_REPOSITORY:?}"

served="$(git ls-remote origin "refs/heads/${base_ref}")"
[[ "${served%%[[:space:]]*}" == "$(git rev-parse HEAD)" ]] || {
  echo "serve-checkout-as-pr-base: origin serves '${served}' for ${base_ref}, not HEAD $(git rev-parse HEAD)." >&2
  exit 1
}
