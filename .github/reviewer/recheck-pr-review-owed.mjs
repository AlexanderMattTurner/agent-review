// Re-ask, from inside the prepare job's per-PR concurrency group, whether this PR still owes the
// read decide asked for. Emits skip=true/false to GITHUB_OUTPUT.
//
// READ_KIND picks which budget answers. `first` counts whole-diff reads against
// `max-reviews-per-pr`, and `delta` counts accumulated reads against `max-delta-reviews-per-pr`.
// The two never share a budget, so a delta read that lost this race cannot cancel the first read
// a PR is still owed.
//
// The group serializes prepare JOBS only, and the read and post jobs run after prepare releases
// it. So a read of the submitted reviews alone still races them, and an earlier run of this
// workflow with a live read or post job on this PR also counts as a read being spent.
//
// Fails toward REVIEWING: a query that exhausts the retry ladder emits skip=false. Losing a read
// the PR still owes is worse than one duplicate.
//
// OPTIN names decide's opt-in arm, and then the budget does NOT answer: the `[opus-review]`
// keyword and the review label fire whatever the count says. The re-check asks that arm's own
// question instead. `keyword`: has a review read HEAD_SHA? `label`: was a read submitted after
// LABEL_ADDED_AT? Either yields to any read of this PR still in flight.
//
// Env: GH_TOKEN, REPO, PR, GITHUB_RUN_ID, GITHUB_WORKFLOW_REF, MAX_REVIEWS_PER_PR,
//      MAX_DELTA_REVIEWS_PER_PR; READS_MARKED_FROM, READ_KIND (default `first`), OPTIN,
//      HEAD_SHA, LABEL_ADDED_AT and RUN_NAME_MATCH are optional.

import { GitHub, requireEnv, retry, setOutputs } from "./lib-github.mjs";
import {
  deltaReviewsCount,
  readReviews,
  realReviewerReviews,
  refuse,
  requireDeltaReviewBudget,
  requireReadsMarkedFrom,
  requireReviewBudget,
  reviewsCoverHead,
  reviewsSince,
} from "./lib-reviews.mjs";

const env = process.env;
const repo = requireEnv("REPO", "REPO (owner/name) required");
const pr = requireEnv("PR", "PR (number) required");
if (!/^[1-9]\d*$/.test(pr))
  refuse(`PR must be a pull request number, not '${pr}'`);
const runId = Number(requireEnv("GITHUB_RUN_ID", "GITHUB_RUN_ID required"));
// owner/repo/.github/workflows/<file>@ref -> <file>, which scopes the runs query to this workflow.
const workflowFile = requireEnv(
  "GITHUB_WORKFLOW_REF",
  "GITHUB_WORKFLOW_REF required",
)
  .split("@")[0]
  .split("/")
  .at(-1);
// GraphQL omits the REST `[bot]` suffix; readReviews compares the bare login.
const REVIEWER = "github-actions";
// The same budgets decide-pr-review-trigger.mjs reads, through the same helpers, so the two
// cannot disagree about whether this PR still owes a read.
const maxReviews = requireReviewBudget(env);
const maxDeltaReviews = requireDeltaReviewBudget(env);
// The cutover date the count is read against; empty means the stamp alone decides.
const readsMarkedFrom = requireReadsMarkedFrom(env);
const readKind = env.READ_KIND || "first";
const optin = env.OPTIN || "";
if (optin !== "" && optin !== "keyword" && optin !== "label") {
  refuse(`OPTIN must be keyword or label, not '${optin}'`);
}

/** @type {number} */
let budget;
/** @type {string} */
let kind;
if (optin) {
  // Any read of this PR still in flight answers the opt-in as well as this run would.
  budget = 1;
  kind = `opt-in (${optin})`;
} else if (readKind === "delta") {
  budget = maxDeltaReviews;
  kind = "accumulated";
} else {
  budget = maxReviews;
  kind = "whole-diff";
}

/**
 * Write the verdict and exit.
 * @param {"true" | "false"} skip
 * @param {string} reason
 * @returns {never}
 */
function emit(skip, reason) {
  setOutputs({ skip });
  process.stdout.write(`recheck: skip=${skip} (${reason})\n`);
  process.exit(0);
}

const gh = new GitHub();
// The arm's own question is asked before the network, so a missing input fails here.
const headSha =
  optin === "keyword"
    ? requireEnv("HEAD_SHA", "HEAD_SHA required for the keyword opt-in")
    : "";
const labelAddedAt =
  optin === "label"
    ? requireEnv(
        "LABEL_ADDED_AT",
        "LABEL_ADDED_AT required for the label opt-in",
      )
    : "";

let count = 0;
try {
  const reviews = await readReviews(gh, repo, pr, REVIEWER);
  if (optin === "keyword") {
    if (reviewsCoverHead(reviews, headSha)) {
      emit(
        "true",
        `a read that landed while this run queued already answers the ${optin} opt-in on ${repo}#${pr}`,
      );
    }
  } else if (optin === "label") {
    if (
      reviewsSince(realReviewerReviews(reviews, readsMarkedFrom), labelAddedAt)
    ) {
      emit(
        "true",
        `a read that landed while this run queued already answers the ${optin} opt-in on ${repo}#${pr}`,
      );
    }
  } else if (readKind === "delta") {
    // The accumulated reads are the ones realReviewerReviews filters OUT, so this arm counts
    // them off the unfiltered read through their own stamp.
    count = deltaReviewsCount(reviews);
  } else {
    count = realReviewerReviews(reviews, readsMarkedFrom).length;
  }
} catch {
  emit(
    "false",
    `could not read ${repo}#${pr} reviews (exhausted the retry ladder) — reviewing rather than risking a read the PR still owes`,
  );
}
if (count >= budget) {
  emit(
    "true",
    `${repo}#${pr} has spent all ${budget} ${kind} read(s) — this run buys none`,
  );
}

// The earlier run's prepare job released the group while its read and post jobs still generate
// the review, so no submitted review exists yet. Those jobs are what this run must yield to. A
// `workflow_run` run names no pull request at the run level, so reviewLive attributes a run to
// this PR by its read job, whose name carries the PR number decide resolved.
//
// Candidates are filtered here on "not completed" rather than with the API's
// status=in_progress: a run whose read job still waits for a runner reports `queued`. Only runs
// OLDER than this one count, because a newer run is waiting on this one.
//
// A dispatched accumulated read is narrowed first by the caller's `run-name`, the same handle
// dispatch-delta-review.mjs bounds its retries with. An opt-in yields to a read of either kind.
const delta = readKind === "delta" && !optin;
const event = delta
  ? "event=workflow_dispatch&"
  : optin
    ? ""
    : "event=workflow_run&";
const match = env.RUN_NAME_MATCH || `PR ${pr}`;
/** @type {number[]} */
let candidates;
try {
  // One page, newest first: a live read sits near the top. A read pushed past 100 newer runs is
  // missed, and that costs a second paid read, never a skipped one.
  const page = await retry(`the in-flight runs of ${repo}`, () =>
    gh.rest(
      "GET",
      `repos/${repo}/actions/workflows/${workflowFile}/runs?${event}per_page=100`,
    ),
  );
  candidates = (page.workflow_runs ?? [])
    .filter(
      (/** @type {any} */ r) =>
        r.status !== "completed" &&
        r.id < runId &&
        (!delta || (r.display_title ?? "").endsWith(match)),
    )
    .map((/** @type {any} */ r) => r.id);
} catch {
  emit(
    "false",
    `could not read ${repo} in-flight runs (exhausted the retry ladder) — reviewing rather than risking a read the PR still owes`,
  );
}

// INVARIANT: the read job's name is matched UNANCHORED at the start. A reusable workflow's jobs
// are named "<caller job> / <job name>" in the runs API, and each read leg adds its matrix value
// after the name, so an anchored match finds no live read and the PR buys a second paid read.
// The PR number must END at a non-digit, so PR 4 is not PR 42.
const READ_JOB = new RegExp(
  `Claude PR review \\(read\\) of PR ${pr}($|[^0-9])`,
);

/**
 * True when run `id` is the read in flight: one of its read legs is live, or its post job is live
 * AFTER a leg delivered. Most of what keeps a run in flight is not a review anybody waits on (an
 * older run still in `decide`, or a post whose read failed), and counting one would leave this
 * head with no whole-diff read at all. A jobs list that cannot be read is not evidence of a review
 * in flight, so it falls through to reviewing.
 * @param {number} id
 */
async function reviewLive(id) {
  /** @type {any[]} */
  let jobs;
  try {
    jobs = (
      await retry(`the jobs of run ${id}`, () =>
        gh.pages(`repos/${repo}/actions/runs/${id}/jobs`),
      )
    ).flatMap((/** @type {any} */ page) => page.jobs ?? []);
  } catch {
    return false;
  }
  const reads = jobs.filter((j) => READ_JOB.test(j.name ?? ""));
  return (
    reads.some((j) => j.status !== "completed") ||
    (reads.some((j) => j.conclusion === "success") &&
      jobs.some(
        (j) =>
          (j.name ?? "").endsWith("Post the PR review") &&
          j.status !== "completed",
      ))
  );
}

let inflight = 0;
for (const id of candidates) {
  if (await reviewLive(id)) inflight += 1;
}

// A read in flight only cancels this one once it fills the budget. Counting it as a stop whatever
// the budget says would drop this event at a budget of 3 with one read spent and one generating,
// and leave the third owed with no event to buy it.
if (count + inflight >= budget) {
  emit(
    "true",
    `an earlier run of this workflow is still reviewing ${repo}#${pr} (${inflight} with a live read or post job) — those fill the ${budget} ${kind} read(s) this PR may spend`,
  );
}
emit(
  "false",
  `${repo}#${pr} has spent ${count} of ${budget} ${kind} read(s), with ${inflight} in flight — running this one`,
);
