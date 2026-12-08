// The two ends of review.yaml's read-leg hand-off, around a REAL artifact upload and download:
// review-handoff-smoke.yaml runs `leg` in each matrix leg, uploads what it staged, downloads it
// the way the post job does, then runs `fold`.
//
// `leg <leg>` writes a stub review with one finding and stages it.
// `fold <case>` folds the downloaded legs and checks the result:
//   one      the unsharded `whole` leg alone        -> 1 finding, complete
//   two      both planned shards delivered          -> 2 findings, complete
//   partial  one of two planned shards delivered    -> 1 finding, INCOMPLETE
import { execFileSync } from "node:child_process";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

import { requireEnv } from "./lib-github.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));

/** @type {Record<string, [number, string]>} */
const CASES = { one: [1, "true"], two: [2, "true"], partial: [1, "false"] };

const MANIFEST = {
  shards: [
    { name: "shard-a", lines: 1, files: ["a.py"] },
    { name: "shard-b", lines: 1, files: ["b.py"] },
  ],
  total_lines: 2,
  total_files: 2,
};

/** @param {string} message @returns {never} */
function usage(message) {
  process.stderr.write(`${message}\n`);
  process.exit(2);
}

const [mode, arg] = process.argv.slice(2);
const runnerTemp = requireEnv("RUNNER_TEMP");
const input = join(runnerTemp, "pr-input");

if (mode === "leg" && arg) {
  mkdirSync(input, { recursive: true });
  const review = {
    summary: "stub",
    findings: [
      { path: `${arg}.py`, line: 1, severity: "blocking", title: "t" },
    ],
  };
  writeFileSync(join(input, "review.json"), `${JSON.stringify(review)}\n`);
  writeFileSync(
    join(input, "cost.json"),
    `${JSON.stringify({ type: "result", total_cost_usd: 1, model: "opus" })}\n`,
  );
  execFileSync(
    process.execPath,
    [
      join(HERE, "stage-leg-review.mjs"),
      arg,
      input,
      join(runnerTemp, "leg-out"),
    ],
    { stdio: "inherit" },
  );
} else if (mode === "fold" && arg) {
  mkdirSync(input, { recursive: true });
  if (!Object.hasOwn(CASES, arg)) usage(`unknown case: ${arg}`);
  const [wantFindings, wantComplete] = CASES[arg];
  if (arg !== "one") {
    mkdirSync(join(input, "shards"), { recursive: true });
    writeFileSync(
      join(input, "shards", "manifest.json"),
      `${JSON.stringify(MANIFEST)}\n`,
    );
  }
  const out = join(runnerTemp, "fold-output");
  writeFileSync(out, "");
  execFileSync(process.execPath, [join(HERE, "merge-shard-reviews.mjs")], {
    stdio: "inherit",
    env: {
      ...process.env,
      PR_INPUT_DIR: input,
      SHARD_REVIEW_DIR: join(runnerTemp, "read-legs"),
      GITHUB_OUTPUT: out,
    },
  });
  const gotFindings = JSON.parse(
    readFileSync(join(input, "review.json"), "utf8"),
  ).findings.length;
  const gotComplete = readFileSync(out, "utf8")
    .split("\n")
    .filter((line) => line.startsWith("complete="))
    .map((line) => line.slice("complete=".length))
    .join("\n");
  if (gotFindings !== wantFindings || gotComplete !== wantComplete) {
    process.stderr.write(
      `case ${arg}: folded ${gotFindings} finding(s), complete=${gotComplete}; want ${wantFindings}, complete=${wantComplete}\n`,
    );
    process.exit(1);
  }
  process.stdout.write(
    `case ${arg}: folded ${gotFindings} finding(s), complete=${gotComplete}\n`,
  );
} else {
  usage("usage: review-handoff-smoke.mjs leg <leg> | fold <case>");
}
