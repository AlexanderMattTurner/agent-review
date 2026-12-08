// Report every way the automated reviewer fell short on this run, as ONE message.
//
// A shortfall is a defect in the reviewer, and this makes the defect visible to whoever
// maintains it. The pull request is held separately: review-findings-gate.sh reads the
// shortfall marker on the posted review. With REVIEWER_DEFECT_ISSUE set this comments on that
// issue in GH_REPO. When it is empty, or when GitHub refuses the comment, this writes the same
// text to the job summary and a warning.
//
// Shortfalls, in the order reported:
//   - the read job delivered nothing to fold (FOLD_OUTCOME failure or skipped);
//   - some shard delivered no review ($PR_INPUT_DIR/incomplete-read.txt, from the fold);
//   - each line post-pr-review.sh appended to REVIEWER_SHORTFALL_FILE;
//   - posting the review failed (POST_OUTCOME failure).
//
// Requires: GH_REPO, PR, HEAD_SHA, RUN_URL. Optional: GH_TOKEN, REVIEWER_DEFECT_ISSUE,
// PR_INPUT_DIR, REVIEWER_SHORTFALL_FILE, READ_RESULT, FOLD_OUTCOME, POST_OUTCOME,
// GITHUB_STEP_SUMMARY.
import { appendFileSync, existsSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";

import { GitHub, requireEnv, retry } from "./lib-github.mjs";

const repo = requireEnv("GH_REPO", "GH_REPO required");
const pr = requireEnv("PR", "PR required");
const headSha = requireEnv("HEAD_SHA", "HEAD_SHA required");
const runUrl = requireEnv("RUN_URL", "RUN_URL required");
const env = process.env;

/** @param {string | undefined} path */
function nonEmptyFile(path) {
  return (
    Boolean(path) &&
    existsSync(/** @type {string} */ (path)) &&
    statSync(/** @type {string} */ (path)).size > 0
  );
}

let items = "";
switch (env.FOLD_OUTCOME || "") {
  case "failure":
    items += `- No read leg delivered a review (read job: ${env.READ_RESULT || "unknown"}), so no review was posted.\n`;
    break;
  case "skipped":
    items +=
      "- The sanitized input could not be fetched, so nothing was read or posted.\n";
    break;
  case "success":
  case "":
    break;
  default:
    items += `- The step that combines the read legs ended ${env.FOLD_OUTCOME}, so no review was posted.\n`;
}
const incomplete = env.PR_INPUT_DIR
  ? join(env.PR_INPUT_DIR, "incomplete-read.txt")
  : "";
if (nonEmptyFile(incomplete)) {
  // File names come from the PR, so they sit in a fence with no backtick that could close it.
  const names = readFileSync(incomplete, "utf8").replace(/[`\n]/g, "");
  items += `- Some files went unread:\n\n  \`\`\`text\n  ${names}\n  \`\`\`\n`;
}
if (nonEmptyFile(env.REVIEWER_SHORTFALL_FILE)) {
  const text = readFileSync(
    /** @type {string} */ (env.REVIEWER_SHORTFALL_FILE),
    "utf8",
  );
  const lines = text.endsWith("\n")
    ? text.slice(0, -1).split("\n")
    : text.split("\n");
  items += `${lines.map((line) => `- ${line}`).join("\n")}${text.endsWith("\n") ? "\n" : ""}`;
}
if (env.POST_OUTCOME === "failure") {
  items += "- Posting the review failed; the run log names the refusal.\n";
}

if (items === "") {
  process.stderr.write("the reviewer fell short nowhere on this run\n");
  process.exit(0);
}

const body =
  `The automated reviewer fell short on ${repo}#${pr} at head \`${headSha}\`:\n\n${items}` +
  `\nThe merge gate holds the pull request until a complete read, or until the agent or person driving it replies to the hold thread with a verdict and resolves it. Run: ${runUrl}\n`;

const issue = env.REVIEWER_DEFECT_ISSUE || "";
if (issue) {
  if (!/^[1-9]\d*$/.test(issue)) {
    process.stderr.write(
      `::warning::reviewer-defect-issue '${issue}' is not an issue number; reporting to the job summary instead\n`,
    );
  } else {
    const path = `repos/${repo}/issues/${issue}/comments`;
    try {
      const comment = await retry(`gh api -X POST ${path}`, () =>
        new GitHub().rest("POST", path, { body }),
      );
      process.stdout.write(`${comment?.html_url ?? ""}\n`);
      process.exit(0);
    } catch {
      process.stderr.write(
        `::warning::GitHub refused the comment on issue #${issue}; reporting to the job summary instead\n`,
      );
    }
  }
}

if (env.GITHUB_STEP_SUMMARY) appendFileSync(env.GITHUB_STEP_SUMMARY, body);
// One fixed line, and the detail stays out of the log: it quotes PR file names, which must not
// reach the runner as a workflow command.
process.stdout.write(
  `::warning::the automated reviewer fell short on PR #${pr} at ${headSha.slice(0, 7)}; the job summary says how\n`,
);
