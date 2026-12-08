#!/usr/bin/env bash
# The review merge gate. Consumer workflows run it by this path, so it stays here and runs
# review-findings-gate.mjs, which holds the predicate and names the environment it reads.
exec node "$(dirname "${BASH_SOURCE[0]}")/review-findings-gate.mjs" "$@"
