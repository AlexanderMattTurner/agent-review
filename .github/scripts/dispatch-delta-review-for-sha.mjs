// Ask for the ACCUMULATED review of every open pull request whose head is $SHA, the moment that
// head's checks finish.
//
// PROBLEM CLASS — a merge gate that waits on a TIMER rather than on the condition it gates.
// `dispatch-delta-review.sh` asks for the read once a pull request is otherwise ready to merge,
// and a twice-hourly sweep is the slowest way to notice that: a head green at :24 sits behind
// the gate until :53. A check workflow that finishes is the same condition, delivered as an
// event.
//
// This script SELECTS; it decides nothing. Every readiness question (budget, draft state,
// unresolved findings, the rollup) stays in dispatch-delta-review.sh, so the event path and the
// sweep reach the same verdict.
//
// The pull requests come from the API rather than the event payload, which a `workflow_run`
// leaves empty for a run on a merged branch. GitHub keeps a commit associated with its pull
// request for that request's whole life, so the head comparison below is what stops a read of a
// head nobody is on.
//
// Env: GH_TOKEN, GH_REPO (owner/name), SHA. REVIEW_WORKFLOW and MAX_DELTA_REVIEWS_PER_PR enable
// the read, as they do for the sweep.
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

import { GitHub, requireEnv } from "../reviewer/lib-github.mjs";

const repo = requireEnv("GH_REPO", "GH_REPO required");
const sha = requireEnv(
  "SHA",
  "SHA required — the head the completed checks ran on",
);
requireEnv(
  "REVIEW_WORKFLOW",
  "REVIEW_WORKFLOW required — the caller workflow file the dispatch starts",
);

const dispatcher = fileURLToPath(
  new URL("../reviewer/dispatch-delta-review.sh", import.meta.url),
);
const severityConfig = fileURLToPath(
  new URL("../../config/review-severities.json", import.meta.url),
);

// Open, non-draft, human-authored, and still headed by this sha: the same selection the sweep
// applies, so neither path offers the dispatcher a pull request the other would have filtered
// out.
const pages = await new GitHub().pages(`repos/${repo}/commits/${sha}/pulls`);
const prs = pages
  .flat()
  .filter(
    (pull) =>
      pull.state === "open" &&
      pull.draft === false &&
      pull.user?.type !== "Bot" &&
      pull.head?.sha === sha,
  )
  .map((pull) => String(pull.number));
if (prs.length === 0) {
  process.stderr.write(
    `no open pull request is headed by ${sha.slice(0, 7)}; no accumulated review asked for\n`,
  );
  process.exit(0);
}

let status = 0;
for (const pr of prs) {
  process.stdout.write(`::group::PR #${pr}\n`);
  // One pull request that fails to evaluate must not stop the rest, but the run must still go
  // red. A dispatcher that cannot read the API is a fault, not a quiet "nothing to do": every
  // such branch exits 0 inside the dispatcher itself.
  const run = spawnSync("bash", [dispatcher], {
    stdio: "inherit",
    env: { ...process.env, PR: pr, SEVERITY_CONFIG: severityConfig },
  });
  if (run.status !== 0) {
    process.stderr.write(
      `dispatch-delta-review-for-sha: PR #${pr} accumulated review could not be evaluated\n`,
    );
    status = 1;
  }
  process.stdout.write("::endgroup::\n");
}
process.exit(status);
