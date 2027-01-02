// PROBLEM CLASS — a reviewer test suite that needs a throwaway directory or a
// REAL git repository rather than a hand-written idea of what git prints.

import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const scratchDirs = [];

/**
 * Run git in `repo` and return its stdout.
 * @param {string} repo
 * @param {...string} args
 */
export function git(repo, ...args) {
  return execFileSync("git", args, { cwd: repo, encoding: "utf8" });
}

/**
 * A throwaway directory, removed by removeScratchDirs.
 * @param {string} prefix names the suite in a leaked directory
 */
export function scratchDir(prefix) {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  scratchDirs.push(dir);
  return dir;
}

/**
 * A throwaway git repo, without signing or hooks, so it commits on any machine.
 * @param {string} prefix
 */
export function scratchRepo(prefix) {
  const repo = scratchDir(prefix);
  git(repo, "init", "-q", "-b", "main");
  for (const [key, value] of [
    ["commit.gpgsign", "false"],
    ["tag.gpgsign", "false"],
    ["user.name", "t"],
    ["user.email", "t@t"],
    ["core.hooksPath", "/dev/null"],
  ])
    git(repo, "config", "--local", key, value);
  return repo;
}

/**
 * Commit everything in `repo` and return the new sha.
 * @param {string} repo
 * @param {string} message
 */
export function commit(repo, message) {
  git(repo, "add", "-A");
  git(repo, "commit", "-q", "-m", message);
  return git(repo, "rev-parse", "HEAD").trim();
}

/** Call from `after`. */
export function removeScratchDirs() {
  for (const dir of scratchDirs) rmSync(dir, { recursive: true, force: true });
  scratchDirs.length = 0;
}
