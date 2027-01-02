#!/usr/bin/env bash
# kcov-exclude: reads the runner's context, so it has no entry point off a runner.
# Stage an agent run's logs for upload, REDACTED. A missing engine fails the job; an
# engine that refuses THIS input leaves a placeholder.
#
# Env: LOGS_PATH, LOGS_OUT, REPO_ROOT (holds the engine), REDACTOR (redact-agent-logs.py on a
# TRUSTED ref), HOOKS_DIR (holds redactor_config), PYTHON (default: REPO_ROOT's venv; set it
# when the WORKSPACE venv is untrusted).
set -euo pipefail

: "${LOGS_OUT:?LOGS_OUT is required}"
: "${REDACTOR:?REDACTOR is required}"

if [[ -z "${LOGS_PATH:-}" ]]; then
  echo "no log path given (the producing step did not run) — nothing to publish."
  exit 0
fi

# claude-code-action puts /usr/bin first on PATH; that python3 has no engine.
if [[ -z "${PYTHON:-}" ]]; then
  PYTHON="${REPO_ROOT:?REPO_ROOT is required}/.venv/bin/python3"
  if [[ ! -x ${PYTHON} ]]; then
    # allow-path-shadowed-interpreter: the engine probe below reds a wrong python3
    PYTHON=python3
  fi
fi

# Only this probe tells a missing engine from a refusal.
if ! "$PYTHON" -c 'import agent_sanitizer.secrets'; then
  printf '::error title=Agent log redaction engine missing::%s\n' \
    "${PYTHON} cannot import agent_sanitizer.secrets, so this run's agent logs were NOT masked and NOT published. This is a wiring bug in the calling job, not a redaction refusal: give the job the engine (a synced venv, or PYTHON pointing at one) before it publishes logs."
  exit 1
fi

if ! "$PYTHON" "$REDACTOR" --in "$LOGS_PATH" --out "$LOGS_OUT" --mode auto \
  --hooks-dir "${HOOKS_DIR:?HOOKS_DIR is required}" \
  --repo-root "${REPO_ROOT:?REPO_ROOT is required}"; then
  printf '::error title=Agent logs withheld (redaction refused)::%s\n' \
    "The redaction engine is installed but refused this run's logs, so they were NOT published. Read them from the job's step log."
  rm -rf "$LOGS_OUT"
  mkdir -p "$LOGS_OUT" # bare-mkdir-ok: a scratch dir under the job's own $RUNNER_TEMP on a Linux CI runner, just removed by this script
  printf '%s\n' "Logs withheld: the redaction engine refused this run's agent logs, so they were NOT published. Read them from the job's step log instead. Raw agent logs are never published unmasked." \
    >"$LOGS_OUT/REDACTION-FAILED.txt"
fi
