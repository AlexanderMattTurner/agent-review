// Cost accounting for the PR-review footnote.
import { readFileSync } from "node:fs";

/** @typedef {{cost?: number, model?: string}} RunCost */

/**
 * INVARIANT — a missing or unparsable log yields {}, so it never breaks posting.
 * @param {string} [executionFile] the action's log, or the cost.json distilled from it.
 * @returns {RunCost}
 */
export function readRunCost(executionFile) {
  const file =
    executionFile ||
    process.env.EXECUTION_FILE ||
    (process.env.RUNNER_TEMP
      ? `${process.env.RUNNER_TEMP}/claude-execution-output.json`
      : "");
  if (!file) return {};
  let parsed;
  try {
    parsed = JSON.parse(readFileSync(file, "utf8"));
  } catch {
    return {};
  }
  const events = Array.isArray(parsed) ? parsed : [parsed];
  let cost;
  let model;
  for (const ev of events) {
    if (ev && typeof ev === "object") {
      if (typeof ev.total_cost_usd === "number") cost = ev.total_cost_usd;
      if (model === undefined && typeof ev.model === "string") model = ev.model;
    }
  }
  return { cost, model };
}

/** Sub-cent costs keep four decimals; everything else two.
 * @param {number} cost @returns {string} */
export function formatDollars(cost) {
  return cost < 0.01 ? cost.toFixed(4) : cost.toFixed(2);
}

// PROBLEM CLASS — more than one reporter states the assumed Max 20x weekly allowance.
// Each reads it from config/claude-budget.json.
const BUDGET_CONFIG = new URL(
  "../../config/claude-budget.json",
  import.meta.url,
);

// MAX20X_WEEKLY_USD overrides the file. 0 when unset or invalid, so callers drop the line.
// A test passes its own `configUrl`.
export function weeklyBudget(configUrl = BUDGET_CONFIG) {
  const override = process.env.MAX20X_WEEKLY_USD;
  let raw;
  if (override) {
    raw = Number.parseFloat(override);
  } else {
    // Never throw: post-pr-review.mjs reaches this while posting, and a throw here
    // loses the whole review.
    try {
      raw = JSON.parse(readFileSync(configUrl, "utf8")).max20x_weekly_usd;
    } catch {
      return 0;
    }
  }
  return Number.isFinite(raw) && raw > 0 ? raw : 0;
}

/**
 * Roughly how many PRs fit in a weekly allowance at this cost. `Number.isFinite`
 * is not a type guard, so the later reads carry a cast.
 * @param {number|undefined} totalCost
 * @param {number} [weekly] in dollars.
 * @returns {string} "" when it cannot be estimated.
 */
export function plansLine(totalCost, weekly = weeklyBudget()) {
  if (
    !Number.isFinite(totalCost) ||
    /** @type {number} */ (totalCost) <= 0 ||
    !weekly
  )
    return "";
  const prs = Math.floor(weekly / /** @type {number} */ (totalCost));
  return `<sub>📉 ~${prs.toLocaleString("en-US")} PRs/week at this rate on a Max 20× plan.</sub>`;
}
