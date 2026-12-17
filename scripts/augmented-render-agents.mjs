#!/usr/bin/env node
// Build-time renderer for agents/AGENTS.md: strips `<!-- desktop -->` markers
// for the desktop copy, or removes their content for the headless copy
// (superagent variant, and any variant run with DSH_DESKTOP_ENABLED=0).
//
//   node scripts/augmented-render-agents.mjs <src> <dst> --desktop|--headless
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";

const [src, dst, mode] = process.argv.slice(2);
if (!src || !dst || (mode !== "--desktop" && mode !== "--headless")) {
  console.error("usage: augmented-render-agents.mjs <src> <dst> --desktop|--headless");
  process.exit(2);
}

const raw = readFileSync(src, "utf8");
const openRe = /<!-- desktop -->/g;
const closeRe = /<!-- \/desktop -->/g;
const opens = (raw.match(openRe) || []).length;
const closes = (raw.match(closeRe) || []).length;
if (opens === 0 || opens !== closes) {
  console.error(`AGENTS GUARD: expected matching <!-- desktop --> / <!-- /desktop --> markers in ${src} (opens=${opens}, closes=${closes})`);
  process.exit(1);
}

// Verify strict non-nested pairing before transforming.
let depth = 0;
for (const m of raw.matchAll(/<!-- (\/?)desktop -->/g)) {
  depth += m[1] === "/" ? -1 : 1;
  if (depth < 0 || depth > 1) {
    console.error(`AGENTS GUARD: unbalanced or nested <!-- desktop --> markers in ${src}`);
    process.exit(1);
  }
}
if (depth !== 0) {
  console.error(`AGENTS GUARD: unclosed <!-- desktop --> marker in ${src}`);
  process.exit(1);
}

let out;
if (mode === "--desktop") {
  out = raw
    .replace(/^<!-- desktop -->\n/gm, "")
    .replace(/^<!-- \/desktop -->\n?/gm, "")
    .replace(/<!-- \/?desktop -->/g, "");
} else {
  // Block form (`<!-- desktop -->\n...\n<!-- /desktop -->\n`) and inline form.
  out = raw
    .replace(/^<!-- desktop -->\n[\s\S]*?^<!-- \/desktop -->\n?/gm, "")
    .replace(/<!-- desktop -->[\s\S]*?<!-- \/desktop -->/g, "")
    .replace(/\n{3,}/g, "\n\n");
}

if (/<!-- \/?desktop -->/.test(out)) {
  console.error(`AGENTS GUARD: leftover desktop marker after rendering (${mode})`);
  process.exit(1);
}
if (mode === "--headless") {
  for (const forbidden of ["## Browser", "chromium-docker", "noVNC", "127.0.0.1:9222", "Browser Use"]) {
    if (out.includes(forbidden)) {
      console.error(`AGENTS GUARD: headless AGENTS.md still mentions '${forbidden}'`);
      process.exit(1);
    }
  }
} else if (!out.includes("## Browser") || !out.includes("chromium-docker")) {
  console.error("AGENTS GUARD: desktop AGENTS.md is missing its Browser section");
  process.exit(1);
}

mkdirSync(dirname(dst), { recursive: true });
writeFileSync(dst, out);
