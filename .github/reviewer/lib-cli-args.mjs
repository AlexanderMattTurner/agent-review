/** CLI entry-point helper for the reviewer's scripts.
 *
 * A separate copy of the helper in `.claude/hooks/lib-hook-io.mjs`. That tree is
 * staged alone in places, so it must not import across its boundary.
 */

import { pathToFileURL } from "node:url";

/**
 * True when this module is the process entry point (run directly as a CLI, not
 * imported). Guards an undefined `process.argv[1]` (e.g. the REPL), where the
 * bare `import.meta.url === pathToFileURL(process.argv[1])` form throws.
 * @param {string} importMetaUrl  the caller's `import.meta.url`
 * @returns {boolean}
 */
export function isMain(importMetaUrl) {
  /* argv[1] is Node's own entry-point slot, never a user-supplied value. */
  return (
    Boolean(process.argv[1]) &&
    importMetaUrl === pathToFileURL(process.argv[1]).href
  );
}
