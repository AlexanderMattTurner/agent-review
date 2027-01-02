// The one cleaning step for model-written text bound for a posted GitHub body.
//
// PROBLEM CLASS — model-written text forging a marker the reviewer reads back. A posted
// body carries hidden HTML-comment records beside text derived from an untrusted diff.
//
// INVARIANT — two steps, in this order:
//   1. Strip invisible characters and ANSI escapes. Visible bytes stay.
//   2. Defuse every `<!--`, so the text opens no HTML comment and forges no record.
// An invisible character inside `<!--` hides it from step 2 until step 1 removes it.
//
// CLI: `node lib-model-text.mjs < model.md > clean.md`
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
import { sanitize } from "agent-sanitizer";

/** @param {unknown} text @returns {Promise<string>} */
export async function modelText(text) {
  if (typeof text !== "string" || !text) return "";
  const { cleaned } = await sanitize(text, { html: false });
  return cleaned.replaceAll("<!--", "&lt;!--");
}

if (
  process.argv[1] &&
  import.meta.url === pathToFileURL(process.argv[1]).href
) {
  process.stdout.write(await modelText(readFileSync(0, "utf8")));
}
