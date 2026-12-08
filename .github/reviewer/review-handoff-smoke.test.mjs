// review-handoff-smoke.mjs, driven as the real script for each case its workflow runs. The workflow
// moves the staged legs through a real artifact upload and download; here a copy stands in for
// that hop, so the leg and fold ends and the verdict they reach are what this suite checks.
import { test, after } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, mkdirSync, readdirSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

import { scratchDir, removeScratchDirs } from "./lib/test-helpers.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = join(HERE, "..", "..");
const SCRIPT = [process.execPath, join(HERE, "review-handoff-smoke.mjs")];

after(removeScratchDirs);

/**
 * @param {string} runnerTemp
 * @param {...string} args
 */
function run(runnerTemp, ...args) {
  const [cmd, ...pre] = SCRIPT;
  return spawnSync(cmd, [...pre, ...args], {
    cwd: REPO_ROOT,
    encoding: "utf8",
    env: { ...process.env, RUNNER_TEMP: runnerTemp },
  });
}

/**
 * Run `leg` for each leg on its own runner, then `fold` on a fresh one, as the workflow does.
 * @param {string} kase
 * @param {string[]} legs
 */
function handoff(kase, legs) {
  const foldTemp = scratchDir("handoff-fold-");
  const downloaded = join(foldTemp, "read-legs");
  mkdirSync(downloaded);
  for (const leg of legs) {
    const legTemp = scratchDir("handoff-leg-");
    const proc = run(legTemp, "leg", leg);
    assert.equal(proc.status, 0, proc.stderr);
    assert.deepEqual(readdirSync(join(legTemp, "leg-out")), [leg]);
    cpSync(join(legTemp, "leg-out"), downloaded, { recursive: true });
  }
  return run(foldTemp, "fold", kase);
}

for (const [kase, legs, line] of [
  ["one", ["whole"], "case one: folded 1 finding(s), complete=true"],
  [
    "two",
    ["shard-a", "shard-b"],
    "case two: folded 2 finding(s), complete=true",
  ],
  ["partial", ["shard-a"], "case partial: folded 1 finding(s), complete=false"],
]) {
  test(`the ${kase} case folds to the result it expects`, () => {
    const proc = handoff(
      /** @type {string} */ (kase),
      /** @type {string[]} */ (legs),
    );
    assert.equal(proc.status, 0, proc.stderr);
    assert.equal(proc.stdout.trim().split("\n").at(-1), line);
  });
}

test("a fold that disagrees with its case fails", () => {
  const proc = handoff("two", ["shard-a"]);
  assert.equal(proc.status, 1);
  assert.match(
    proc.stderr,
    /case two: folded 1 finding\(s\), complete=false; want 2, complete=true/,
  );
});

test("an unknown case and an unknown mode exit 2", () => {
  const temp = scratchDir("handoff-bad-");
  assert.equal(run(temp, "fold", "three").status, 2);
  assert.equal(run(temp, "nope").status, 2);
});
