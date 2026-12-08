#!/usr/bin/env bash
# Path-gate matching that cannot read a tool failure as "nothing matched".
# Sourced, never executed.
#
# PROBLEM CLASS — a required check goes green having scanned nothing. grep exits
# 1 for "no match" but 2 for a failure of its own. `if grep -q …`, `grep -q … || true` and
# `grep -q … && echo true || echo false` all collapse exit 2 into "no".
#
# Both helpers fail OPEN on every status except a clean 1: a wasted run is safe, a
# silently skipped gate is not. They do not abort, because one decide job computes
# many verdicts.

# path_gate_matching_lines REGEX TEXT — the matching lines of TEXT on stdout, or
# ALL of TEXT when grep failed, so a caller that narrows the match further (a
# comment-only diff test) sees the widest set rather than none. A clean no-match
# prints nothing. Always returns 0, so a caller under `set -e` gates on the
# output being non-empty.
path_gate_matching_lines() {
  local rc=0 out=""
  out=$(grep -E "$1" <<<"$2") || rc=$?
  if ((rc > 1)); then
    out="$2"
  fi
  if [[ -n "$out" ]]; then
    printf '%s\n' "$out"
  fi
  return 0
}

# path_gate_matching_members LIST TEXT — the lines of TEXT that are exact members
# of the newline-separated LIST, or ALL of TEXT when grep failed or LIST is empty.
# A clean no-match prints nothing. Always returns 0, like the helper above. An
# empty LIST is a derivation that failed, never "no member changed".
path_gate_matching_members() {
  local rc=0 out=""
  if [[ -z "${1//[[:space:]]/}" ]]; then
    printf '%s\n' "$2"
    return 0
  fi
  out=$(grep -xFf <(printf '%s\n' "$1") <<<"$2") || rc=$?
  if ((rc > 1)); then
    out="$2"
  fi
  if [[ -n "$out" ]]; then
    printf '%s\n' "$out"
  fi
  return 0
}
