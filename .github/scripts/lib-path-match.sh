#!/usr/bin/env bash
# Path-gate matching that cannot read a tool failure as "nothing matched".
#
# PROBLEM CLASS — a required check goes green having scanned nothing. grep exits 1 for
# "no match" but 2 for a failure of its own.
#
# Both helpers fail OPEN: they print ALL of TEXT when grep fails. Both always return 0, so
# gate on the output.

# path_gate_matching_lines REGEX TEXT — the matching lines of TEXT.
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

# path_gate_matching_members LIST TEXT — the lines of TEXT in the newline-separated
# LIST. An empty LIST is a derivation that failed.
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
