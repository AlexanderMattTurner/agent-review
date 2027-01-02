// Turn the review agent's structured findings (review.json) into ONE GitHub PR review payload, with
// inline comments and a summary body, for `gh api` to POST.
//
// One comment on a line outside the diff makes the whole reviews API call 422, so this parses the
// diff to learn which positions are commentable. Sanitizing edits within lines and never adds or
// removes one, so the sanitized diff is a faithful anchor source.
//
// Prints `PAYLOAD` when it wrote a payload, or `SKIP` (exit 0) when the reviewer ran but produced
// nothing. A MISSING or unparsable review.json exits NON-ZERO, because the reviewer crashed.
import { readFileSync, writeFileSync } from "node:fs";
import { modelText } from "./lib-model-text.mjs";
import { readRunCost, formatDollars, plansLine } from "./lib-review-cost.mjs";

// INVARIANT — every model-authored string passes through modelText exactly once, before any
// trusted marker joins it.

const MARKERS = JSON.parse(
  readFileSync(new URL("./lib/shared-names.json", import.meta.url), "utf8"),
).review_markers;

const dir = process.env.PR_INPUT_DIR;
if (!dir) throw new Error("PR_INPUT_DIR required");
const commitId = process.env.HEAD_SHA || "";

const payloadPath = `${dir}/review-payload.json`;
const summaryPath = `${dir}/review-summary.txt`;

/** @param {string} msg @returns {never} */
function skip(msg) {
  process.stdout.write("SKIP\n");
  process.stderr.write(`::warning::${msg}\n`);
  process.exit(0);
}

/** @param {string} msg @returns {never} */
function fail(msg) {
  process.stderr.write(`::error::${msg}\n`);
  process.exit(1);
}

// EXECUTION_FILE is the cost.json that the read job made from its log.
function costFooter() {
  const { cost, model } = readRunCost();
  if (typeof cost !== "number" || !Number.isFinite(cost) || cost < 0) return "";
  const modelLabel = model ? ` (${model})` : "";
  const marker = `<!-- review-cost usd=${cost} -->`;
  const costLine = `<sub>📊 Review cost: **$${formatDollars(cost)}**${modelLabel}.</sub>`;
  return [marker, costLine, plansLine(cost)].filter(Boolean).join("\n");
}

let review;
try {
  review = JSON.parse(readFileSync(`${dir}/review.json`, "utf8"));
} catch (err) {
  fail(
    `the reviewer wrote no valid review.json (${/** @type {Error} */ (err).message}) — it likely crashed before producing its verdict`,
  );
}

const findings = Array.isArray(review.findings) ? review.findings : [];
const summary = (await modelText(review.summary)).trim();
// Optional Mermaid source; GitHub renders a `mermaid` fence in a review body as the diagram.
const diagram = (await modelText(review.diagram)).trim();

// The event carries no merge consequence: the status gate reads the inline threads. Nothing here
// acts on review.json's `verdict`.
const event = "COMMENT";

// The status gate reads this same file.
const SEVERITY_CONFIG = JSON.parse(
  readFileSync(
    new URL("../../config/review-severities.json", import.meta.url),
    "utf8",
  ),
);
const GATING_SEVERITIES = new Set(SEVERITY_CONFIG.gating);
/** @param {unknown} s */
const normSeverity = (s) =>
  typeof s === "string" ? s.trim().toLowerCase() : "";

// Commentable (path, line) positions per side. diffViewLines maps each 1-based line of diff.txt
// to the file coordinates of its content.
const rightOk = new Set();
const leftOk = new Set();
// The synthetic anchors for a gating finding that is not in the diff.
const firstRightByPath = new Map();
let firstRightOverall = null;
const firstLeftByPath = new Map();
let firstLeftOverall = null;
/** @type {({path: string, kind: string, newLine: number|null, oldLine: number|null}|undefined)[]} */
const diffViewLines = [];
let path = null;
let oldPath = null;
let oldLine = 0;
let newLine = 0;
// How many lines the current hunk still owes, from its own `@@` counts. A REMOVED line whose
// text starts with `-- ` reads as `--- foo`, so only these counts tell it from a file header.
let oldRemaining = 0;
let newRemaining = 0;
const inHunk = () => oldRemaining > 0 || newRemaining > 0;
const diffLines = readFileSync(`${dir}/diff.txt`, "utf8").split("\n");
for (let i = 0; i < diffLines.length; i++) {
  const raw = diffLines[i];
  // No content line starts with `d`, so this is always a header. It closes the hunk of a diff
  // that was truncated mid-hunk.
  if (raw.startsWith("diff --git ")) {
    oldRemaining = 0;
    newRemaining = 0;
    continue;
  }
  if (!inHunk() && raw.startsWith("--- ")) {
    const source = raw.slice(4);
    const m = source.match(/^a\/(?<path>.*)$/);
    oldPath = m ? m.groups.path : source;
    continue;
  }
  if (!inHunk() && raw.startsWith("+++ ")) {
    const target = raw.slice(4);
    const m = target.match(/^b\/(?<path>.*)$/);
    // A deleted file's new side is /dev/null, and its LEFT anchors live under its old path.
    path = m ? m.groups.path : target === "/dev/null" ? oldPath : target;
    continue;
  }
  if (!inHunk() && raw.startsWith("@@")) {
    const m = raw.match(
      /@@ -(?<old>\d+)(?:,(?<oldCount>\d+))? \+(?<new>\d+)(?:,(?<newCount>\d+))? @@/,
    );
    if (m) {
      oldLine = Number.parseInt(m.groups.old, 10);
      newLine = Number.parseInt(m.groups.new, 10);
      // An omitted count means 1.
      oldRemaining = Number.parseInt(m.groups.oldCount ?? "1", 10);
      newRemaining = Number.parseInt(m.groups.newCount ?? "1", 10);
    }
    continue;
  }
  if (path === null) continue;
  const kind = raw[0];
  if (kind === "+") {
    rightOk.add(`${path}\t${newLine}`);
    diffViewLines[i + 1] = { path, kind, newLine, oldLine: null };
    if (!firstRightByPath.has(path)) firstRightByPath.set(path, newLine);
    if (!firstRightOverall) firstRightOverall = { path, line: newLine };
    newLine += 1;
    newRemaining -= 1;
  } else if (kind === "-") {
    leftOk.add(`${path}\t${oldLine}`);
    diffViewLines[i + 1] = { path, kind, newLine: null, oldLine };
    if (!firstLeftByPath.has(path)) firstLeftByPath.set(path, oldLine);
    if (!firstLeftOverall) firstLeftOverall = { path, line: oldLine };
    oldLine += 1;
    oldRemaining -= 1;
  } else if (kind === " ") {
    rightOk.add(`${path}\t${newLine}`);
    leftOk.add(`${path}\t${oldLine}`);
    diffViewLines[i + 1] = { path, kind, newLine, oldLine };
    if (!firstRightByPath.has(path)) firstRightByPath.set(path, newLine);
    if (!firstRightOverall) firstRightOverall = { path, line: newLine };
    if (!firstLeftByPath.has(path)) firstLeftByPath.set(path, oldLine);
    if (!firstLeftOverall) firstLeftOverall = { path, line: oldLine };
    oldLine += 1;
    newLine += 1;
    oldRemaining -= 1;
    newRemaining -= 1;
  }
}

/**
 * Recover an anchor whose `line` is an index into diff.txt, which models often report instead of
 * a NEW-file number. The same-path test is the evidence. A suggestion is RIGHT-only, so it never
 * takes a '-' line.
 * @param {string} findingPath @param {number} viewLine @param {boolean} hasSuggestion
 * @returns {{line: number|null, side: string}|null}
 */
function remapDiffViewAnchor(findingPath, viewLine, hasSuggestion) {
  const m = diffViewLines[viewLine];
  if (!m || m.path !== findingPath) return null;
  if (m.kind === "-")
    return hasSuggestion ? null : { line: m.oldLine, side: "LEFT" };
  return { line: m.newLine, side: "RIGHT" };
}

const ICON = SEVERITY_CONFIG.icons;
/** @param {string} sev */
const icon = (sev) => ICON[sev] || "•";

// Only a severity the ICON map renders is stamped, so the status gate never learns one it cannot
// read. The delta marker makes the gate judge by `delta_gating`.
const DELTA_READ = process.env.REVIEW_READ === "delta";
/** @param {string} sev */
const severityMarker = (sev) =>
  ICON[sev]
    ? `\n\n${MARKERS.severity_marker.replace("%s", () => sev)}${DELTA_READ ? `\n${MARKERS.delta_read_finding}` : ""}`
    : "";

// The fence is longer than any run of backticks in the text, so the text cannot close it.
/** @param {string} info @param {string} text @returns {string} */
function fencedBlock(info, text) {
  const longest = Math.max(
    0,
    ...(text.match(/`+/g) || []).map((run) => run.length),
  );
  const fence = "`".repeat(Math.max(3, longest + 1));
  return `${fence}${info}\n${text}\n${fence}`;
}

/** @param {string} p @param {number|null} l */
const commentableRight = (p, l) => l !== null && rightOk.has(`${p}\t${l}`);

/**
 * The finding's own file first, then the diff's first changed line, RIGHT before LEFT. A
 * deletion-only diff has no RIGHT side.
 * @param {string|undefined} findingPath
 * @returns {{path: string, line: number, side: string}|null}
 */
function syntheticAnchor(findingPath) {
  if (findingPath) {
    if (firstRightByPath.has(findingPath))
      return {
        path: findingPath,
        line: firstRightByPath.get(findingPath),
        side: "RIGHT",
      };
    if (firstLeftByPath.has(findingPath))
      return {
        path: findingPath,
        line: firstLeftByPath.get(findingPath),
        side: "LEFT",
      };
  }
  if (firstRightOverall) return { ...firstRightOverall, side: "RIGHT" };
  if (firstLeftOverall) return { ...firstLeftOverall, side: "LEFT" };
  return null;
}

/** @typedef {{path: string, line: number, side: string, body: string,
 *            start_line?: number, start_side?: string}} ReviewComment */

/** @type {ReviewComment[]} */
const comments = [];
const spill = [];
for (const f of findings) {
  const detail = (
    await modelText([f.title, f.body].filter(Boolean).join(" — "))
  ).trim();
  // A detail-less finding is dropped and never gates: there is nothing to resolve.
  if (!detail) continue;
  const sev = normSeverity(f.severity);
  const line = Number.isInteger(f.line) ? f.line : null;
  const suggestion = await modelText(f.suggestion);
  const hasSuggestion = suggestion.length > 0;
  const side = hasSuggestion || f.side !== "LEFT" ? "RIGHT" : "LEFT";
  const ok = side === "LEFT" ? leftOk : rightOk;

  // start_line is remapped with its line, or the two would name a range that never existed.
  let anchorLine = line;
  let anchorSide = side;
  let start = Number.isInteger(f.start_line) ? f.start_line : null;
  if (f.path && line && !ok.has(`${f.path}\t${line}`)) {
    const remap = remapDiffViewAnchor(f.path, line, hasSuggestion);
    if (remap) {
      anchorLine = remap.line;
      anchorSide = remap.side;
      if (start) {
        const remapStart = remapDiffViewAnchor(f.path, start, false);
        start =
          remapStart && remapStart.side === "RIGHT" ? remapStart.line : null;
      }
    }
  }
  const anchorOk = anchorSide === "LEFT" ? leftOk : rightOk;

  if (f.path && anchorLine && anchorOk.has(`${f.path}\t${anchorLine}`)) {
    /** @type {ReviewComment} */
    const comment = {
      path: f.path,
      line: anchorLine,
      side: anchorSide,
      body: `${icon(sev)} ${detail}`,
    };
    // GitHub 422s the review unless the whole RIGHT-side range is in the diff.
    if (
      start &&
      start < anchorLine &&
      anchorSide === "RIGHT" &&
      commentableRight(f.path, start)
    ) {
      comment.start_line = start;
      comment.start_side = "RIGHT";
    }
    // A suggested change can only target the new file.
    if (hasSuggestion && anchorSide === "RIGHT")
      comment.body += `\n\n${fencedBlock("suggestion", suggestion)}`;
    comment.body += severityMarker(sev);
    comments.push(comment);
  } else {
    const where = f.path
      ? await modelText(`\`${f.path}${line ? `:${line}` : ""}\``)
      : "(general)";
    // The gate reads only threads, so a gating finding in the summary body would hold nothing. It
    // carries no suggestion here, because that would edit a line the finding is not about.
    const synthetic = GATING_SEVERITIES.has(sev) && syntheticAnchor(f.path);
    if (synthetic) {
      comments.push({
        path: synthetic.path,
        line: synthetic.line,
        side: synthetic.side,
        body: `${icon(sev)} ${detail}\n\n<sub>PR-wide finding at ${where}: it names no line in this diff, so it is anchored here to open a resolvable thread.</sub>${severityMarker(sev)}`,
      });
    } else {
      spill.push(`- ${icon(sev)} ${where}: ${detail}`);
    }
  }
}

const bodyParts = [];
if (summary) bodyParts.push(summary);
if (diagram) bodyParts.push(fencedBlock("mermaid", diagram));
if (spill.length > 0)
  bodyParts.push(`#### Additional notes\n${spill.join("\n")}`);
const body = bodyParts.join("\n\n").trim();

// The status gate does not count a skipped run as a review, so this PR stays red.
if (comments.length === 0 && !body)
  skip("reviewer produced no findings and no summary");

const footer = costFooter();
const postedBody =
  [body, footer].filter(Boolean).join("\n\n---\n") || "Automated review.";

/** @type {{event: string, body: string, comments: ReviewComment[], commit_id?: string}} */
const payload = {
  event,
  body: postedBody,
  comments,
};
if (commitId) payload.commit_id = commitId;

writeFileSync(payloadPath, JSON.stringify(payload));
writeFileSync(summaryPath, postedBody);
process.stdout.write("PAYLOAD\n");
process.stderr.write(
  `inline comments: ${comments.length}; spilled to summary: ${spill.length}\n`,
);
