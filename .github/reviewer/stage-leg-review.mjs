// Stage one read leg's review.json and cost.json under OUT_DIR/<leg>/ for upload.
//
// INVARIANT: the leg name rides INSIDE the artifact. download-artifact unpacks a lone pattern
// match flat but several into per-artifact directories, so the post job downloads with
// merge-multiple and finds each leg at <path>/<leg>/ only because this directory carries the name.
//
// Usage: node stage-leg-review.mjs <leg> <src-dir> <out-dir>
import { copyFileSync, mkdirSync } from "node:fs";
import { join } from "node:path";

const [leg, src, out] = process.argv.slice(2);
if (!leg || !src || !out) {
  process.stderr.write(
    "usage: stage-leg-review.mjs <leg> <src-dir> <out-dir>\n",
  );
  process.exit(1);
}
const dest = join(out, leg);
mkdirSync(dest, { recursive: true });
for (const name of ["review.json", "cost.json"]) {
  copyFileSync(join(src, name), join(dest, name));
}
