// A review job's last look before the paid model read: is the head this run was dispatched for
// still the PR's live head? Emits stale=true/false to GITHUB_OUTPUT.
//
// The owed-review re-check runs before the ~25s environment setup, so a push that lands inside
// that window still buys a whole-diff read of a superseded head. This check closes the window
// from the other side, as close to the model call as the job can ask. A moved head means GitHub
// fired a synchronize run for the new head, and that run, queued behind this job's per-PR
// concurrency group, owns the read. If it never arrives, the findings gate stays red on the new
// head, the same fail-closed and visible outcome the review job's concurrency comment accepts.
//
// Fails toward REVIEWING: an unanswerable query emits stale=false. Losing a read the PR still
// owes is worse than one duplicate.
//
// Env: GH_TOKEN, REPO, PR, EVENT_HEAD_SHA.
import { GitHub, requireEnv, retry, setOutputs } from "./lib-github.mjs";

const repo = requireEnv("REPO", "REPO (owner/name) required");
const pr = requireEnv("PR", "PR (number) required");
const eventHeadSha = requireEnv("EVENT_HEAD_SHA", "EVENT_HEAD_SHA required");

// GraphQL, not REST `repos/.../pulls/N`: GraphQL points are budgeted apart from the REST
// requests every gate on a push already spends. Same answer, a bucket that is not the exhausted
// one. The operation name is the one `gh pr view` sends, which this read replaced.
const QUERY = `query PullRequestByNumber($owner: String!, $repo: String!, $pr_number: Int!) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $pr_number) { headRefOid }
  }
}`;

/**
 * @param {string} stale
 * @param {string} reason
 */
function emit(stale, reason) {
  setOutputs({ stale });
  process.stdout.write(`head-check: stale=${stale} (${reason})\n`);
}

const [owner, name] = repo.split("/");
let live;
try {
  const data = await retry(`graphql PullRequestByNumber ${repo}#${pr}`, () =>
    new GitHub().graphql(QUERY, { owner, repo: name, pr_number: Number(pr) }),
  );
  live = data?.repository?.pullRequest?.headRefOid ?? "";
} catch (err) {
  emit(
    "false",
    `could not read ${repo}#${pr}'s live head (exhausted the retry ladder: ${/** @type {Error} */ (err).message}) — reviewing rather than risking a read the PR still owes`,
  );
  process.exit(0);
}
if (!live) {
  emit(
    "false",
    "the live-head read succeeded but returned nothing — reviewing rather than risking a read the PR still owes",
  );
} else if (live !== eventHeadSha) {
  emit(
    "true",
    `the head moved (${eventHeadSha} -> ${live}) — the synchronize run queued behind this group reviews the live head`,
  );
} else {
  emit("false", `${eventHeadSha} is still the live head`);
}
