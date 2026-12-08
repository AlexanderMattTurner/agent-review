// Sweep every open, non-draft, human-authored PR and re-evaluate the pieces of automated-reviewer
// state that no workflow event re-evaluates:
//   * the reviewer's hold: approve-if-reviewer-hold-clear.sh, the one source of truth for "the
//     hold is cleared -> approve";
//   * the `Automated review posted` merge gate: review-findings-gate.sh, which stays RED while
//     one of the reviewer's finding threads is unresolved;
//   * the ACCUMULATED review of the pushes since the last one: dispatch-delta-review.sh, which
//     starts a read only when the PR is otherwise ready to merge. Skipped entirely unless
//     REVIEW_WORKFLOW names the workflow to dispatch.
//
// This is the no-push safety net. GitHub fires no event when a review thread is resolved, so a
// PR whose author resolves every finding without pushing gets neither the push-time approve nor
// a fresh gate verdict, and the gate would hold it red after the findings were handled. This
// script only SELECTS PRs; each verdict stays in the script that owns it, so every caller
// reaches the same one.
//
// Env: GH_TOKEN, GH_REPO (owner/name); REVIEWER_LOGIN optional (passed through).
//      REVIEW_WORKFLOW and MAX_DELTA_REVIEWS_PER_PR enable the accumulated read.
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

import { GitHub, requireEnv } from "../reviewer/lib-github.mjs";

const repo = requireEnv("GH_REPO", "GH_REPO required");

/** @param {string} rel */
const sibling = (rel) => fileURLToPath(new URL(rel, import.meta.url));
const approve = sibling("./approve-if-reviewer-hold-clear.sh");
const gate = sibling("../reviewer/review-findings-gate.sh");
const dispatcher = sibling("../reviewer/dispatch-delta-review.sh");
// The severity SSOT both the gate and the dispatcher read, resolved once.
const severityConfig = sibling("../../config/review-severities.json");

const SWEEP_PR_LIMIT = 200;

// The newest SWEEP_PR_LIMIT open pull requests, as `gh pr list --limit 200` selected them: the
// same operation name, order and author type.
const QUERY = `query PullRequestList($owner: String!, $repo: String!, $limit: Int!, $endCursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequests(states: OPEN, first: $limit, after: $endCursor, orderBy: {field: CREATED_AT, direction: DESC}) {
      nodes { number isDraft headRefOid author { login __typename } }
      pageInfo { hasNextPage endCursor }
    }
  }
}`;

/** @returns {Promise<Array<{number: number, isDraft: boolean, headRefOid: string, author: {__typename?: string} | null}>>} */
async function openPullRequests() {
  const github = new GitHub();
  const [owner, name] = repo.split("/");
  const pulls = [];
  /** @type {string | null} */
  let endCursor = null;
  while (pulls.length < SWEEP_PR_LIMIT) {
    const data = await github.graphql(QUERY, {
      owner,
      repo: name,
      limit: Math.min(100, SWEEP_PR_LIMIT - pulls.length),
      endCursor,
    });
    const connection = data.repository.pullRequests;
    pulls.push(...connection.nodes);
    if (!connection.pageInfo.hasNextPage) break;
    endCursor = connection.pageInfo.endCursor;
  }
  return pulls;
}

// Open, non-draft PRs authored by a real user, mirroring the per-event workflows' draft and bot
// guard: bot-authored PRs (Dependabot and others) are handled elsewhere and never
// Claude-reviewed. A failed read throws, so the sweep goes red rather than sweeping nothing.
const pulls = await openPullRequests();
// A full page means the repo may have more open PRs than this sweep can see, so the excess would
// be silently never swept. Warn rather than quietly under-sweep.
if (pulls.length >= SWEEP_PR_LIMIT) {
  process.stderr.write(
    `::warning::sweep-reviewer-holds: open-PR page hit the ${SWEEP_PR_LIMIT} cap; PRs beyond this are not swept. Raise SWEEP_PR_LIMIT or paginate.\n`,
  );
}
// The head the gate verdict is posted on comes from this listing rather than a second read per
// PR, so the sweep spends one request on selection however many PRs it covers.
const rows = pulls.filter(
  (pull) => pull.isDraft === false && (pull.author?.__typename ?? "") !== "Bot",
);

/**
 * @param {string} script
 * @param {Record<string, string>} env
 */
function runBash(script, env) {
  return (
    spawnSync("bash", [script], {
      stdio: "inherit",
      env: { ...process.env, ...env },
    }).status === 0
  );
}

let status = 0;
for (const row of rows) {
  const pr = String(row.number);
  const headSha = row.headRefOid ?? "";
  process.stdout.write(`::group::PR #${pr}\n`);
  // One PR that fails to evaluate must not abort the sweep of the rest. Record it and keep
  // going, but exit non-zero at the end so a real API or token fault is surfaced: the approval
  // script exits 0 for every normal "nothing to do" branch.
  if (!runBash(approve, { PR: pr })) {
    process.stderr.write(`sweep: PR #${pr} could not be evaluated\n`);
    status = 1;
  }
  // Re-posted even when the approval step above failed: the gate is a separate verdict, and a
  // PR whose hold could not be evaluated still deserves a current one. A head this listing could
  // not report is skipped loudly, because a status on the wrong sha is worse than none.
  if (!headSha) {
    process.stderr.write(
      `::warning::sweep-reviewer-holds: PR #${pr} reported no head sha; its review gate is not re-evaluated\n`,
    );
    status = 1;
  } else if (
    !runBash(gate, {
      PR: pr,
      REPORT_SHA: headSha,
      SEVERITY_CONFIG: severityConfig,
      UNREVIEWED_STATE: "failure",
    })
  ) {
    process.stderr.write(
      `sweep: PR #${pr} review gate could not be re-evaluated\n`,
    );
    status = 1;
  }
  // The accumulated read. Every readiness question lives in the dispatcher; this loop only
  // offers it the PR. A repo that names no reviewer workflow asks for none, which is how a
  // consumer keeps the one-read-per-PR behaviour.
  if (
    process.env.REVIEW_WORKFLOW &&
    !runBash(dispatcher, { PR: pr, SEVERITY_CONFIG: severityConfig })
  ) {
    process.stderr.write(
      `sweep: PR #${pr} accumulated review could not be evaluated\n`,
    );
    status = 1;
  }
  process.stdout.write("::endgroup::\n");
}
process.exit(status);
