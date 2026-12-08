// Record a read that prepare-pr-review-input.sh WITHHELD, as one COMMENT review carrying the
// read_withheld marker and the reason prepare wrote. review-findings-gate.sh holds the merge on
// that marker until a later complete read, so the review must exist for the hold to say why.
//
// The review carries no read marker and no coverage stamp, so it spends no budget and claims no
// head. A later push therefore asks for the read again and is withheld again. This script posts
// nothing when the reviewer's newest review is already a withheld notice, so the pull request
// gets one.
//
// Requires: GH_TOKEN, GH_REPO, PR, PR_INPUT_DIR holding withheld.txt.
import { existsSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";

import { GitHub, requireEnv, retry } from "./lib-github.mjs";

const READ_WITHHELD_MARKER = JSON.parse(
  readFileSync(new URL("./lib/shared-names.json", import.meta.url), "utf8"),
).review_markers.read_withheld;

const repo = requireEnv("GH_REPO", "GH_REPO required");
const pr = requireEnv("PR", "PR number required");
const prInputDir = requireEnv("PR_INPUT_DIR", "PR_INPUT_DIR required");

const reasonFile = join(prInputDir, "withheld.txt");
if (!existsSync(reasonFile) || statSync(reasonFile).size === 0) {
  process.stderr.write(
    `::error::missing ${reasonFile} — prepare withheld the read but wrote no reason\n`,
  );
  process.exit(1);
}

const github = new GitHub();
const reviewsPath = `repos/${repo}/pulls/${pr}/reviews`;

// REST lists reviews oldest first, so the last body the reviewer posted is its newest review.
const pages = await retry(`gh api --paginate ${reviewsPath}`, () =>
  github.pages(reviewsPath),
);
const mine = pages
  .flat()
  .filter(
    (review) =>
      (review.user?.login ?? "").replace(/\[bot\]$/, "") === "github-actions" &&
      (review.body ?? "") !== "",
  );
if (mine.length > 0 && mine.at(-1).body.includes(READ_WITHHELD_MARKER)) {
  process.stderr.write(
    `the reviewer's newest review on PR ${pr} already records the withheld read; not re-posting\n`,
  );
  process.exit(0);
}

const body = `${READ_WITHHELD_MARKER}\n\n**The automated review of this pull request was withheld, so the merge is held.**\n\n${readFileSync(reasonFile, "utf8")}`;
await retry(`gh api -X POST ${reviewsPath}`, () =>
  github.rest("POST", reviewsPath, { event: "COMMENT", body }),
);
process.stderr.write(`recorded the withheld read on PR ${pr}\n`);
