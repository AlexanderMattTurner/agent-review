// Prepare the input for the Sonnet merge-delta reviewer: fetch the PR head's commits as DATA (git
// objects only, never checked out, so no PR-authored code runs), render the --remerge-diff of the
// PR's OWN merge commits with the trusted base-checkout renderer, and sanitize it like any
// untrusted diff.
//
// The remerge-diff is the hand-authored delta of each merge resolution. It is the one place a
// conflict resolution can introduce content present in NEITHER parent (an "evil merge") that the
// ordinary PR diff never isolates. Emits has_deltas so the caller skips the model read entirely
// when the PR has no merges, or none with a hand-authored resolution.
//
// Requires: GH_TOKEN, PR, PR_INPUT_DIR; a base checkout with fetch-depth: 0 (so the merge-base is
// present) as the working directory, and agent-sanitizer installed for sanitize-pr-input.mjs.
// Emits to GITHUB_OUTPUT:
//   has_deltas=true|false      whether there is a hand-authored merge delta
// Writes into $PR_INPUT_DIR (only when has_deltas=true):
//   merge-delta.txt            the sanitized remerge-diff report
//   merge-delta.report.txt     what the sanitizer neutralized (if anything)
import { spawnSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { appendFileSync, mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { requireEnv } from "../reviewer/lib-github.mjs";

const pr = requireEnv("PR", "PR number required");
const prInputDir = requireEnv("PR_INPUT_DIR", "PR_INPUT_DIR required");

/** @param {string} rel */
const trusted = (rel) => fileURLToPath(new URL(rel, import.meta.url));
const renderer = trusted("./remerge-diff-report.py");
const sanitizer = trusted("../reviewer/sanitize-pr-input.mjs");

mkdirSync(prInputDir, { recursive: true });

/** @param {string} message @returns {never} */
function fail(message) {
  process.stderr.write(`::error::${message}\n`);
  process.exit(1);
}

/** @param {string} line */
function emitOutput(line) {
  if (process.env.GITHUB_OUTPUT)
    appendFileSync(process.env.GITHUB_OUTPUT, `${line}\n`);
}

/**
 * Run a command with no shell. Returns the finished process; stdout and stderr are captured.
 * @param {string} cmd
 * @param {string[]} args
 * @param {import("node:child_process").SpawnSyncOptions} [options]
 */
function run(cmd, args, options = {}) {
  return spawnSync(cmd, args, {
    encoding: "utf8",
    maxBuffer: 1 << 30,
    ...options,
  });
}

// Per-command auth only, which keeps the checkout's persist-credentials:false intact: fetch the
// PR head ref's OBJECTS. They are never checked out; this is data for git to diff, not code to
// run. A fetch or merge-base failure is a can't-verify, not a no-op: a PR head always has a
// refs/pull/N/head, so a failure here is a real problem, not "no merges".
const basic = Buffer.from(
  `x-access-token:${process.env.GH_TOKEN || ""}`,
).toString("base64");
const fetch = run(
  "timeout",
  [
    "--kill-after=10",
    "60",
    "git",
    "-c",
    `http.https://github.com/.extraheader=AUTHORIZATION: basic ${basic}`,
    "fetch",
    "--no-tags",
    "--quiet",
    "origin",
    `+refs/pull/${pr}/head:refs/remotes/pr/head`,
  ],
  { stdio: ["ignore", "inherit", "inherit"] },
);
if (fetch.status !== 0) {
  fail(
    `could not fetch refs/pull/${pr}/head as data — cannot review this PR's merge deltas`,
  );
}
const revParse = run("git", ["rev-parse", "refs/remotes/pr/head"], {
  stdio: ["ignore", "pipe", "inherit"],
});
if (revParse.status !== 0) process.exit(revParse.status ?? 1);
const headSha = String(revParse.stdout).trim();
const mergeBase = run("git", ["merge-base", "HEAD", headSha], {
  stdio: ["ignore", "pipe", "inherit"],
});
if (mergeBase.status !== 0) {
  fail(
    `no merge-base between the base and PR head ${headSha} — cannot scope the merge deltas`,
  );
}

// The renderer is deliberately fail-loud: it raises on a merge it cannot reconstruct (an octopus
// merge --remerge-diff refuses), precisely so such a commit is never silently reported as
// "nothing to review". A non-zero exit surfaces here, and the whole review job goes red, rather
// than masquerading as has_deltas=false, which would make the security reviewer go quiet on
// exactly the merge that most needs eyes.
const render = run("python3", [renderer], {
  env: {
    ...process.env,
    BASE_SHA: String(mergeBase.stdout).trim(),
    HEAD_SHA: headSha,
  },
});
if (render.status !== 0) {
  process.stderr.write(
    "::error::the merge-delta renderer refused or failed — this PR's merges need a manual review, not a silent skip:\n",
  );
  process.stderr.write(String(render.stderr));
  process.exit(1);
}

// Exit 0 with empty output is the honest "no hand-authored deltas" case (no merge commits, or
// only clean mechanical merges), which legitimately skips the review.
const raw = String(render.stdout);
if (raw === "") {
  emitOutput("has_deltas=false");
  process.exit(0);
}
const clean = run(process.execPath, [sanitizer], { input: raw });
if (clean.status !== 0) {
  // Workflow commands are off while the error prints: it can quote PR text.
  process.stderr.write("::error::the sanitizer crashed on the merge deltas:\n");
  const token = randomBytes(16).toString("hex");
  process.stderr.write(`::stop-commands::${token}\n`);
  process.stderr.write(String(clean.stderr));
  process.stderr.write(`::${token}::\n`);
  process.exit(1);
}
writeFileSync(join(prInputDir, "merge-delta.txt"), String(clean.stdout));
writeFileSync(join(prInputDir, "merge-delta.report.txt"), String(clean.stderr));
emitOutput("has_deltas=true");
