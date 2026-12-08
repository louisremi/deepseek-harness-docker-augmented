#!/usr/bin/env node
// Build-time (superagent variant, builder stage): the drift check of the
// plugin's production dependencies against the fork's lockfile, which is their
// single source of truth (dependency bumps are reviewed in the fork).
//
//   node check-superagent-deps.mjs <pkg-dir> <locked.json>
//
// <pkg-dir> is the packed plugin after `pnpm install --prod --frozen-lockfile
// --config.node-linker=hoisted`; <locked.json> is the output of
// `pnpm --dir <pkg-dir> list --prod --json --depth Infinity --lockfile-only`
// (the production closure read from pnpm-lock.yaml alone). It fails with
// `SUPERAGENT GUARD:` unless:
//   - the dependencies of <pkg-dir>/package.json are exactly the lockfile
//     importer's production dependencies;
//   - each of them resolves from <pkg-dir> at its locked version;
//   - the installed packages (every node_modules level) are exactly the
//     locked production closure, name@version for name@version: nothing
//     missing, nothing tampered with, nothing extra.
import { readFileSync, readdirSync, existsSync } from 'node:fs';
import { join } from 'node:path';

const [pkgDir, lockedJson] = process.argv.slice(2);
if (!pkgDir || !lockedJson) {
  console.error('usage: check-superagent-deps.mjs <pkg-dir> <locked.json>');
  process.exit(2);
}

const problems = [];
const readJson = (file) => JSON.parse(readFileSync(file, 'utf8'));
// pnpm may append a peer suffix: 1.2.3(foo@1.0.0).
const plain = (version) => String(version).replace(/\(.*$/, '');

const listed = readJson(lockedJson);
const importer = Array.isArray(listed) ? listed[0] : listed;
if (!importer || (Array.isArray(listed) && listed.length !== 1)) {
  console.error('SUPERAGENT GUARD: unexpected `pnpm list` output for the lockfile');
  process.exit(1);
}
const direct = { ...importer.dependencies, ...importer.optionalDependencies };

// The locked production closure, as a set of name@version.
const locked = new Set();
(function walk(deps) {
  for (const [name, dep] of Object.entries(deps ?? {})) {
    locked.add(`${name}@${plain(dep.version)}`);
    walk(dep.dependencies);
    walk(dep.optionalDependencies);
  }
})(direct);

// package.json dependencies == the importer's production dependencies.
const manifest = readJson(join(pkgDir, 'package.json'));
const declared = Object.keys({ ...manifest.dependencies, ...manifest.optionalDependencies }).sort();
const importerNames = Object.keys(direct).sort();
if (declared.join() !== importerNames.join()) {
  problems.push(`package.json dependencies [${declared}] differ from the lockfile importer's [${importerNames}]`);
}

// Each direct dependency resolves from the package root at its locked version.
for (const [name, dep] of Object.entries(direct)) {
  const file = join(pkgDir, 'node_modules', name, 'package.json');
  const want = plain(dep.version);
  if (!existsSync(file)) problems.push(`production dependency ${name}@${want} missing`);
  else if (readJson(file).version !== want) {
    problems.push(`production dependency ${name} is ${readJson(file).version}, the lockfile has ${want}`);
  }
}

// Every installed package, at every node_modules level (pnpm's own dot
// entries excepted: the build deletes them).
const installed = new Set();
(function scan(nodeModules) {
  if (!existsSync(nodeModules)) return;
  for (const entry of readdirSync(nodeModules, { withFileTypes: true })) {
    if (entry.name.startsWith('.')) continue;
    const dirs = entry.name.startsWith('@')
      ? readdirSync(join(nodeModules, entry.name)).map((n) => join(entry.name, n))
      : [entry.name];
    for (const rel of dirs) {
      const dir = join(nodeModules, rel);
      const file = join(dir, 'package.json');
      if (!existsSync(file)) {
        problems.push(`node_modules/${rel} is not a package`);
        continue;
      }
      const { name, version } = readJson(file);
      if (name !== rel.split('\\').join('/')) problems.push(`node_modules/${rel} holds ${name}`);
      installed.add(`${rel}@${version}`);
      scan(join(dir, 'node_modules'));
    }
  }
})(join(pkgDir, 'node_modules'));

for (const id of locked) if (!installed.has(id)) problems.push(`locked ${id} is not installed`);
for (const id of installed) if (!locked.has(id)) problems.push(`installed ${id} is not in the lockfile's production closure`);

if (locked.size === 0 && declared.length > 0) problems.push('the lockfile lists no production dependency');
if (problems.length) {
  for (const p of problems) console.error(`SUPERAGENT GUARD: ${p}`);
  process.exit(1);
}
console.log(`superagent production dependencies match the lockfile: ${[...locked].sort().join(' ')}`);
