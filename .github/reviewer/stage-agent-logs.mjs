// Stage an agent run's logs for upload, REDACTED. The read job's log-upload step runs it.
//
// The contract this file exists to hold: the staging directory ends up holding either
// fully-masked logs or a placeholder saying why it does not.
//
// The two ways this ends in no logs are NOT interchangeable:
//   * the engine is not installed at all. That is a WIRING bug in the calling job, so it fails
//     the job.
//   * the engine is installed and refuses THIS input. That is a real redaction refusal, so the
//     job keeps its own verdict and only gets an annotation.
//
// Env:
//   LOGS_PATH  the log file or directory to publish
//   LOGS_OUT   staging directory to fill (created by the caller)
//   REDACTOR   path to redact-agent-logs.py, on a TRUSTED ref
//   HOOKS_DIR  dir holding the redactor_config the engine is configured from
//   REPO_ROOT  checkout holding bin/lib/transcript-publish.py (the engine)
//   PYTHON     interpreter that can import the engine; defaults to REPO_ROOT's own synced venv,
//              falling back to python3. A caller whose WORKSPACE venv is untrusted points this
//              at a venv built from a trusted ref instead.
import { spawnSync } from "node:child_process";
import {
  accessSync,
  constants,
  mkdirSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";

import { requireEnv } from "./lib-github.mjs";

const logsOut = requireEnv("LOGS_OUT", "LOGS_OUT is required");
const redactor = requireEnv("REDACTOR", "REDACTOR is required");

// A step that never ran produced no logs. Nothing to publish, nothing wrong.
const logsPath = process.env.LOGS_PATH || "";
if (!logsPath) {
  process.stdout.write(
    "no log path given (the producing step did not run) — nothing to publish.\n",
  );
  process.exit(0);
}

/** @param {string} path */
function isExecutable(path) {
  try {
    accessSync(path, constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

// The interpreter is resolved by PATH-INDEPENDENT path, because PATH does not survive the step
// that produces these logs: claude-code-action appends /usr/bin and /bin to $GITHUB_PATH, which
// PREPENDS, so every later step sees the system python3 ahead of the .venv/bin that
// setup-base-env put there, and that python3 has no agent-sanitizer. An explicit PYTHON outranks
// both: a caller whose WORKSPACE venv is untrusted points it at a trusted one.
let python = process.env.PYTHON || "";
if (!python) {
  python = join(
    requireEnv("REPO_ROOT", "REPO_ROOT is required"),
    ".venv",
    "bin",
    "python3",
  );
  // A job with no venv has no repo interpreter to name, and the engine probe below turns
  // whatever PATH hands back into a loud red rather than an unmasked publish.
  if (!isExecutable(python)) python = "python3";
}

// Probed BEFORE the redactor runs, because this refusal is what stops an unsynced venv (or an
// interpreter without agent-sanitizer) from reading downstream as a clean run with no logs to
// show. The redactor's own non-zero exit cannot carry the distinction: it is the same exit code
// whether the engine was missing or refused.
const probe = spawnSync(python, ["-c", "import agent_sanitizer.secrets"], {
  stdio: "inherit",
});
if (probe.status !== 0) {
  process.stdout.write(
    `::error title=Agent log redaction engine missing::${python} cannot import agent_sanitizer.secrets, so this run's agent logs were NOT masked and NOT published. This is a wiring bug in the calling job, not a redaction refusal: give the job the engine (a synced venv, or PYTHON pointing at one) before it publishes logs.\n`,
  );
  process.exit(1);
}

const hooksDir = requireEnv("HOOKS_DIR", "HOOKS_DIR is required");
const repoRoot = requireEnv("REPO_ROOT", "REPO_ROOT is required");
const redact = spawnSync(
  python,
  [
    redactor,
    "--in",
    logsPath,
    "--out",
    logsOut,
    "--mode",
    "auto",
    "--hooks-dir",
    hooksDir,
    "--repo-root",
    repoRoot,
  ],
  { stdio: "inherit" },
);
if (redact.status !== 0) {
  process.stdout.write(
    "::error title=Agent logs withheld (redaction refused)::The redaction engine is installed but refused this run's logs, so they were NOT published. Read them from the job's step log.\n",
  );
  // The redactor writes nothing on failure, so the directory it was told to fill is either
  // absent or holds a previous attempt's files. Replace it wholesale rather than leave stale
  // bytes to be uploaded as this run's evidence.
  rmSync(logsOut, { recursive: true, force: true });
  mkdirSync(logsOut, { recursive: true });
  writeFileSync(
    join(logsOut, "REDACTION-FAILED.txt"),
    "Logs withheld: the redaction engine refused this run's agent logs, so they were NOT published. Read them from the job's step log instead. Raw agent logs are never published unmasked.\n",
  );
}
