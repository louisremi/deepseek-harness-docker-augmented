#!/usr/bin/env node
// Checks that Renovate orders upstream DSH image tags the way upstream
// releases them, using the versioning regexes of renovate.json5 and Renovate's
// own comparison code (no reimplementation).
//
//   node scripts/test-renovate-versioning.mjs <renovate dist directory>
//
// static-check.sh --online runs it under `npx --package renovate@44`. A wrong
// order fails silently in Renovate: it just never proposes the release.
// Example: with `-r<N>` parsed as a build number, 0.2.3-alpha.4-r1 sorted below
// 0.2.3-alpha.3-r3 and the alpha 4 bump was never opened.
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const dist = process.argv[2];
if (!dist) {
  console.error("usage: test-renovate-versioning.mjs <renovate dist directory>");
  process.exit(2);
}
const JSON5 = createRequire(join(dist, "renovate.js"))("json5");
const versioning = await import(pathToFileURL(join(dist, "modules/versioning/index.js")).href);

const config = JSON5.parse(readFileSync(new URL("../renovate.json5", import.meta.url), "utf8"));
const schemeOf = (depName) => {
  const rules = config.packageRules.filter((r) => r.matchDepNames?.includes(depName) && r.versioning);
  if (rules.length !== 1) throw new Error(`expected one versioning rule for ${depName}, found ${rules.length}`);
  return versioning.get(rules[0].versioning);
};

// Each list is in upstream release order (oldest first): every tag must sort
// strictly above all the earlier ones.
const releaseOrder = (suffix) =>
  [
    "0.2.2-rc.5-r1",
    "0.2.3-alpha.2-r1",
    "0.2.3-alpha.3-r1",
    "0.2.3-alpha.3-r2",
    "0.2.3-alpha.3-r3",
    "0.2.3-alpha.4-r1", // the release Renovate missed
    "0.2.3-alpha.9-r4",
    "0.2.3-alpha.10-r1", // numeric, not text, order
    "0.2.3-alpha.10-r9",
    "0.2.3-alpha.10-r10",
    "0.2.3-beta.1-r1",
    "0.2.3-rc.1-r1",
    "0.2.3-r1", // final release after its pre-releases
    "0.2.3-r2",
    "0.2.3-r10",
    "0.2.4-alpha.1-r1",
    "0.3.0-r1",
  ].map((t) => t + suffix);

const variants = {
  "upstream-default": { suffix: "", foreign: ["-bwrap.1", "-ungoogled.1", "-market.1", "-superagent.1"] },
  "upstream-bwrap": { suffix: "-bwrap.1", foreign: ["", "-ungoogled.1", "-market.1", "-superagent.1"] },
  "upstream-ungoogled": { suffix: "-ungoogled.1", foreign: ["", "-bwrap.1", "-market.1", "-superagent.1"] },
};

let failures = 0;
const fail = (msg) => {
  console.error(`test-renovate-versioning: ${msg}`);
  failures += 1;
};

for (const [depName, { suffix, foreign }] of Object.entries(variants)) {
  const v = schemeOf(depName);
  const tags = releaseOrder(suffix);
  for (const t of tags) if (!v.isValid(t)) fail(`${depName}: ${t} is not a valid version`);
  for (let i = 0; i < tags.length; i += 1)
    for (let j = 0; j < i; j += 1)
      if (!v.isGreaterThan(tags[i], tags[j])) fail(`${depName}: ${tags[i]} does not sort above ${tags[j]}`);
  // Only this variant's line: never another variant, -market or latest.
  for (const s of foreign) if (v.isValid(`0.2.3-alpha.4-r1${s}`)) fail(`${depName}: accepts 0.2.3-alpha.4-r1${s}`);
  for (const t of ["latest", "0.2.3-alpha.4"]) if (v.isValid(t)) fail(`${depName}: accepts ${t}`);
  // A final-release revision of a variant (-bwrap.1 -> -bwrap.2) is still an update.
  if (suffix) {
    const next = suffix.replace(/\d+$/, (n) => String(Number(n) + 1));
    if (!v.isGreaterThan(`0.2.3-r2${next}`, `0.2.3-r2${suffix}`)) fail(`${depName}: 0.2.3-r2${next} does not sort above 0.2.3-r2${suffix}`);
  }
}

if (failures) process.exit(1);
console.log(`test-renovate-versioning: ok, ${Object.keys(variants).length} upstream pins order ${releaseOrder("").length} releases correctly`);
