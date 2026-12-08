#!/usr/bin/env bash
# The merge-queue leg of the review gate. Consumer workflows run it by this path, so it stays
# here and runs merge-group-gate.mjs, which names the environment it reads.
exec node "$(dirname "${BASH_SOURCE[0]}")/merge-group-gate.mjs" "$@"
