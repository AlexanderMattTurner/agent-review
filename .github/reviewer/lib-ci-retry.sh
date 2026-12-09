#!/usr/bin/env bash
# kcov-exclude: reads the runner's context, so it has no entry point off a runner.
# Shared exponential-backoff retry for every CI script.
#
# PROBLEM CLASS — a retry that cannot tell a blip from an answer. A linter, scanner or test
# runner reports what it FOUND through its exit code, which a blanket retry then replaces.
#
# Source it and call `retry CMD [args…]`, or `retry_stdout CMD` inside a command
# substitution. Tune per call site with:
#   RETRY_MAX         attempts before giving up (default 5)
#   RETRY_BASE_DELAY  first backoff in seconds; doubles each attempt (default 2)
#   RETRY_EXIT_CODES  space-separated exit codes that are retryable; empty (the default)
#                     retries every nonzero exit.
# It does NOT set shell options — the caller owns `set -e`/pipefail.

# Guard against double-source; this file is only ever sourced.
[[ -n "${_LIB_CI_RETRY_SOURCED:-}" ]] && return 0
_LIB_CI_RETRY_SOURCED=1

# retry: run "$@", re-running on nonzero exit with exponential backoff up to RETRY_MAX
# attempts; returns 0, or 1 after the cap. A code outside RETRY_EXIT_CODES returns unchanged. Stdout streams, so never capture plain retry:
# a failing attempt may print to stdout (gh api's error body). Use retry_stdout.
retry() {
  _ci_retry_loop stream "$@"
}

# retry_stdout: retry, but emit only the SUCCEEDING attempt's stdout — safe inside a
# command substitution. Buffers output, so use `retry` for streaming/side-effect steps.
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
    # A code the caller declared non-transient is the command's ANSWER: report it
    # unchanged and immediately. Padding keeps "1" from matching inside "14".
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
  # An empty capture emits NOTHING, not a bare newline that reads as one bogus row.
  # echo-fallback-ok: the printf is a then-branch, not a failure fallback
  [[ "$mode" != capture || -z "$out" ]] || printf '%s\n' "$out"
}
