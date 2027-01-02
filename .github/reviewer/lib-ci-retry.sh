#!/usr/bin/env bash
# kcov-exclude: reads the runner's context, so it has no entry point off a runner.
# Exponential-backoff retry. Source it; the caller owns `set -e`/pipefail.
#
# PROBLEM CLASS — a retry that cannot tell a blip from an answer.
#
#   RETRY_MAX         attempts (default 5)
#   RETRY_BASE_DELAY  first backoff in seconds; doubles each time (default 2)
#   RETRY_EXIT_CODES  space-separated retryable exit codes; empty retries every nonzero exit

[[ -n "${_LIB_CI_RETRY_SOURCED:-}" ]] && return 0
_LIB_CI_RETRY_SOURCED=1

# retry: never capture its stdout; a failing attempt may print there.
retry() {
  _ci_retry_loop stream "$@"
}

# retry_stdout: emits only the SUCCEEDING attempt's stdout.
retry_stdout() {
  _ci_retry_loop capture "$@"
}

_ci_retry_loop() {
  local mode="$1" out
  shift
  local -i attempt=1 max="${RETRY_MAX:-5}" delay="${RETRY_BASE_DELAY:-2}" rc
  while true; do
    rc=0
    if [[ "$mode" == capture ]]; then
      out="$("$@")" || rc=$?
    else
      "$@" || rc=$?
    fi
    if ((rc == 0)); then
      break
    fi
    # Padding keeps "1" from matching inside "14".
    if [[ -n "${RETRY_EXIT_CODES:-}" && " ${RETRY_EXIT_CODES} " != *" $rc "* ]]; then
      return "$rc"
    fi
    if ((attempt >= max)); then
      echo "ci-retry: '$*' still failing after ${max} attempts — giving up" >&2
      return 1
    fi
    echo "ci-retry: '$*' failed (attempt ${attempt}/${max}); retrying in ${delay}s" >&2
    sleep "$delay"
    attempt+=1
    delay=$((delay * 2))
  done
  # An empty capture emits NOTHING, not a bare newline.
  # echo-fallback-ok: the printf is a then-branch, not a failure fallback
  [[ "$mode" != capture || -z "$out" ]] || printf '%s\n' "$out"
}
