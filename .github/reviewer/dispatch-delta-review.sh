#!/usr/bin/env bash
# Ask for the accumulated review of a pull request once it is ready to merge. The README names
# this path and the sweep and the event dispatcher run it, so it stays here and runs
# dispatch-delta-review.mjs, which names the environment it reads.
exec node "$(dirname "${BASH_SOURCE[0]}")/dispatch-delta-review.mjs" "$@"
