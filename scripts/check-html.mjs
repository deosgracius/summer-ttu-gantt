// Syntax gate for the single-file app: extract every inline <script> from
// index.html and syntax-check it with the JS engine. Exits non-zero on any
// error so `npm test` (and CI) fail before a broken build can be pushed/deployed.
//
// This is the deploy safety net for a no-build static app — Cloudflare serves
// index.html verbatim, so a syntax slip would otherwise ship straight to prod.

import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";
import vm from "node:vm";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const html = readFileSync(join(root, "index.html"), "utf8");

// inline scripts only (skip <script src=...>)
const re = /<script(?![^>]*\bsrc=)[^>]*>([\s\S]*?)<\/script>/gi;
let m, i = 0, failed = 0;
while ((m = re.exec(html))) {
  i++;
  try {
    new vm.Script(m[1], { filename: `index.html#inline-${i}` });   // compile-only: catches syntax errors, runs nothing
  } catch (e) {
    failed++;
    console.error(`✗ inline <script> #${i} has a syntax error:\n  ${e.message}`);
  }
}

if (i === 0) { console.error("✗ no inline scripts found — did index.html move?"); process.exit(1); }
if (failed) { console.error(`\n${failed} of ${i} inline scripts failed the syntax check.`); process.exit(1); }
console.log(`✓ ${i} inline script(s) in index.html parsed cleanly.`);
