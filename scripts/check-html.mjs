// Syntax gate for the single-file app: extract every inline <script> from
// index.html and syntax-check it with the JS engine. Exits non-zero on any
// error so `npm test` (and CI) fail before a broken build can be pushed/deployed.
//
// This is the deploy safety net for a no-build static app — Cloudflare serves
// index.html verbatim, so a syntax slip would otherwise ship straight to prod.

import { readFileSync, existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";
import vm from "node:vm";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");

// Every served single-file app in the repo root. study.html is optional so the
// gate never breaks if it is absent.
const FILES = ["index.html", "study.html"];

let total = 0, failed = 0, checkedFiles = 0;
for (const file of FILES) {
  const path = join(root, file);
  if (!existsSync(path)) continue;
  checkedFiles++;
  const html = readFileSync(path, "utf8");
  // inline scripts only (skip <script src=...>)
  const re = /<script(?![^>]*\bsrc=)[^>]*>([\s\S]*?)<\/script>/gi;
  let m, i = 0;
  while ((m = re.exec(html))) {
    i++; total++;
    try {
      new vm.Script(m[1], { filename: `${file}#inline-${i}` });   // compile-only: catches syntax errors, runs nothing
    } catch (e) {
      failed++;
      console.error(`✗ ${file} inline <script> #${i} has a syntax error:\n  ${e.message}`);
    }
  }
  if (i === 0) { console.error(`✗ no inline scripts found in ${file} — did it move?`); process.exit(1); }
}

if (checkedFiles === 0) { console.error("✗ no app HTML files found — did index.html move?"); process.exit(1); }
if (failed) { console.error(`\n${failed} of ${total} inline scripts failed the syntax check.`); process.exit(1); }
console.log(`✓ ${total} inline script(s) across ${checkedFiles} file(s) parsed cleanly.`);
