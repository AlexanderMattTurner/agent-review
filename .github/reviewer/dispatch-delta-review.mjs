// Ask for the ACCUMULATED review of the pushes a pull request has collected since the head its
// last review covered, once the pull request is otherwise ready to merge. A sweep calls this per
// open pull request. It starts a `workflow_dispatch` run of the caller's reviewer workflow.
//
// PROBLEM CLASS — a reviewer that reads once and a branch that keeps moving. The read budget
// forbids a read per push, so the reads are BATCHED, and readiness says when a branch stopped:
//   * every check on the live head concluded successfully, EXCEPT the review gate itself;
//   * no unresolved reviewer thread still holds the merge;
//   * the pull request is open and not a draft.
//
// The caller's `run-name:` must END with `PR <number>` (RUN_NAME_MATCH overrides the suffix), so
// failed runs are attributable. MAX_FAILED_DELTA_RUNS failures POST a stamped notice that ENDS the
// accumulated read and re-posts the gate verdict.
//
// Env: GH_TOKEN, GH_REPO (owner/name), PR, REVIEW_WORKFLOW (the caller's workflow file name),
// SEVERITY_CONFIG. Optional: MAX_DELTA_REVIEWS_PER_PR (else SEVERITY_CONFIG's
// max_delta_reviews_per_pr), DISPATCH_REF (the default branch by default), GATE_CONTEXT,
// REVIEWER_LOGIN, RUN_NAME_MATCH, MAX_FAILED_DELTA_RUNS (2), GITHUB_OUTPUT.

import { spawnSync } from "node:child_process";
import { appendFileSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

import { GitHub, requireEnv, retry } from "./lib-github.mjs";
import {
  ABANDONED_COVERAGE_SCOPE,
  coverageOf,
  coverageStamp,
  deltaReadAbandoned,
  deltaReviewsCount,
  readReviews,
  requireDeltaReviewBudget,
  splitRepo,
  unresolvedGatingFindings,
} from "./lib-reviews.mjs";

const env = process.env;
const repo = requireEnv("GH_REPO", "GH_REPO required");
const pr = requireEnv("PR", "PR number required");
const reviewWorkflow = requireEnv(
  "REVIEW_WORKFLOW",
  "REVIEW_WORKFLOW required — the caller workflow file the dispatch starts",
);
const severityConfig = requireEnv(
  "SEVERITY_CONFIG",
  "SEVERITY_CONFIG required — the severity SSOT of the consumer",
);
const budget = requireDeltaReviewBudget(env);
const reviewer = env.REVIEWER_LOGIN || "github-actions";
// The one check whose red state must NOT hold this dispatch back, from the SSOT the gate posts it
// under.
const gateContext =
  env.GATE_CONTEXT ||
  JSON.parse(readFileSync(severityConfig, "utf8")).gate_context;
if (typeof gateContext !== "string" || gateContext === "") {
  throw new Error(
    `no gate_context in ${severityConfig} and no GATE_CONTEXT passed`,
  );
}
const maxFailedRuns = Number(env.MAX_FAILED_DELTA_RUNS || "2");
if (!Number.isInteger(maxFailedRuns) || maxFailedRuns < 1) {
  throw new Error(
    `MAX_FAILED_DELTA_RUNS must be a positive integer, not '${env.MAX_FAILED_DELTA_RUNS}'`,
  );
}

/**
 * Say why no read is asked for, and exit 0.
 * @param {string} reason
 * @returns {never}
 */
function skip(reason) {
  process.stderr.write(`no accumulated review of ${repo}#${pr}: ${reason}\n`);
  if (env.GITHUB_OUTPUT)
    appendFileSync(env.GITHUB_OUTPUT, "dispatched=false\n");
  process.exit(0);
}

if (budget === 0)
  skip("max-delta-reviews-per-pr is 0, so no accumulated review runs");

const gh = new GitHub();

const ROLLUP_QUERY = `query PullRequestRollup($owner: String!, $name: String!, $pr: Int!, $endCursor: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $pr) {
      state
      isDraft
      headRefOid
      commits(last: 1) {
        nodes {
          commit {
            statusCheckRollup {
              contexts(first: 100, after: $endCursor) {
                pageInfo { hasNextPage endCursor }
                nodes {
                  __typename
                  ... on CheckRun { name status conclusion startedAt checkSuite { workflowRun { workflow { name } } } }
                  ... on StatusContext { context state createdAt }
                }
              }
            }
          }
        }
      }
    }
  }
}`;

/**
 * The PR's state and every check and status on its head, in the flat shape `gh pr view --json
 * statusCheckRollup` gives: a status's `startedAt` is its createdAt, and a check names its
 * workflow as `workflowName`. Throws once the retry ladder is spent.
 */
async function pullRequestRollup() {
  /** @type {any[]} */
  const rollup = [];
  /** @type {any} */
  let pull = null;
  /** @type {string | null} */
  let endCursor = null;
  for (;;) {
    const cursor = endCursor;
    const data = await retry(`the check rollup of ${repo}#${pr}`, () =>
      gh.graphql(ROLLUP_QUERY, {
        ...splitRepo(repo),
        pr: Number(pr),
        endCursor: cursor,
      }),
    );
    pull = data?.repository?.pullRequest;
    if (!pull)
      throw new Error(`GraphQL: no pull request ${repo}#${pr} in the reply`);
    const contexts =
      pull.commits?.nodes?.[0]?.commit?.statusCheckRollup?.contexts;
    for (const c of contexts?.nodes ?? []) {
      rollup.push(
        c.__typename === "StatusContext"
          ? {
              __typename: c.__typename,
              context: c.context,
              state: c.state,
              startedAt: c.createdAt,
            }
          : {
              __typename: c.__typename,
              name: c.name,
              status: c.status,
              conclusion: c.conclusion,
              startedAt: c.startedAt,
              workflowName: c.checkSuite?.workflowRun?.workflow?.name ?? "",
            },
      );
    }
    if (!contexts?.pageInfo?.hasNextPage) break;
    endCursor = contexts.pageInfo.endCursor;
  }
  return {
    state: pull.state,
    isDraft: pull.isDraft,
    headSha: pull.headRefOid ?? "",
    rollup,
  };
}

/**
 * The checks that hold the read back, by name. The NEWEST run of each check decides (a cancelled
 * older run stays in the rollup), and an unstarted run (gh exports Go's zero time) counts as the
 * newest. A check no workflow produced is never merged with a same-named one. A check run must
 * have COMPLETED as SUCCESS, NEUTRAL or SKIPPED, and a status must be SUCCESS. The review gate is
 * excluded: it is red exactly while this read is owed, so waiting would deadlock.
 * @param {any[]} rollup
 */
function notReady(rollup) {
  /** @type {Map<string, any>} */
  const newestOf = new Map();
  const when = (/** @type {any} */ c) => {
    const at = c.startedAt ?? "";
    return at === "" || at.startsWith("0001-") ? "9999" : at;
  };
  rollup.forEach((c, index) => {
    const name = c.name ?? c.context ?? "";
    if (name === gateContext) return;
    const key = JSON.stringify([
      c.__typename,
      c.workflowName ? c.workflowName : index,
      name,
    ]);
    const held = newestOf.get(key);
    // Among equal start times the later entry wins, as jq's max_by picks it.
    if (held === undefined || when(c) >= when(held)) newestOf.set(key, c);
  });
  const red = [...newestOf.values()]
    .filter((c) =>
      c.__typename === "StatusContext"
        ? (c.state ?? "").toUpperCase() !== "SUCCESS"
        : (c.status ?? "").toUpperCase() !== "COMPLETED" ||
          !["SUCCESS", "NEUTRAL", "SKIPPED"].includes(
            (c.conclusion ?? "").toUpperCase(),
          ),
    )
    .map((c) => c.name ?? c.context ?? "an unnamed check");
  return [...new Set(red)].sort().join(", ");
}

const pull = await pullRequestRollup();
if (pull.state !== "OPEN") skip("it is not open");
if (pull.isDraft !== false) skip("it is a draft");
const headSha = pull.headSha;
if (!headSha) skip("GitHub reported no head commit for it");

const reviews = await readReviews(gh, repo, pr, reviewer);
const coverage = coverageOf(reviews);
if (coverage === null)
  skip(
    "no review covers it yet — its first read is the push-driven reviewer's",
  );
const covered = coverage.head;
const coveredAt = coverage.submittedAt;
if (covered === headSha)
  skip(`its head ${headSha.slice(0, 7)} is the head the last review read`);
// Abandonment is terminal, and this is where that binds on the asking side: the notice below is a
// decision, so a later run must not make it again.
if (deltaReadAbandoned(reviews)) {
  skip(
    "its accumulated read was abandoned — a notice on the pull request says which commits went unread",
  );
}
if (deltaReviewsCount(reviews) >= budget)
  skip(`it has spent all ${budget} accumulated read(s)`);

const gating = await unresolvedGatingFindings(
  gh,
  repo,
  pr,
  severityConfig,
  reviewer,
);
if (gating.length > 0) {
  skip(
    `${gating.length} unresolved reviewer finding(s) still hold it — the author has work to push`,
  );
}
const waiting = notReady(pull.rollup);
if (waiting) skip(`it is not ready to merge yet (${waiting})`);

// A read that keeps dying must not be re-dispatched forever. Only runs started after the covered
// review count, because a new push re-arms the read by moving the head. The bound is a COUNT, so
// it needs every run in the window: `created` asks the API for that window, which keeps the paged
// walk bounded. `%3E%3D` is `>=`.
const match = env.RUN_NAME_MATCH || `PR ${pr}`;
const runPages = await retry(`the dispatched runs of ${reviewWorkflow}`, () =>
  gh.pages(
    `repos/${repo}/actions/workflows/${reviewWorkflow}/runs?event=workflow_dispatch&per_page=100&created=%3E%3D${coveredAt}`,
  ),
);
const failed = runPages
  .flatMap((p) => p.workflow_runs ?? [])
  .filter(
    (/** @type {any} */ r) =>
      (r.display_title ?? "").endsWith(match) &&
      (r.created_at ?? "") > coveredAt &&
      r.status === "completed" &&
      r.conclusion !== "success",
  ).length;

if (failed >= maxFailedRuns) {
  // Giving up is a decision, and a decision that stamps nothing holds the merge forever. So say it
  // out loud, keeping the OLD covered head because nothing read the new one. A read that landed
  // while this was deciding covers a head nobody had read, so coverage is read again first.
  const fresh = await readReviews(gh, repo, pr, reviewer);
  if ((coverageOf(fresh)?.head ?? "") !== covered) {
    skip(
      "a review landed while this was deciding, so the read it was about to abandon is done",
    );
  }
  const at = covered.slice(0, 7);
  const body = `${coverageStamp(covered, "", "", "delta", ABANDONED_COVERAGE_SCOPE)}\n\nThe accumulated review of this pull request was started ${failed} time(s) since the review of ${at} and did not complete. Nothing will ask for it again, so the commits pushed after ${at} are NOT reviewed. Fix the reviewer rather than re-running it; a human should read those commits before merging.`;
  await retry(`the abandoned-read notice on ${repo}#${pr}`, () =>
    gh.rest("POST", `repos/${repo}/pulls/${pr}/reviews`, {
      event: "COMMENT",
      body,
    }),
  );
  // A review posted with the workflow GITHUB_TOKEN starts no workflow run, so nothing re-reads
  // the gate on its own. Re-evaluate it here, on the head the gate's own clause (c) reads.
  const gate = spawnSync(
    process.execPath,
    [fileURLToPath(new URL("./review-findings-gate.mjs", import.meta.url))],
    {
      env: {
        ...env,
        PR: pr,
        REPORT_SHA: headSha,
        SEVERITY_CONFIG: severityConfig,
      },
      stdio: ["ignore", "inherit", "inherit"],
    },
  );
  if (gate.status !== 0) process.exit(gate.status ?? 1);
  skip(
    `${failed} accumulated read(s) of it have failed since the last review — said so on the pull request and ended the read; fix the reviewer rather than re-running it`,
  );
}

const ref =
  env.DISPATCH_REF ||
  (await retry(`the repository ${repo}`, () => gh.rest("GET", `repos/${repo}`)))
    .default_branch;
await retry(`the dispatch of ${reviewWorkflow}`, () =>
  gh.rest(
    "POST",
    `repos/${repo}/actions/workflows/${reviewWorkflow}/dispatches`,
    {
      ref,
      inputs: { pr },
    },
  ),
);
process.stderr.write(
  `asked for the accumulated review of ${repo}#${pr}: covered to ${covered.slice(0, 7)}, head is ${headSha.slice(0, 7)}\n`,
);
if (env.GITHUB_OUTPUT) appendFileSync(env.GITHUB_OUTPUT, "dispatched=true\n");
