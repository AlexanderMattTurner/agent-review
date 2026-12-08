// The reviewer's reads of a pull request, in ONE place: its reviews, its review threads, the
// markers both carry, and the folds that answer "what has the automated reviewer read and what
// still holds the merge?". Every script that asks goes through this module, so no caller can
// ship a `reviews(first: 100)` with no cursor, which returns the OLDEST 100 reviews and reports
// a stale state as the live one, nor a fold that picks by array order instead of submittedAt.
//
// PROBLEM CLASS — two steps that answer one review question two ways. The trigger, the owed-read
// re-check, the merge gate, the delta dispatcher, the poster, the input step and the hold-clear
// approver all read the same reviews and threads, so each question has one function here.
//
// The markers come from lib/shared-names.json, the table post-pr-review.mjs writes them from.

import { existsSync, readFileSync } from "node:fs";

import { retry } from "./lib-github.mjs";

/** @typedef {import("./lib-github.mjs").GitHub} GitHub */
/**
 * One review by the reviewer, as the read returns it.
 * @typedef {{state: string, body: string, submittedAt: string, reviewId: string, reviewedSha: string}} Review
 */
/**
 * What one review says it read. `submittedAt` is the review's own time.
 * @typedef {{head: string, base: string, reviewer: string, read: string, scope: string, submittedAt: string}} Coverage
 */

/**
 * Print `message` to stderr and exit 1: a refusal of the caller's configuration.
 * @param {string} message
 * @returns {never}
 */
export function refuse(message) {
  process.stderr.write(`${message}\n`);
  process.exit(1);
}

const NAMES = JSON.parse(
  readFileSync(new URL("./lib/shared-names.json", import.meta.url), "utf8"),
);

/**
 * One value from `.review_markers`. A missing or empty one throws: an empty marker is a
 * substring of every body, so it would match all of them.
 * @param {string} key
 * @returns {string}
 */
function marker(key) {
  const value = NAMES.review_markers?.[key];
  if (typeof value !== "string" || value === "") {
    throw new Error(`lib/shared-names.json has no review_markers.${key}`);
  }
  return value;
}

export const WHOLE_DIFF_READ_MARKER = marker("whole_diff_read");
export const DEGRADED_REVIEW_MARKER = marker("degraded_review");
export const INCOMPLETE_READ_MARKER = marker("incomplete_read");
export const UNPOSTED_FINDINGS_MARKER = marker("unposted_findings");
export const READ_WITHHELD_MARKER = marker("read_withheld");
export const HOLD_THREAD_MARKER = marker("hold_thread");
export const AUTO_APPROVAL_MARKER = marker("automated_approval");
export const COVERAGE_MARKER_PREFIX = marker("coverage_prefix");
export const DELTA_READ_FINDING_MARKER = marker("delta_read_finding");
const SEVERITY_MARKER_FORMAT = marker("severity_marker");

/**
 * The marker line a finding of `severity` carries.
 * @param {string} severity
 */
export function severityMarker(severity) {
  return SEVERITY_MARKER_FORMAT.replaceAll("%s", severity);
}

/**
 * A login in the one spelling REST and GraphQL agree on. REST returns an app bot's login with a
 * `[bot]` suffix and GraphQL without it, and a GitHub login is unique case-insensitively. A null
 * login (a deleted account) becomes "", which never equals a real one.
 * @param {string | null | undefined} login
 */
export function bareLogin(login) {
  return (login ?? "").toLowerCase().replace(/\[bot\]$/, "");
}

/**
 * The owner and name of an `owner/name` string.
 * @param {string} repo
 */
export function splitRepo(repo) {
  const slash = repo.indexOf("/");
  return { owner: repo.slice(0, slash), name: repo.slice(slash + 1) };
}

// ---------------------------------------------------------------------------------------------
// Reviews
// ---------------------------------------------------------------------------------------------

const REVIEWS_QUERY = `query PullRequestReviews($owner: String!, $name: String!, $pr: Int!, $endCursor: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $pr) {
      reviews(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes { author { login } state body submittedAt fullDatabaseId commit { oid } }
      }
    }
  }
}`;

/**
 * Every REAL review by `login`, oldest page first. A body-less review is dropped: GitHub
 * synthesizes one around each standalone review-comment POST, and counting it would spend a
 * read and satisfy the gate's reviewed-at-all clause vacuously. `reviewId` is fullDatabaseId as
 * a string, because a review's database id exceeds the Int32 that `databaseId` is typed as.
 * Throws once the retry ladder is exhausted.
 * @param {GitHub} gh
 * @param {string} repo  owner/name
 * @param {number | string} pr
 * @param {string} login  the reviewer, in either API's spelling
 * @returns {Promise<Review[]>}
 */
export async function readReviews(gh, repo, pr, login) {
  const nodes = await retry(`the reviews of ${repo}#${pr}`, () =>
    gh.graphqlNodes(REVIEWS_QUERY, { ...splitRepo(repo), pr: Number(pr) }, [
      "repository",
      "pullRequest",
      "reviews",
    ]),
  );
  const reviewer = bareLogin(login);
  return nodes
    .filter(
      (n) => bareLogin(n.author?.login) === reviewer && (n.body ?? "") !== "",
    )
    .map((n) => ({
      state: n.state,
      body: n.body,
      submittedAt: n.submittedAt ?? "",
      reviewId: String(n.fullDatabaseId ?? ""),
      reviewedSha: n.commit?.oid ?? "",
    }));
}

/**
 * The newest of `items` by `at(item)`. Among equal times the later item wins, as a stable sort
 * followed by `last` picks it. Null for an empty list.
 * @template T
 * @param {T[]} items
 * @param {(item: T) => string} at
 * @returns {T | null}
 */
function newest(items, at) {
  /** @type {T | null} */
  let best = null;
  for (const item of items) {
    if (best === null || at(item) >= at(best)) best = item;
  }
  return best;
}

/**
 * The newest review, or null.
 * @param {Review[]} reviews
 */
export function latestReview(reviews) {
  return newest(reviews, (r) => r.submittedAt);
}

// COVERAGE STAMP — what a review READ, on the body of every review a read posts:
//
//   <!-- review-coverage head=<sha> base=<sha> reviewer=<sha> read=first|delta scope=whole|since:<sha> -->
//
// `head` is the commit the diff was fetched at, `base` the merge target, `reviewer` the reviewer
// commit that read it, `read` which budget paid, and `scope` whether the read saw the whole diff
// or only the pushes after <sha>.

// The scope of a stamp posted by a read that was ABANDONED: the give-up notice in
// dispatch-delta-review.mjs. It keeps the head an EARLIER review covered, because nothing read the
// new one, so it is never the newest coverage. Taking it would move `submittedAt` past the
// failures that caused it and re-arm the bound that posted it.
export const ABANDONED_COVERAGE_SCOPE = "failed";

/**
 * The stamp line.
 * @param {string} head
 * @param {string} base
 * @param {string} reviewer
 * @param {string} read
 * @param {string} scope
 */
export function coverageStamp(head, base, reviewer, read, scope) {
  return `${COVERAGE_MARKER_PREFIX}head=${head} base=${base} reviewer=${reviewer} read=${read} scope=${scope} -->`;
}

/**
 * The stamp for the coverage record the input step wrote.
 * @param {string} file  coverage.json
 */
export function coverageStampOf(file) {
  const c = JSON.parse(readFileSync(file, "utf8"));
  return coverageStamp(
    c.head ?? "",
    c.base ?? "",
    c.reviewer ?? "",
    c.read ?? "first",
    c.scope ?? "whole",
  );
}

const STAMP = new RegExp(
  `${COVERAGE_MARKER_PREFIX.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}head=(?<head>[0-9a-f]+) base=(?<base>[0-9a-f]*) reviewer=(?<reviewer>[0-9a-f]*) read=(?<read>[a-z]+) scope=(?<scope>[^ ]+) -->`,
  "g",
);

/**
 * The stamp a body carries, or null. INVARIANT — the LAST stamp is the one read. The poster
 * appends the trusted stamp after every model-written string, so a stamp the model echoed from
 * the untrusted diff can only come earlier. Taking the first match would let it win.
 * @param {string} body
 * @returns {{head: string, base: string, reviewer: string, read: string, scope: string} | null}
 */
export function stampOf(body) {
  const matches = [...(body ?? "").matchAll(STAMP)];
  const last = matches.at(-1)?.groups;
  if (!last) return null;
  return {
    head: last.head,
    base: last.base,
    reviewer: last.reviewer,
    read: last.read,
    scope: last.scope,
  };
}

/**
 * The NEWEST review's coverage, or null when no review is a read. A review posted before the
 * reviewer stamped coverage falls back on the read marker: it read the whole diff at the commit
 * GitHub recorded it against. A review with neither is not a read, so a stand-in approval never
 * reports a covered head.
 * @param {Review[]} reviews
 * @returns {Coverage | null}
 */
export function coverageOf(reviews) {
  /** @type {Coverage[]} */
  const covered = [];
  for (const r of reviews) {
    const stamp = stampOf(r.body);
    if (stamp) {
      if (stamp.scope !== ABANDONED_COVERAGE_SCOPE) {
        covered.push({ ...stamp, submittedAt: r.submittedAt });
      }
    } else if (
      r.body.includes(WHOLE_DIFF_READ_MARKER) &&
      r.reviewedSha !== ""
    ) {
      covered.push({
        head: r.reviewedSha,
        base: "",
        reviewer: "",
        read: "first",
        scope: "whole",
        submittedAt: r.submittedAt,
      });
    }
  }
  return newest(covered, (c) => c.submittedAt);
}

/**
 * The reads that fell short and that no later complete read made up for, or null.
 *
 * PROBLEM CLASS — a pull request merging with code the reviewer never read, or with findings
 * that hold nothing because GitHub refused to post them as threads. The summary review of such a
 * read carries INCOMPLETE_READ_MARKER, UNPOSTED_FINDINGS_MARKER or READ_WITHHELD_MARKER.
 *
 * A later read CLEARS a shortfall only when it carries the read marker, no shortfall marker, and
 * either a whole-diff scope or a shortfall with no stamp. An unstamped shortfall advanced no
 * coverage, so the next read starts at the older covered head and reads what it missed. A stamped
 * one did advance it, so only a whole read sees those findings again.
 * @param {Review[]} reviews
 * @returns {{kinds: string[], since: string, latest: string} | null}
 */
export function reviewShortfalls(reviews) {
  const rows = reviews.map((r) => {
    const stamp = stampOf(r.body);
    return {
      at: r.submittedAt,
      stamped: stamp !== null,
      scope: stamp?.scope || "whole",
      read: r.body.includes(WHOLE_DIFF_READ_MARKER),
      kinds: [
        ...(r.body.includes(INCOMPLETE_READ_MARKER) ? ["incomplete"] : []),
        ...(r.body.includes(UNPOSTED_FINDINGS_MARKER) ? ["unposted"] : []),
        ...(r.body.includes(READ_WITHHELD_MARKER) ? ["withheld"] : []),
      ],
    };
  });
  const clean = rows.filter(
    (r) =>
      r.read && r.kinds.length === 0 && r.scope !== ABANDONED_COVERAGE_SCOPE,
  );
  const short = rows.filter(
    (s) =>
      s.kinds.length > 0 &&
      !clean.some((c) => c.at > s.at && (c.scope === "whole" || !s.stamped)),
  );
  if (short.length === 0) return null;
  const times = short.map((s) => s.at).sort();
  return {
    kinds: [...new Set(short.flatMap((s) => s.kinds))].sort(),
    since: times[0],
    latest: times.at(-1) ?? "",
  };
}

/**
 * How many ACCUMULATED reads the PR has spent, the budget `max-delta-reviews-per-pr` bounds.
 * @param {Review[]} reviews
 */
export function deltaReviewsCount(reviews) {
  return reviews.filter((r) => stampOf(r.body)?.read === "delta").length;
}

/**
 * True when a give-up notice abandoned the accumulated read. Abandonment is TERMINAL, whatever
 * the budget: counted as one spent read, a budget above 1 would leave the gate waiting for a read
 * the dispatcher already refused to ask for.
 * @param {Review[]} reviews
 */
export function deltaReadAbandoned(reviews) {
  return reviews.some((r) => {
    const stamp = stampOf(r.body);
    return stamp?.read === "delta" && stamp.scope === ABANDONED_COVERAGE_SCOPE;
  });
}

/**
 * True when some review READ `sha`: by its stamp, or, for a review older than the stamp, by the
 * read marker and the commit GitHub recorded. A give-up notice read nothing.
 * @param {Review[]} reviews
 * @param {string} sha
 */
export function reviewsCoverHead(reviews, sha) {
  return reviews.some((r) => {
    const stamp = stampOf(r.body);
    if (stamp)
      return stamp.head === sha && stamp.scope !== ABANDONED_COVERAGE_SCOPE;
    return r.body.includes(WHOLE_DIFF_READ_MARKER) && r.reviewedSha === sha;
  });
}

/**
 * True when a review was submitted after `at`. Both are GitHub's RFC3339 UTC form, so string
 * order is time order.
 * @param {Review[]} reviews
 * @param {string} at
 */
export function reviewsSince(reviews, at) {
  return reviews.some((r) => r.submittedAt > at);
}

/**
 * The reviews that SPEND the first-read budget.
 *
 * The filter SELECTS IN rather than excluding known non-reads. A consumer posts reviews under
 * this same bot identity that no reviewer run produced (an approval once a hold clears, a
 * stand-in approval on a skipped PR), and this module cannot enumerate them. Counted as reads,
 * they eat a budget the caller paid for.
 *
 * `readsMarkedFrom` is the caller's cutover: when it started running a reviewer that stamps
 * these markers. An older review counts as a read, or the pin bump buys every open PR a second
 * whole read. The stand-in approval never counts, and an ACCUMULATED read spends the other
 * budget, so it never counts here either.
 * @param {Review[]} reviews
 * @param {string} readsMarkedFrom  "" for no cutover
 */
export function realReviewerReviews(reviews, readsMarkedFrom) {
  return reviews.filter(
    (r) =>
      stampOf(r.body)?.read !== "delta" &&
      (r.body.includes(WHOLE_DIFF_READ_MARKER) ||
        (readsMarkedFrom !== "" &&
          !r.body.includes(AUTO_APPROVAL_MARKER) &&
          r.submittedAt < readsMarkedFrom)),
  );
}

// ---------------------------------------------------------------------------------------------
// Budgets. A budget refuses every spelling that is not a plain whole number from 0 to 999:
// review.yaml owns each number, and a value nobody can compare must not decide a paid read.
// ---------------------------------------------------------------------------------------------

const BUDGET = /^(?:0|[1-9]\d{0,2})$/;

/**
 * MAX_REVIEWS_PER_PR from the environment, or refuse. Required, with no default.
 * @param {NodeJS.ProcessEnv} env
 */
export function requireReviewBudget(env) {
  const value = env.MAX_REVIEWS_PER_PR;
  if (!value) {
    refuse(
      "MAX_REVIEWS_PER_PR: MAX_REVIEWS_PER_PR required — review.yaml passes its max-reviews-per-pr input",
    );
  }
  if (!BUDGET.test(value)) {
    refuse(
      `max-reviews-per-pr must be a whole number from 0 to 999 with no leading zero, not '${value}'`,
    );
  }
  return Number(value);
}

/**
 * The accumulated-read budget: MAX_DELTA_REVIEWS_PER_PR when set, else `max_delta_reviews_per_pr`
 * in SEVERITY_CONFIG, else null, which means no accumulated read runs here.
 *
 * PROBLEM CLASS — the merge-queue leg and the pull-request leg of the gate disagreeing about this
 * budget. A queue leg above the pull-request leg lets a PR enter the queue green and then reds its
 * merge group, so both legs read the consumer's severity SSOT here.
 * @param {NodeJS.ProcessEnv} env
 * @returns {number | null}
 */
export function resolveDeltaReviewBudget(env) {
  let value = env.MAX_DELTA_REVIEWS_PER_PR || "";
  const config = env.SEVERITY_CONFIG;
  if (value === "" && config && existsSync(config)) {
    const named = JSON.parse(
      readFileSync(config, "utf8"),
    ).max_delta_reviews_per_pr;
    value =
      named === null || named === undefined || named === false
        ? ""
        : String(named);
  }
  if (value === "") return null;
  if (!BUDGET.test(value)) {
    refuse(
      `max-delta-reviews-per-pr must be a whole number from 0 to 999 with no leading zero, not '${value}'`,
    );
  }
  return Number(value);
}

/**
 * The accumulated-read budget, or refuse.
 * @param {NodeJS.ProcessEnv} env
 */
export function requireDeltaReviewBudget(env) {
  const budget = resolveDeltaReviewBudget(env);
  if (budget === null) {
    refuse(
      "MAX_DELTA_REVIEWS_PER_PR: MAX_DELTA_REVIEWS_PER_PR required — review.yaml passes its max-delta-reviews-per-pr input, or the severity config names max_delta_reviews_per_pr",
    );
  }
  return budget;
}

/**
 * READS_MARKED_FROM, or refuse. The cutover is compared as a STRING, which orders RFC3339 only in
 * UTC with no fraction. A malformed value fails silently in both directions: `yesterday` sorts
 * above every timestamp and `26-09-10` below.
 * @param {NodeJS.ProcessEnv} env
 */
export function requireReadsMarkedFrom(env) {
  const value = env.READS_MARKED_FROM || "";
  if (value !== "" && !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/.test(value)) {
    refuse(
      `reads-marked-from must be an RFC3339 UTC timestamp like 2026-09-10T00:00:00Z, not '${value}'`,
    );
  }
  return value;
}

/**
 * One REST read of the PR's author: GitHub's `author_association`, whether it is trusted
 * (OWNER, MEMBER or COLLABORATOR), and the PR's labels. Throws once the retry ladder is spent.
 *
 * PROBLEM CLASS — deciding in more than one place which author may spend the caller's
 * credentials. The input step caps an untrusted author's read legs, and the trigger ignores an
 * untrusted author's `[opus-review]` title. Both ask here.
 * @param {GitHub} gh
 * @param {string} repo
 * @param {number | string} pr
 */
export async function prAuthorFacts(gh, repo, pr) {
  const pull = await retry(`the pull request ${repo}#${pr}`, () =>
    gh.rest("GET", `repos/${repo}/pulls/${pr}`),
  );
  const association = pull.author_association ?? "";
  return {
    association,
    trusted: ["OWNER", "MEMBER", "COLLABORATOR"].includes(association),
    labels: (pull.labels ?? []).map(
      (/** @type {{name: string}} */ l) => l.name,
    ),
  };
}

// ---------------------------------------------------------------------------------------------
// Review threads
// ---------------------------------------------------------------------------------------------

// The node selection is the UNION of what the callers read, because one shared document is the
// point. `resolvedBy` keeps the reviewer from settling its own hold, and `comments.totalCount`
// tells a hold somebody answered from one resolved in silence. The root comment's
// `pullRequestReview.submittedAt` ties a thread to the review that opened it. `comments` is the
// one field whose per-page cost grows with its size, so it is a variable.
const THREADS_QUERY = `query PullRequestReviewThreads($owner: String!, $name: String!, $pr: Int!, $comments: Int!, $endCursor: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $pr) {
      reviewThreads(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes {
          id
          isResolved
          resolvedBy { login }
          path
          line
          comments(first: $comments) { totalCount nodes { author { login } body pullRequestReview { submittedAt } } }
        }
      }
    }
  }
}`;

/**
 * Every review thread of the PR, with its first `comments` comments. Throws once the retry ladder
 * is exhausted. A walk that stopped at page one would report a truncated set as the whole one,
 * and that set feeds the merge gate.
 * @param {GitHub} gh
 * @param {string} repo
 * @param {number | string} pr
 * @param {number} [comments]
 * @returns {Promise<any[]>}
 */
export async function readThreads(gh, repo, pr, comments = 1) {
  return retry(`the review threads of ${repo}#${pr}`, () =>
    gh.graphqlNodes(
      THREADS_QUERY,
      { ...splitRepo(repo), pr: Number(pr), comments },
      ["repository", "pullRequest", "reviewThreads"],
    ),
  );
}

/** @param {any} thread */
const rootOf = (thread) => thread.comments?.nodes?.[0] ?? {};

/**
 * True when the reviewer opened the thread.
 * @param {any} thread
 * @param {string} login
 */
export function rootIsReviewer(thread, login) {
  return bareLogin(rootOf(thread).author?.login) === bareLogin(login);
}

/**
 * PROBLEM CLASS — a hold thread cleared with no record of who read the unread diff. A finding
 * thread is settled by its fix, so any resolution clears it. A hold thread stands in for a read,
 * so it clears only once somebody answers it in writing. The merge gate and the hold-clear
 * approver both ask "does this thread still hold?" here.
 *
 * SETTLED: resolved, with a reply after the root comment, and not resolved by the reviewer.
 * INVARIANT — a silent resolve settles nothing. GraphQL types `resolvedBy` as a User, so a bot's
 * resolve reads as nobody and counts. An empty reviewer login settles nothing.
 * @param {any} thread
 * @param {string} login
 */
export function threadSettled(thread, login) {
  const reviewer = bareLogin(login);
  return (
    thread.isResolved === true &&
    (thread.comments?.totalCount ?? 0) > 1 &&
    reviewer !== "" &&
    bareLogin(thread.resolvedBy?.login) !== reviewer
  );
}

/**
 * CLEARED: resolved, and, when the root carries a hold marker, also settled.
 * @param {any} thread
 * @param {string} login
 */
export function threadCleared(thread, login) {
  const body = rootOf(thread).body ?? "";
  const hold =
    body.includes(HOLD_THREAD_MARKER) || body.includes(DEGRADED_REVIEW_MARKER);
  return thread.isResolved === true && (!hold || threadSettled(thread, login));
}

/**
 * Which severities HOLD a merge, as a predicate over a thread's root body. Each gates two ways:
 * its marker on a line of its own (a whole-line match, so a body that merely QUOTES a marker does
 * not gate), or a body that starts with its icon, the fallback from before the marker.
 *
 * A list with no severities is refused: the predicate would be false for every thread, so the
 * gate would green over every finding.
 * @param {string} configPath
 * @param {"gating" | "delta_gating"} list
 * @returns {(body: string) => boolean}
 */
export function gatingSeverityPredicate(configPath, list) {
  const config = JSON.parse(readFileSync(configPath, "utf8"));
  const where = list === "gating" ? ".gating" : "(.delta_gating // .gating)";
  const severities =
    (list === "delta_gating"
      ? (config.delta_gating ?? config.gating)
      : config.gating) ?? [];
  /** @type {Array<{marker: string, icon: string}>} */
  const rules = [];
  for (const severity of severities) {
    const icon = config.icons?.[severity];
    if (icon === undefined || icon === null) {
      throw new Error(
        `no icon for gating severity ${severity} in ${configPath}`,
      );
    }
    if (severity && icon)
      rules.push({ marker: severityMarker(severity), icon });
  }
  if (rules.length === 0) {
    refuse(
      `no gating severities at ${where} in ${configPath} — refusing to answer a question that can never gate`,
    );
  }
  return (body) => {
    const lines = body.split("\n");
    return rules.some(
      (r) => lines.includes(r.marker) || body.startsWith(r.icon),
    );
  };
}

/**
 * The reviewer's threads that still hold a gating finding, as [{path, line}]. The merge gate reds
 * on a non-empty answer and the delta dispatcher declines on one, so both read the same threads
 * through the same predicate. A finding of the accumulated read (it carries
 * DELTA_READ_FINDING_MARKER on a line of its own) gates by `delta_gating`.
 * @param {GitHub} gh
 * @param {string} repo
 * @param {number | string} pr
 * @param {string} configPath
 * @param {string} login
 */
export async function unresolvedGatingFindings(
  gh,
  repo,
  pr,
  configPath,
  login,
) {
  const gates = gatingSeverityPredicate(configPath, "gating");
  const deltaGates = gatingSeverityPredicate(configPath, "delta_gating");
  const threads = await readThreads(gh, repo, pr);
  return threads
    .filter((t) => !threadCleared(t, login) && rootIsReviewer(t, login))
    .filter((t) => {
      const body = rootOf(t).body ?? "";
      const delta = body.split("\n").includes(DELTA_READ_FINDING_MARKER);
      return delta ? deltaGates(body) : gates(body);
    })
    .map((t) => ({ path: t.path ?? null, line: t.line ?? null }));
}

/**
 * Open ONE file-level hold thread for a read that fell short. The gate holds on the summary
 * review's shortfall marker, never on this thread, so the thread carries no severity: a failed
 * raise leaves the merge held. It anchors to the PR's first changed file with subject_type=file,
 * because the concern is PR-wide and the reader needs only a RESOLVABLE thread.
 * @param {GitHub} gh
 * @param {{repo: string, pr: number | string, headSha: string}} target
 * @param {string} prose
 */
export async function raiseShortfallHold(gh, { repo, pr, headSha }, prose) {
  const files = await retry(`the first changed file of ${repo}#${pr}`, () =>
    gh.rest("GET", `repos/${repo}/pulls/${pr}/files?per_page=1`),
  );
  const path = files[0]?.filename;
  if (!path)
    throw new Error(
      `${repo}#${pr} lists no changed file to anchor the hold thread to`,
    );
  const body = `${prose}\n<sub>PR-wide hold: anchored to this file only to open a resolvable thread.</sub>\n\n${HOLD_THREAD_MARKER}\n`;
  await retry(`the hold thread on ${repo}#${pr}`, () =>
    gh.rest("POST", `repos/${repo}/pulls/${pr}/comments`, {
      commit_id: headSha,
      path,
      subject_type: "file",
      body,
    }),
  );
  process.stderr.write(
    `raised the reviewer's hold thread on ${path} (head ${headSha})\n`,
  );
}

/**
 * True when somebody answered and resolved the shortfall's hold threads. INVARIANT — the override
 * needs one hold thread raised at or after `latest`, the newest shortfall review, which its own
 * thread follows, and every hold thread raised from `since` on must be cleared. So a newer
 * shortfall whose raise failed holds until a complete read, and an old resolution vouches for
 * nothing newer.
 * @param {GitHub} gh
 * @param {string} repo
 * @param {number | string} pr
 * @param {string} since
 * @param {string} latest
 * @param {string} login
 */
export async function shortfallHoldOverridden(
  gh,
  repo,
  pr,
  since,
  latest,
  login,
) {
  const holds = (await readThreads(gh, repo, pr))
    .filter((t) => rootIsReviewer(t, login))
    .filter((t) => (rootOf(t).body ?? "").includes(HOLD_THREAD_MARKER))
    .map((t) => ({
      at: rootOf(t).pullRequestReview?.submittedAt ?? "",
      holds: !threadCleared(t, login),
    }))
    .filter((h) => h.at >= since);
  if (holds.length === 0) return false;
  const newestHold =
    holds
      .map((h) => h.at)
      .sort()
      .at(-1) ?? "";
  return newestHold >= latest && holds.every((h) => !h.holds);
}

// ---------------------------------------------------------------------------------------------
// The skip set
// ---------------------------------------------------------------------------------------------

/**
 * The pull requests the CONSUMER'S reviewer skips, read from its environment. Validated here, so
 * a malformed value fails with the variable's name rather than reshaping the predicate.
 *
 * PROBLEM CLASS — a merge gate that waits for a review nothing will ever post. THE SET IS EMPTY
 * BY DEFAULT: a waiver is a claim about the consumer's reviewer, not a judgement that the PRs are
 * safe, and the title arm keys on text the PR author writes. A draft is never in the set.
 * @param {NodeJS.ProcessEnv} env  REVIEW_SKIP_TYPES (a JSON array of Conventional-Commit types),
 *   REVIEW_SKIP_BOT_AUTHORS (true or false), REVIEW_LABEL (takes a PR back out of the set)
 */
export function reviewSkipConfig(env) {
  const raw = env.REVIEW_SKIP_TYPES || "[]";
  /** @type {unknown} */
  let types;
  try {
    types = JSON.parse(raw);
  } catch {
    types = null;
  }
  if (!Array.isArray(types) || !types.every((t) => typeof t === "string")) {
    refuse(`REVIEW_SKIP_TYPES must be a JSON array of strings, got: ${raw}`);
  }
  const bots = env.REVIEW_SKIP_BOT_AUTHORS || "false";
  if (bots !== "true" && bots !== "false") {
    refuse(`REVIEW_SKIP_BOT_AUTHORS must be true or false, got: ${bots}`);
  }
  return {
    types: /** @type {string[]} */ (types),
    skipBots: bots === "true",
    label: env.REVIEW_LABEL || "needs-auto-review",
  };
}

/**
 * True when the consumer's reviewer owes this PR no review. Reads the PR itself rather than a
 * webhook payload, so a later event gets the same answer as the first. An empty set answers
 * false with no API call. A type matches with a `(scope)` and a `!` breaking marker too.
 * @param {GitHub} gh
 * @param {string} repo
 * @param {number | string} pr
 * @param {ReturnType<typeof reviewSkipConfig>} skip
 */
export async function prReviewIsSkipped(gh, repo, pr, skip) {
  if (!skip.skipBots && skip.types.length === 0) return false;
  const pull = await retry(`the pull request ${repo}#${pr}`, () =>
    gh.rest("GET", `repos/${repo}/pulls/${pr}`),
  );
  const title = (pull.title ?? "").toLowerCase();
  if (
    (pull.labels ?? []).some(
      (/** @type {{name: string}} */ l) => l.name === skip.label,
    )
  ) {
    return false;
  }
  if (pull.user?.type === "Bot" && skip.skipBots) return true;
  return skip.types.some((t) => new RegExp(`^${t}(\\(.*\\))?!?:`).test(title));
}
