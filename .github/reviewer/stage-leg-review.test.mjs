// stage-leg-review.mjs, driven as the real script: it stages one read leg's review.json and
// cost.json under <out>/<leg>/, and it fails when either file is missing, so the upload that
// follows never carries half a leg.
import { test, after } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  mkdirSync,
  readFileSync,
  readdirSync,
  writeFileSync,
  existsSync,
} from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

import { scratchDir, removeScratchDirs } from "./lib/test-helpers.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const SCRIPT = [process.execPath, join(HERE, "stage-leg-review.mjs")];

after(removeScratchDirs);

/** @param {string[]} args */
function run(...args) {
  const [cmd, ...pre] = SCRIPT;
  return spawnSync(cmd, [...pre, ...args], { encoding: "utf8" });
}

function source({ withCost = true } = {}) {
  const src = scratchDir("stage-leg-src-");
  writeFileSync(join(src, "review.json"), '{"findings":[]}\n');
  if (withCost) writeFileSync(join(src, "cost.json"), '{"total_cost_usd":1}\n');
  writeFileSync(join(src, "diff.txt"), "not staged\n");
  return src;
}

test("stages review.json and cost.json under a directory named for the leg", () => {
  const src = source();
  const out = join(scratchDir("stage-leg-out-"), "leg-out");
  const proc = run("shard-a", src, out);
  assert.equal(proc.status, 0, proc.stderr);
  assert.deepEqual(readdirSync(out), ["shard-a"]);
  assert.deepEqual(readdirSync(join(out, "shard-a")).sort(), [
    "cost.json",
    "review.json",
  ]);
  assert.equal(
    readFileSync(join(out, "shard-a", "review.json"), "utf8"),
    '{"findings":[]}\n',
  );
  assert.equal(
    readFileSync(join(out, "shard-a", "cost.json"), "utf8"),
    '{"total_cost_usd":1}\n',
  );
});

test("a second leg lands beside the first", () => {
  const out = scratchDir("stage-leg-out-");
  assert.equal(run("shard-a", source(), out).status, 0);
  assert.equal(run("shard-b", source(), out).status, 0);
  assert.deepEqual(readdirSync(out).sort(), ["shard-a", "shard-b"]);
});

test("a missing cost.json fails the step", () => {
  const out = scratchDir("stage-leg-out-");
  const proc = run("whole", source({ withCost: false }), out);
  assert.notEqual(proc.status, 0);
  assert.equal(existsSync(join(out, "whole", "cost.json")), false);
});

test("a missing argument fails the step", () => {
  const out = scratchDir("stage-leg-out-");
  mkdirSync(out, { recursive: true });
  const proc = run("whole", source());
  assert.notEqual(proc.status, 0);
});
