// The review merge gate, as ONE stateless predicate. A pull request is clear to merge when:
//   (a) the automated reviewer has read it at least once, or owes it no read (the skip set);
//   (b) no reviewer-rooted thread that still holds (threadCleared) carries a gating finding;
//   (c) no push after the covered head is still owed an accumulated read;
//   (d) no read fell short, unless a later complete read made up for it or the hold was resolved.
//
// PROBLEM CLASS — auto-merge landing a pull request past the reviewer. Clause (a) is PR-SCOPED:
// the reviewer does not read every push, so a head-scoped clause would hold a reviewed PR forever.
// Clause (c) is off when neither MAX_DELTA_REVIEWS_PER_PR nor the SSOT sets a budget. A dismissed
// review still counts as a read. Clause (d) reads the summary review's markers, so a hold thread
// that failed to post leaves the merge held. Which threads gate comes from SEVERITY_CONFIG.
//
// REPORT_SHA set: post the verdict as a COMMIT STATUS under GATE_CONTEXT and exit 0. A check run
// for a bare sha lands in a suite with no pull request. REPORT_SHA unset: exit 0 when green, 1
// otherwise. GATE_UNREPORTED posts a red verdict for a caller run that died. A failed read is red.
//
// Env: GH_TOKEN, GH_REPO (owner/name), PR, SEVERITY_CONFIG.
// Optional: GATE_CONTEXT (else the SSOT's gate_context), REPORT_SHA, RUN_URL, GATE_UNREPORTED,
// UNREVIEWED_STATE (pending or failure), MAX_DELTA_REVIEWS_PER_PR, RECHECK_LABEL,
// REVIEWER_LOGIN, REVIEW_LABEL, REVIEW_SKIP_TYPES, REVIEW_SKIP_BOT_AUTHORS.

import { existsSync, readFileSync } from "node:fs";

import { GitHub, requireEnv, retry } from "./lib-github.mjs";
import {
  coverageOf,
  deltaReadAbandoned,
  deltaReviewsCount,
  prReviewIsSkipped,
  readReviews,
  refuse,
  resolveDeltaReviewBudget,
  reviewShortfalls,
  reviewSkipConfig,
  shortfallHoldOverridden,
  unresolvedGatingFindings,
} from "./lib-reviews.mjs";

const env = process.env;
const skip = reviewSkipConfig(env);
const repo = requireEnv("GH_REPO", "GH_REPO required");
const pr = requireEnv("PR", "PR number required");
requireEnv("GH_TOKEN", "GH_TOKEN required");
const severityConfig = requireEnv(
  "SEVERITY_CONFIG",
  "SEVERITY_CONFIG required — the severity SSOT of the consumer",
);
if (!existsSync(severityConfig)) {
  refuse(
    `missing ${severityConfig} — the gate cannot know which severities gate; failing closed`,
  );
}
// MUST stay byte-identical to the consumer's required-check context, so it comes from the SSOT
// rather than a caller's literal. A caller may still override it for a second gate of its own.
const gateContext =
  env.GATE_CONTEXT ||
  JSON.parse(readFileSync(severityConfig, "utf8")).gate_context;
if (typeof gateContext !== "string" || gateContext === "") {
  refuse(`GATE_CONTEXT: no gate_context in ${severityConfig} and none passed`);
}
// The reviewer posts with the workflow GITHUB_TOKEN, so its reviews and threads are authored by
// github-actions[bot]. A consumer whose reviewer runs under an App or a PAT passes REVIEWER_LOGIN.
// ONE login, not a set: no consumer config carries a per-login severity model.
const reviewer = env.REVIEWER_LOGIN || "github-actions";
const reportSha = env.REPORT_SHA || "";
const gh = new GitHub();

/**
 * Post the verdict as a commit status on REPORT_SHA. GitHub REJECTS any non-BMP code point in a
 * description, and a rejected POST hangs the PR at "Expected", so those code points are dropped.
 * It caps a description at 140 characters, so the full reason lives in this run's log.
 * @param {string} state
 * @param {string} description
 */
async function postVerdict(state, description) {
  let text = [...description]
    .filter((c) => (c.codePointAt(0) ?? 0) <= 0xffff)
    .join("");
  if (text !== description) {
    process.stderr.write(
      "stripped non-BMP characters from the status description; the log line above carries the full reason\n",
    );
  }
  if (text.length > 140) text = `${text.slice(0, 137)}...`;
  await retry(`the status on ${reportSha}`, () =>
    gh.rest("POST", `repos/${repo}/statuses/${reportSha}`, {
      state,
      context: gateContext,
      description: text,
      target_url: env.RUN_URL || "",
    }),
  );
}

// GATE_UNREPORTED: the evaluation never reached its POST, so report red here. An unposted
// REQUIRED context reads as "Expected — Waiting for status to be reported", which nothing
// re-derives until the next push or a re-check label.
if (env.GATE_UNREPORTED) {
  requireEnv("REPORT_SHA", "REPORT_SHA required to report an unevaluated gate");
  await postVerdict(
    "failure",
    `the gate evaluation did not complete — re-run it by removing and re-adding the ${env.RECHECK_LABEL || "recheck-review-gate"} label`,
  );
  process.stderr.write(
    `posted failure status '${gateContext}' on ${reportSha}: evaluation did not complete\n`,
  );
  process.exit(0);
}

const reviews = await readReviews(gh, repo, pr, reviewer);

/**
 * True when the consumer's reviewer owes this PR no review. A failed read answers false, which
 * holds the PR at unreviewed: the closed direction.
 */
async function skipped() {
  try {
    return await prReviewIsSkipped(gh, repo, pr, skip);
  } catch (err) {
    process.stderr.write(
      `could not read whether ${repo}#${pr} is in the skip set (${/** @type {Error} */ (err).message}); waiting for a review\n`,
    );
    return false;
  }
}

/**
 * Clause (d): why a read that fell short still holds the merge, or "". INVARIANT — this is the
 * refusal that keeps unread code from merging. Only a later complete read or a settled hold
 * thread lifts it. A withheld read has no hold thread, so only the read a trusted person opts it
 * into lifts that one.
 */
async function shortfallHoldReason() {
  const shortfall = reviewShortfalls(reviews);
  if (shortfall === null) return "";
  const { kinds } = shortfall;
  if (kinds.length === 1 && kinds[0] === "withheld") {
    return `read withheld: too many read legs for an author outside the repo; a maintainer adds the ${skip.label} label to start the read`;
  }
  if (
    await shortfallHoldOverridden(
      gh,
      repo,
      pr,
      shortfall.since,
      shortfall.latest,
      reviewer,
    )
  ) {
    return "";
  }
  const what = [
    ...(kinds.includes("incomplete") ? ["files went unread"] : []),
    ...(kinds.includes("unposted")
      ? ["findings could not be posted as threads"]
      : []),
    ...(kinds.includes("withheld") ? ["a read was withheld"] : []),
  ];
  return `reviewer fell short (${what.join("; ")}): a complete read, or a reply with a verdict and then a resolve on the hold thread, clears it`;
}

/**
 * The live head, or "" when it cannot be read. A can't-verify must not invent a hold.
 */
async function liveHead() {
  try {
    const pull = await retry(`the pull request ${repo}#${pr}`, () =>
      gh.rest("GET", `repos/${repo}/pulls/${pr}`),
    );
    return pull.head?.sha ?? "";
  } catch {
    return "";
  }
}

let verdict;
let reason;
// Clause (a). A pull request in the skip set still goes through clause (b): the degraded review
// path posts its finding comments before its review, so greening on the waiver alone could
// publish success over an open finding.
if (reviews.length === 0 && !(await skipped())) {
  verdict = "unreviewed";
  reason = "waiting for the automated review of this pull request";
} else {
  const gating = await unresolvedGatingFindings(
    gh,
    repo,
    pr,
    severityConfig,
    reviewer,
  );
  const shortfall = await shortfallHoldReason();
  if (shortfall) {
    verdict = "red";
    reason = shortfall;
    if (gating.length > 0)
      reason += `; ${gating.length} reviewer finding(s) also gate the merge`;
  } else if (gating.length === 0) {
    verdict = "green";
    reason =
      reviews.length === 0
        ? "the reviewer owes this pull request no review, and no unresolved thread carries a gating finding"
        : "the reviewer has reviewed this PR and no unresolved thread carries a gating finding";
    // Clause (c), read against the LIVE head: the merge-queue leg sets no REPORT_SHA, and the
    // claim is about the pull request's current head.
    const budget = resolveDeltaReviewBudget(env);
    const covered = budget === null ? "" : (coverageOf(reviews)?.head ?? "");
    const live = covered ? await liveHead() : "";
    if (live && live !== covered) {
      const at = covered.slice(0, 7);
      if (deltaReadAbandoned(reviews)) {
        reason = `reviewed at ${at}; the accumulated read was abandoned, so the pushes after it were NOT read`;
      } else if (deltaReviewsCount(reviews) < /** @type {number} */ (budget)) {
        verdict = "uncovered";
        reason = `reviewed at ${at}; the pushes since it are waiting for the accumulated review`;
      } else {
        reason = `reviewed at ${at}; the accumulated read is spent, so the pushes after it were NOT read`;
      }
    }
  } else {
    verdict = "red";
    const where = gating
      .map((g) => `${g.path ?? "(general)"}${g.line ? `:${g.line}` : ""}`)
      .join(", ");
    reason = `${gating.length} reviewer finding(s) still gate the merge: ${where} — fix each one or reply with a verdict, then resolve its thread`;
  }
}

process.stderr.write(
  `review-findings gate on ${repo}#${pr}: ${verdict} — ${reason}\n`,
);

if (!reportSha) process.exit(verdict === "green" ? 0 : 1);

/**
 * The state for a head nothing has read. ALLOWLISTED, never spliced: it must never be `success`,
 * and a consumer input reaching `state=` unchecked is how a gate posts green over an unread PR.
 * Anything else fails CLOSED to `failure`.
 * @param {boolean} warn
 */
function unreadState(warn) {
  const chosen = env.UNREVIEWED_STATE || "pending";
  if (chosen === "pending" || chosen === "failure") return chosen;
  if (warn) {
    process.stderr.write(
      `::warning::unreviewed-state '${chosen}' is not pending or failure — reporting failure\n`,
    );
  }
  return "failure";
}

const state =
  verdict === "green"
    ? "success"
    : verdict === "uncovered"
      ? unreadState(false)
      : verdict === "unreviewed"
        ? unreadState(true)
        : "failure";
await postVerdict(state, reason);
process.stderr.write(
  `posted ${state} status '${gateContext}' on ${reportSha}\n`,
);
