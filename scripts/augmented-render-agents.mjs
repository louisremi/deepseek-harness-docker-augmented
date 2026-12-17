#!/usr/bin/env node
// Build-time renderer for agents/AGENTS.md. Three kinds of marker pairs
// (`<!-- NAME -->` ... `<!-- /NAME -->`, block or inline, never nested):
//
//   desktop     only with the Xvfb/noVNC desktop (shared Chromium, :9222)
//   chromium    only where Chromium is installed (every variant but superagent)
//   nochromium  only where it is not (superagent)
//
// Modes: --desktop (desktop + chromium), --headless (chromium: a desktop
// variant run with DSH_DESKTOP_ENABLED=0), --nobrowser (nochromium: the
// superagent variant).
//
//   node scripts/augmented-render-agents.mjs <src> <dst> --desktop|--headless|--nobrowser
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";

const KEEP = {
  "--desktop": ["desktop", "chromium"],
  "--headless": ["chromium"],
  "--nobrowser": ["nochromium"],
};
const [src, dst, mode] = process.argv.slice(2);
if (!src || !dst || !KEEP[mode]) {
  console.error("usage: augmented-render-agents.mjs <src> <dst> --desktop|--headless|--nobrowser");
  process.exit(2);
}

const raw = readFileSync(src, "utf8");
const names = Object.keys(KEEP).flatMap((m) => KEEP[m]).filter((n, i, a) => a.indexOf(n) === i);
const markerRe = new RegExp(`<!-- (/?)(${names.join("|")}) -->`, "g");

// Strict, non-nested pairing of each name, and every name used at least once.
let open = null;
const used = new Set();
for (const m of raw.matchAll(markerRe)) {
  const [, close, name] = m;
  if (!close && open === null) { open = name; used.add(name); }
  else if (close && open === name) open = null;
  else {
    console.error(`AGENTS GUARD: unbalanced or nested <!-- ${name} --> markers in ${src}`);
    process.exit(1);
  }
}
if (open !== null) {
  console.error(`AGENTS GUARD: unclosed <!-- ${open} --> marker in ${src}`);
  process.exit(1);
}
for (const n of names) {
  if (!used.has(n)) {
    console.error(`AGENTS GUARD: expected <!-- ${n} --> markers in ${src}`);
    process.exit(1);
  }
}

let out = raw;
for (const n of names) {
  if (KEEP[mode].includes(n)) {
    out = out
      .replace(new RegExp(`^<!-- ${n} -->\\n`, "gm"), "")
      .replace(new RegExp(`^<!-- /${n} -->\\n?`, "gm"), "")
      .replace(new RegExp(`<!-- /?${n} -->`, "g"), "");
  } else {
    // Block form, then inline form.
    out = out
      .replace(new RegExp(`^<!-- ${n} -->\\n[\\s\\S]*?^<!-- /${n} -->\\n?`, "gm"), "")
      .replace(new RegExp(`<!-- ${n} -->[\\s\\S]*?<!-- /${n} -->`, "g"), "");
  }
}
out = out.replace(/\n{3,}/g, "\n\n");

if (markerRe.test(out)) {
  console.error(`AGENTS GUARD: leftover marker after rendering (${mode})`);
  process.exit(1);
}
const need = {
  "--desktop": ["noVNC", "127.0.0.1:9222", "chromium-docker"],
  "--headless": ["chromium-docker"],
  "--nobrowser": ["no browser"],
}[mode];
const forbid = {
  "--desktop": [],
  "--headless": ["noVNC", "127.0.0.1:9222", "Browser Use"],
  "--nobrowser": ["noVNC", "127.0.0.1:9222", "Browser Use", "chromium-docker", "executablePath"],
}[mode];
for (const s of need) {
  if (!out.includes(s)) {
    console.error(`AGENTS GUARD: ${mode} AGENTS.md is missing '${s}'`);
    process.exit(1);
  }
}
for (const s of forbid) {
  if (out.includes(s)) {
    console.error(`AGENTS GUARD: ${mode} AGENTS.md still mentions '${s}'`);
    process.exit(1);
  }
}

mkdirSync(dirname(dst), { recursive: true });
writeFileSync(dst, out);
