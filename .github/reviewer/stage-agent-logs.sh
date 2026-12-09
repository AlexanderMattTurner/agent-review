#!/usr/bin/env bash
# kcov-exclude: reads the runner's context, so it has no entry point off a runner.
# Stage an agent run's logs for upload, REDACTED: the staging directory ends up
# holding either fully-masked logs or a placeholder saying why it does not.
#
# The two ways this ends in no logs are NOT interchangeable:
#   * the engine is not installed at all — a WIRING bug in the calling job, so it
#     fails the job;
#   * the engine is installed and refuses THIS input — a real redaction refusal, so
#     the job keeps its own verdict and only gets an annotation.
#
# Env:
#   LOGS_PATH  the log file or directory to publish
#   LOGS_OUT   staging directory to fill (created by the caller)
#   REDACTOR   path to redact-agent-logs.py, on a TRUSTED ref
#   HOOKS_DIR  dir holding the redactor_config the engine is configured from
#   REPO_ROOT  checkout holding bin/lib/transcript-publish.py (the engine)
#   PYTHON     interpreter that can import the engine; defaults to REPO_ROOT's own
#              synced venv, falling back to python3. A caller whose WORKSPACE venv
#              is untrusted points this at a venv built from a trusted ref instead.
set -euo pipefail

: "${LOGS_OUT:?LOGS_OUT is required}"
: "${REDACTOR:?REDACTOR is required}"

# A step that never ran produced no logs. Nothing to publish, nothing wrong.
if [[ -z "${LOGS_PATH:-}" ]]; then
  echo "no log path given (the producing step did not run) — nothing to publish."
  exit 0
fi

# The interpreter is resolved by PATH-INDEPENDENT path: claude-code-action APPENDS
# /usr/bin to $GITHUB_PATH, which puts it first on PATH, so later steps see a python3 with no
# agent-sanitizer. An explicit PYTHON outranks both: a caller whose workspace venv is
# untrusted points it at a trusted one.
if [[ -z "${PYTHON:-}" ]]; then
  PYTHON="${REPO_ROOT:?REPO_ROOT is required}/.venv/bin/python3"
  if [[ ! -x ${PYTHON} ]]; then
    # allow-path-shadowed-interpreter: a job with no venv has no repo interpreter to
    # name, and the engine probe below turns whatever PATH hands back into a loud red
    # rather than an unmasked publish.
    PYTHON=python3
  fi
fi

# Probed BEFORE the redactor runs, because the redactor exits the same way whether
# the engine was missing or refused. This refusal stops a missing engine reading as clean.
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
  # Replace the directory wholesale, so a previous attempt's files are not uploaded.
  rm -rf "$LOGS_OUT"
  mkdir -p "$LOGS_OUT" # bare-mkdir-ok: a scratch dir under the job's own $RUNNER_TEMP on a Linux CI runner, just removed by this script
  printf '%s\n' "Logs withheld: the redaction engine refused this run's agent logs, so they were NOT published. Read them from the job's step log instead. Raw agent logs are never published unmasked." \
    >"$LOGS_OUT/REDACTION-FAILED.txt"
fi
