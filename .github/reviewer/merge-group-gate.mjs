// The merge-queue leg of the review gate: run review-findings-gate.mjs for EVERY pull request a
// merge-group batch carries, and exit 1 when any of them is red.
//
// PROBLEM CLASS — a merge-queue job that gates only the pull request its ref names. The queue ref
// (refs/heads/gh-readonly-queue/<base>/pr-<N>-<sha>) names only the LAST pull request of a batch.
//
// The batch's commits name the candidates, and a candidate counts only when the base branch's
// merge queue lists it, because a stacked draft can hold a queued branch's commits. The ref's own
// number is always kept. The range starts at the BASE BRANCH, never at merge_group.base_sha:
// under batching that field is the PREVIOUS QUEUE ENTRY. The compare's `...` is merge-base
// semantics, so `<base branch>...<queue head>` is every commit the batch adds.
//
// Every pull request is evaluated even after a red one, so the log names all of them. Any
// non-zero gate exit counts as red: a gate that could not decide must not merge.
//
// Env: GH_TOKEN, GH_REPO, MG_BASE_REF, MG_HEAD_SHA, MG_REF, SEVERITY_CONFIG, and the gate's own
// optional settings. REPORT_SHA must be unset: in the queue the job's own conclusion is the report.

import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

import { GitHub, requireEnv, retry } from "./lib-github.mjs";
import { refuse, splitRepo } from "./lib-reviews.mjs";

if (process.env.REPORT_SHA) {
  refuse(
    "REPORT_SHA is set, but the merge-queue leg reports through its exit code",
  );
}
const repo = requireEnv("GH_REPO", "GH_REPO required");
const baseRef = requireEnv(
  "MG_BASE_REF",
  "MG_BASE_REF required — the BASE BRANCH of the batch; merge_group.base_sha is the previous queue entry",
);
const headSha = requireEnv("MG_HEAD_SHA", "MG_HEAD_SHA required");
const ref = requireEnv("MG_REF", "MG_REF required");

// ANCHORED to the ref's final component: a branch name is free text and may carry `/pr-123-`.
const seed = /\/pr-(?<pr>\d+)-[\dA-Fa-f]+$/.exec(ref)?.groups?.pr;
if (!seed)
  refuse(`cannot parse a pull request number from merge-group ref '${ref}'`);

const QUEUE_QUERY = `query MergeQueueEntries($owner: String!, $name: String!, $branch: String!, $endCursor: String) {
  repository(owner: $owner, name: $name) {
    mergeQueue(branch: $branch) {
      entries(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes { pullRequest { number } }
      }
    }
  }
}`;

/**
 * Every pull request number the batch carries, the ref's own first, in insertion order. Each read
 * goes through the retry ladder, and a failed read throws: an unread queue ejects the batch rather
 * than gating pull requests it does not hold.
 * @param {GitHub} gh
 */
async function batchPullRequests(gh) {
  const base = baseRef.replace(/^refs\/heads\//, "");
  const pages = await retry(`the compare ${base}...${headSha}`, () =>
    gh.pages(`repos/${repo}/compare/${base}...${headSha}`),
  );
  const numbers = [String(seed)];
  for (const sha of pages.flatMap((p) =>
    (p.commits ?? []).map((/** @type {any} */ c) => c.sha),
  )) {
    const pulls = await retry(`the pull requests of ${sha}`, () =>
      gh.pages(`repos/${repo}/commits/${sha}/pulls`),
    );
    numbers.push(
      ...pulls.flat().map((/** @type {any} */ p) => String(p.number)),
    );
  }
  const entries = await retry(`the merge queue of ${base}`, () =>
    gh.graphqlNodes(QUEUE_QUERY, { ...splitRepo(repo), branch: base }, [
      "repository",
      "mergeQueue",
      "entries",
    ]),
  );
  const queued = new Set(
    entries.map((/** @type {any} */ e) => String(e.pullRequest?.number)),
  );
  return [...new Set(numbers.filter((n) => n === seed || queued.has(n)))];
}

const gate = fileURLToPath(
  new URL("./review-findings-gate.mjs", import.meta.url),
);
const red = [];
for (const pr of await batchPullRequests(new GitHub())) {
  const run = spawnSync(process.execPath, [gate], {
    env: { ...process.env, PR: pr },
    stdio: ["ignore", "inherit", "inherit"],
  });
  if (run.status !== 0) red.push(pr);
}
if (red.length > 0) {
  process.stderr.write(
    `::error::the review gate is red for pull request(s): ${red.join(" ")}\n`,
  );
  process.exit(1);
}
process.stderr.write(
  "the review gate is green for every pull request in the batch\n",
);
