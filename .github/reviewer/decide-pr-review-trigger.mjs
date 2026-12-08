// Decide whether the PR reviewer (the `review` job in review.yaml) runs for this pull request.
// Writes run=true/false and what the review job reads back to GITHUB_OUTPUT. The model is the
// reusable workflow's `model` input and is not decided here.
//
// Budget: `max-reviews-per-pr` whole-diff reads per PR, 1 by default. A later push is not re-read
// once they are spent. The review-findings gate holds the merge on the threads that read opened.
// [opus-review] is the way to ask for a fresh look at a head.
//
// A DRAFT is reviewed like any other PR, and the base branch decides nothing, so a stacked child
// cannot merge with the review gate red.
//
// The `workflow_run` arm decides from the PR's STATE, never from the event that started the
// trigger run: the author writes that trigger, so it can fire on any event at any time. Each arm
// is bounded by what the API says has been read:
//   (1) "[opus-review]" in the head commit TITLE, from a trusted author: one read per tagged head;
//   (2) the REVIEW_LABEL label: one read per add, so no read was submitted after LABEL_ADDED_AT;
//   (3) fewer reads spent than the budget: the first read, and its re-arm after a read posted
//       nothing.
// Each emits recheck=true, because a run for a later event can decide the same read while this
// one still reads. `optin` names arm (1) or (2), so the re-check asks that arm's question.
//
// `dispatch` is the arm for the ACCUMULATED read of the pushes after the covered head. It spends
// `max-delta-reviews-per-pr`, never the first-read budget. A dispatch for a PR nothing has read
// yet is its FIRST read, under the first-read budget.
//
// Security: the untrusted head is never checked out or executed, and is matched only as DATA.
//
// Env: GH_TOKEN, ACTION (workflow_run or dispatch), REPO, HEAD_SHA, PR, REVIEW_LABEL,
//      MAX_REVIEWS_PER_PR, MAX_DELTA_REVIEWS_PER_PR; LABEL_ADDED_AT (empty while the label is
//      absent) and READS_MARKED_FROM are optional. On `dispatch` HEAD_SHA is read from the API.

import { GitHub, requireEnv, retry, setOutputs } from "./lib-github.mjs";
import {
  coverageOf,
  deltaReviewsCount,
  latestReview,
  prAuthorFacts,
  readReviews,
  realReviewerReviews,
  refuse,
  requireDeltaReviewBudget,
  requireReadsMarkedFrom,
  requireReviewBudget,
  reviewsCoverHead,
  reviewsSince,
} from "./lib-reviews.mjs";

const KEYWORD = "[opus-review]";
// Posts with GITHUB_TOKEN, so every review from this bot is one whole-diff read of this PR.
const REVIEWER = "github-actions[bot]";

const env = process.env;
const reviewLabel = env.REVIEW_LABEL || "needs-auto-review";
const labelAddedAt = env.LABEL_ADDED_AT || "";
// How many whole-diff reads this PR may spend on the AUTOMATIC arms. The opt-ins fire whatever the
// count says, but a read either one posts still counts.
const maxReviews = requireReviewBudget(env);
const maxDeltaReviews = requireDeltaReviewBudget(env);
const readsMarkedFrom = requireReadsMarkedFrom(env);
// An EMPTY action is a real value: it names no arm, so it reviews nothing.
const action = env.ACTION ?? refuse("ACTION: ACTION required");
const repo = requireEnv("REPO", "REPO (owner/name) required");
const pr = env.PR || "";
const gh = new GitHub();

// What the review job reads back, written on EVERY decision, so a job that runs never re-derives
// it from an event payload the dispatch arm has not got.
let readKind = "first";
let since = "";
let optin = "";
let headSha = env.HEAD_SHA || "";

/**
 * Write the decision and exit.
 * @param {boolean} run
 * @param {string} reason
 * @param {boolean} [recheck]
 * @returns {never}
 */
function emit(run, reason, recheck = false) {
  setOutputs({
    run: String(run),
    recheck: String(recheck),
    pr,
    head_sha: headSha,
    read: readKind,
    since,
    optin,
    label_at: labelAddedAt,
  });
  process.stdout.write(
    `decision: run=${run} recheck=${recheck} read=${readKind} optin=${optin || "none"} head=${headSha || "unknown"} (${reason})\n`,
  );
  process.exit(0);
}

/**
 * The reviewer's reviews, or null when the read failed.
 * @returns {Promise<import("./lib-reviews.mjs").Review[] | null>}
 */
async function reviewsOrNull() {
  try {
    return await readReviews(gh, repo, pr, REVIEWER);
  } catch {
    return null;
  }
}

if (action === "dispatch") {
  // The accumulated read. The sweep already decided this PR is worth one; this re-asks the two
  // questions that can have changed since, because a push or another run can land in between.
  if (!pr) requireEnv("PR", "PR required on the dispatch arm");
  try {
    const pull = await retry(`the pull request ${repo}#${pr}`, () =>
      gh.rest("GET", `repos/${repo}/pulls/${pr}`),
    );
    headSha = pull.head?.sha ?? "";
  } catch {
    headSha = "";
  }
  if (!headSha) {
    emit(
      false,
      `could not read ${repo}#${pr}'s live head — not reviewing rather than reading an unnamed commit`,
    );
  }
  const reviews = await reviewsOrNull();
  if (reviews === null) {
    emit(
      false,
      `could not read ${repo}#${pr} reviews — not reviewing rather than guessing what is covered`,
    );
  }
  const coverage = coverageOf(reviews);
  if (coverage === null) {
    // Nothing has read this PR, so this is its FIRST read, under the first-read budget.
    const spent = realReviewerReviews(reviews, readsMarkedFrom).length;
    if (spent < maxReviews) {
      emit(
        true,
        `no review covers ${repo}#${pr} yet — this dispatch buys its first read`,
        true,
      );
    }
    emit(
      false,
      `no review of ${repo}#${pr} carries a coverage stamp and its ${maxReviews} read(s) are spent`,
    );
  }
  const covered = coverage.head;
  const deltas = deltaReviewsCount(reviews);
  if (covered === headSha) {
    emit(
      false,
      `${repo}#${pr}'s head ${headSha} is already covered by a review — nothing to re-read`,
    );
  }
  if (deltas >= maxDeltaReviews) {
    emit(
      false,
      `${repo}#${pr} has spent all ${maxDeltaReviews} accumulated read(s) — the pushes after ${covered} stay unread`,
    );
  }
  readKind = "delta";
  since = covered;
  emit(
    true,
    `${repo}#${pr} is covered only to ${covered}; reading the pushes since then (${deltas} of ${maxDeltaReviews} accumulated read(s) spent)`,
    true,
  );
}
if (action !== "workflow_run")
  emit(false, `no automatic review on '${action}'`);
// The resolver read HEAD_SHA from the API and checked it is the live head.
headSha = requireEnv("HEAD_SHA", "HEAD_SHA required on the workflow_run arm");

// Trigger 1: [opus-review] in the head commit TITLE. Fetched by SHA, not from the PR-commits list,
// which the API caps at 250, so on a heavily-revised PR the head would fall off it. A failed read
// opts nothing in: the error body is never searched as a commit subject.
let message = "";
try {
  message =
    (await gh.rest("GET", `repos/${repo}/commits/${headSha}`)).commit
      ?.message ?? "";
} catch {
  message = "";
}
const subject = message.split("\n")[0];
// INVARIANT — this keeps an untrusted author from buying a paid read per push: the author writes
// the commit title, so only a trusted author may opt in by it. A failed read counts as untrusted.
if (subject.toLowerCase().includes(KEYWORD)) {
  let facts = null;
  try {
    facts = await prAuthorFacts(gh, repo, pr);
  } catch {
    facts = null;
  }
  if (!facts?.trusted) {
    process.stdout.write(
      `ignoring ${KEYWORD}: the author's association is ${facts ? facts.association : "unreadable"}, so only the ${reviewLabel} label opts this PR in\n`,
    );
  } else {
    const reviews = await reviewsOrNull();
    if (reviews === null) {
      emit(
        false,
        `could not read ${repo}#${pr} reviews — not reviewing rather than reading ${headSha} a second time`,
      );
    }
    if (!reviewsCoverHead(reviews, headSha)) {
      optin = "keyword";
      emit(true, `${KEYWORD} in head commit title`, true);
    }
    process.stdout.write(
      `ignoring ${KEYWORD}: a review already read ${headSha}\n`,
    );
  }
}

// Trigger 2: the on-demand label. A person adds it, so it buys one read per add: a read submitted
// after the latest add has answered it.
if (labelAddedAt) {
  const reviews = await reviewsOrNull();
  if (reviews === null) {
    emit(
      false,
      `could not read ${repo}#${pr} reviews — not reviewing rather than guessing whether the ${reviewLabel} label was answered`,
    );
  }
  if (
    !reviewsSince(realReviewerReviews(reviews, readsMarkedFrom), labelAddedAt)
  ) {
    optin = "label";
    emit(
      true,
      `the ${reviewLabel} label, added at ${labelAddedAt}, asks for a review`,
      true,
    );
  }
  process.stdout.write(
    `the ${reviewLabel} label added at ${labelAddedAt} was answered by a later read\n`,
  );
}

// A budget of 0 is decided by the constant alone, so this arm pays no read.
if (maxReviews === 0)
  emit(
    false,
    "max-reviews-per-pr is 0, so no automatic review runs on this PR",
  );

// Trigger 3. A failed read must keep the fail-safe of not reviewing, while an empty successful
// read is the strongest reason to review, so the two are never folded together.
const reviews = await reviewsOrNull();
if (reviews === null) {
  emit(
    false,
    `could not read ${repo}#${pr} reviews (exhausted the retry ladder) — not reviewing rather than guessing`,
  );
}
const spent = realReviewerReviews(reviews, readsMarkedFrom);
if (spent.length < maxReviews) {
  // recheck=true: a still-generating review is invisible here, so the review job re-asks after
  // its concurrency group serializes behind it.
  emit(
    true,
    `${REVIEWER} has spent ${spent.length} of ${maxReviews} read(s) on this PR — running one on ${headSha}`,
    true,
  );
}
const latest = latestReview(spent);
emit(
  false,
  `${REVIEWER} has spent all ${maxReviews} read(s) on this PR (latest: ${latest?.state ?? ""}, at ${latest?.reviewedSha || "an unrecorded commit"}) — ${headSha} is not re-read; push a commit titled ${KEYWORD} for a full re-read`,
);
