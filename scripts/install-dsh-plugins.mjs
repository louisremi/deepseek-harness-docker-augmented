#!/usr/bin/env node
// Build the image's seed `web` profile (run by the Dockerfile as `node`).
//
//   node install-dsh-plugins.mjs <tools/dsh-plugins/package.json> [--superagent <dir>]
//
// 1. Pin the pnpm store inside the Harness home (storeDir in the profile's
//    pnpm-workspace.yaml), so later `dsh plugin add` runs, and the Plugins
//    page, keep using the store that was seeded with the profile.
// 2. For every plugin, check its DSH compatibility (`engines.dsh`, else DSH
//    peers) through dsh's own `evaluatePluginCompatibility`. An incompatible
//    plugin that starts disabled gets an exact-version exemption; an
//    incompatible enabled plugin fails the build. (Granted below with `dsh
//    plugin allow-version ... --accept-risk`, dsh's own name for the exemption.)
// 3. Install everything with dsh's own `dsh plugin --profile web add`.
// 4. Deselect the plugins that start disabled (they stay installed).
// 5. Assert the result.
//
// --superagent <dir> (superagent variant): also link the built dsh-superagent
// package at <dir> into the profile, enabled, and give its `dsh-superagent`
// entry a stateDir under the Harness home. It must pass dsh's own
// compatibility check (no exemption: it ships enabled).
//
// A plugin is pinned by an exact version, or, when it is not published to npm,
// by `github:<owner>/<repo>#<40-hex commit>` (pnpm builds it on install via its
// `prepare` script). The package name is the dependency key either way.
import { execFileSync } from 'node:child_process'
import { readFileSync, writeFileSync, existsSync, appendFileSync, readlinkSync, rmSync, symlinkSync } from 'node:fs'
import { join, isAbsolute, relative, resolve } from 'node:path'
import { createRequire } from 'node:module'

// `semver` comes from dsh's own tree (dsh-app-boot declares it), not from the
// private copy npm bundles under /usr/local/lib/node_modules/npm, which npm is
// free to move or drop. DSH_MODULES is the Dockerfile ARG that already points
// into dsh's modules; two levels up is the `@deepseek-ai/dsh` package itself.
const dshModules = process.env.DSH_MODULES
  ?? '/usr/local/lib/node_modules/@deepseek-ai/dsh/node_modules/@deepseek-ai'
const semver = createRequire(join(dshModules, '..', '..', 'package.json'))('semver')

const [listPath, ...options] = process.argv.slice(2)
if (!listPath) throw new Error('usage: install-dsh-plugins.mjs <plugins package.json> [--superagent <dir>]')
let superagentDir
if (options.length) {
  if (options[0] !== '--superagent' || !options[1] || options.length !== 2) throw new Error(`unknown options: ${options.join(' ')}`)
  superagentDir = options[1]
}
const list = JSON.parse(readFileSync(listPath, 'utf8'))
const plugins = Object.entries(list.dependencies ?? {})
const enabled = new Set(list.dshPlugins?.enabled ?? [])
const home = process.env.DSH_HOME
if (!home) throw new Error('DSH_HOME must be set')
const profile = join(home, 'profiles', 'web')
const store = join(home, 'pnpm-store')

const gitPin = /^github:([\w.-]+\/[\w.-]+)#([0-9a-f]{40})$/
const isPinned = (spec) => semver.valid(spec) !== null || gitPin.test(spec)
// What `dsh plugin add` takes: name@version, or the git spec itself.
const addSpec = (name, spec) => gitPin.test(spec) ? spec : `${name}@${spec}`

const fail = (message) => { console.error(`PLUGIN GUARD: ${message}`); process.exit(1) }
const dsh = (...args) => execFileSync('dsh', args, { stdio: ['ignore', 'inherit', 'inherit'] })
const runtime = execFileSync('dsh', ['--version'], { encoding: 'utf8' }).trim()

if (plugins.length === 0) fail('no plugins listed')
for (const name of enabled) if (!list.dependencies[name]) fail(`enabled plugin ${name} is not listed in dependencies`)
for (const [name, version] of plugins) if (!isPinned(version)) fail(`${name}: '${version}' is not an exact version or a github:<owner>/<repo>#<commit sha> pin`)

// 1. Initialize the profile (any harmless pnpm command does), then pin the store.
dsh('plugin', '--profile', 'web', 'config', 'get', 'store-dir')
const workspace = join(profile, 'pnpm-workspace.yaml')
if (!existsSync(workspace)) fail(`${workspace} was not created by dsh plugin`)
if (/^storeDir:/m.test(readFileSync(workspace, 'utf8'))) fail(`${workspace} already sets storeDir`)
appendFileSync(workspace, `# Pinned by deepseek-harness-augmented: the store lives in the Harness home.\nstoreDir: ${store}\n`)

async function fetchJsonWithRetry(url, attempts = 3) {
  let lastError
  for (let i = 1; i <= attempts; i++) {
    try {
      const res = await fetch(url, { signal: AbortSignal.timeout(30_000) })
      if (!res.ok) throw new Error(`HTTP ${res.status} ${res.statusText}`)
      return await res.json()
    } catch (error) {
      lastError = error
      if (i < attempts) await new Promise((resolve) => setTimeout(resolve, i * 2000))
    }
  }
  throw new Error(`failed to fetch ${url} after ${attempts} attempts: ${lastError?.message ?? lastError}`)
}

// 2. Compatibility, using dsh's own admission check (`engines.dsh`, else DSH peers).
const { evaluatePluginCompatibility } = await import(join(dshModules, 'dsh-app-boot', 'lib', 'index.js'))
const formatRequirements = (requirements) =>
  Object.entries(requirements).map(([req, range]) => `${req}@"${range}"`).join(', ')

function readNpmManifest(name, version) {
  const raw = execFileSync(
    'npm',
    ['view', `${name}@${version}`, 'name', 'version', 'engines', 'peerDependencies', '--json'],
    { encoding: 'utf8', cwd: profile },
  ).trim()
  if (!raw) fail(`npm view returned an empty manifest for ${name}@${version}`)
  const parsed = JSON.parse(raw)
  const pkg = Array.isArray(parsed) ? parsed.at(-1) : parsed
  if (!pkg || typeof pkg !== 'object' || Array.isArray(pkg)) fail(`npm view returned an invalid manifest for ${name}@${version}`)
  return pkg
}

const exemptions = []
for (const [name, version] of plugins) {
  const git = gitPin.exec(version)
  const pkg = git
    // Not on npm: read the manifest of the pinned commit.
    ? await fetchJsonWithRetry(`https://raw.githubusercontent.com/${git[1]}/${git[2]}/package.json`)
    : readNpmManifest(name, version)
  if (pkg.name !== name) fail(`${name}@${version}: manifest declares name '${pkg.name}'`)
  const issue = evaluatePluginCompatibility(pkg, {}, runtime)
  if (!issue) continue
  const detail = formatRequirements(issue.requirements)
  if (enabled.has(name)) fail(`${name}@${version} is enabled by default but incompatible with dsh ${runtime}: ${detail}`)
  if (git) fail(`${name}@${version} declares DSH requirements that exclude ${runtime} (${detail}); a git-pinned plugin cannot get an exact-version exemption, so hold it back or widen the range upstream`)
  console.log(`PLUGIN NOTICE: ${name}@${version} declares DSH requirements that exclude ${runtime} (${detail}); it ships disabled with an exact-version exemption`)
  dsh('plugin', '--profile', 'web', 'allow-version', `${name}@${version}`, '--dsh-version', runtime, '--accept-risk')
  exemptions.push(`${name}@${version}`)
}

// 3. Install, in one `add` so the bundles keep the order listed.
// No dependency runs an install script: pnpm 10, which `dsh plugin` drives,
// skips every dependency's preinstall/install/postinstall unless the profile
// allows it (they end up under `ignoredBuilds`), whatever the pin. The one
// script that runs is the `prepare` of a git-pinned plugin, which builds it
// from source at its pinned commit. `--ignore-scripts` would block that too,
// so the guard below asserts the policy instead of a flag.
const buildPolicy = ['dangerously-allow-all-builds', 'only-built-dependencies', 'only-built-dependencies-file', 'never-built-dependencies']
for (const key of buildPolicy) {
  const value = execFileSync('dsh', ['plugin', '--profile', 'web', 'config', 'get', key], { encoding: 'utf8' }).trim()
  if (value !== 'undefined' && value !== '' && !(key === 'dangerously-allow-all-builds' && value === 'false')) {
    fail(`pnpm sets ${key}=${value} for the profile: dependencies' install scripts would no longer all be blocked`)
  }
}
dsh('plugin', '--profile', 'web', 'add', ...plugins.map(([name, version]) => addSpec(name, version)))

// 3b. The superagent variant's plugin: a link to the package built in the
// image. dsh's own check decides compatibility (engines.dsh, else DSH peers),
// exactly as at load time; an enabled plugin gets no exemption.
const SUPERAGENT = 'dsh-superagent'
if (superagentDir) {
  if (list.dependencies[SUPERAGENT]) fail(`${SUPERAGENT} must not be listed in ${listPath}: the superagent variant builds it`)
  const superagentManifest = JSON.parse(readFileSync(join(superagentDir, 'package.json'), 'utf8'))
  if (superagentManifest.name !== SUPERAGENT) fail(`${superagentDir} is ${superagentManifest.name}, not ${SUPERAGENT}`)
  const issue = evaluatePluginCompatibility(superagentManifest, {}, runtime)
  if (issue) fail(`${SUPERAGENT}@${superagentManifest.version} is enabled by default but incompatible with dsh ${runtime}: ${formatRequirements(issue.requirements)} (widen engines.dsh in the fork)`)
  dsh('plugin', '--profile', 'web', 'add', '--ignore-scripts', `link:${superagentDir}`)
  // The seed is copied into whatever DSH_HOME the container uses (/home/node/.dsh,
  // /dsh, ...), but pnpm records a link relative to the profile: make it hold
  // at any depth. The symlink becomes absolute, and the lockfile's
  // `version: link:` climbs more levels than any path has (`..` stops at /),
  // so a later `dsh plugin add/install` relinks the same /opt directory.
  if (!isAbsolute(superagentDir)) fail(`--superagent needs an absolute path, got ${superagentDir}`)
  const link = join(profile, 'node_modules', SUPERAGENT)
  if (resolve(join(profile, 'node_modules'), readlinkSync(link)) !== superagentDir) fail(`${link} does not point at ${superagentDir}`)
  rmSync(link)
  symlinkSync(superagentDir, link)
  const lockPath = join(profile, 'pnpm-lock.yaml')
  const lock = readFileSync(lockPath, 'utf8')
  const linkFromAnyDepth = '../'.repeat(64) + relative('/', superagentDir)
  const relinked = lock.replace(/^(\s+version: link:)\S+$/gm, (line, key) =>
    resolve(profile, line.slice(key.length)) === superagentDir ? key + linkFromAnyDepth : line)
  if (relinked === lock) fail(`${lockPath} has no link: entry for ${superagentDir}`)
  writeFileSync(lockPath, relinked)
}

// 4. Deselect the disabled ones; keep every other bundle in its order.
const manifestPath = join(profile, 'package.json')
const manifest = JSON.parse(readFileSync(manifestPath, 'utf8'))
const bundles = manifest.dsh?.profile?.bundles
if (!Array.isArray(bundles)) fail(`${manifestPath} has no dsh.profile.bundles`)
manifest.dsh.profile.bundles = bundles.filter((name) => !list.dependencies[name] || enabled.has(name))
if (superagentDir && !manifest.dsh.profile.bundles.includes(SUPERAGENT)) fail(`dsh plugin add did not select ${SUPERAGENT}`)
writeFileSync(manifestPath, JSON.stringify(manifest, null, 2) + '\n')

// The container owns the dsh lifecycle (tini -> entrypoint -> dsh): the
// market's one-click restart would stop the container instead (upstream's
// -market image sets the same). The profile patch is the user's layer, so they
// can drop this. While the market is deselected dsh logs one harmless
// `patch: entry "dsh-market" not found` line per boot.
const patchPath = join(profile, 'cordis.patch.yml')
let patch = readFileSync(patchPath, 'utf8')
const emptyTemplate = /^\[\]\s*$/m
if ((list.dependencies.dshmarket || superagentDir) && !emptyTemplate.test(patch)) fail(`${patchPath} is not the empty template dsh writes`)
const patchEntries = []
if (list.dependencies.dshmarket) {
  patchEntries.push(
    '# Seeded by deepseek-harness-augmented. The container owns the Harness',
    '# lifecycle, so the market\'s one-click restart is off (restart the container',
    '# instead). Harmless "entry not found" warning while dshmarket is switched off.',
    '- id: dsh-market',
    '  config:',
    '    allowRestart: false',
  )
}
if (superagentDir) {
  // The plugin refuses to start without a stateDir; keep it in the Harness
  // home (the volume), evaluated at start so a relocated DSH_HOME follows.
  patchEntries.push(
    '# Seeded by deepseek-harness-augmented (superagent variant): the Superagent',
    '# database, locks and Ticket directories live in the Harness home.',
    '- id: dsh-superagent',
    '  config:',
    '    stateDir: !!js (process.env.DSH_HOME || "/home/node/.dsh").replace(/\\/+$/, "") + "/state/superagent"',
  )
}
if (patchEntries.length) {
  patch = patch.replace(emptyTemplate, [...patchEntries, ''].join('\n'))
  writeFileSync(patchPath, patch)
}

// 5. Assert.
const after = JSON.parse(readFileSync(manifestPath, 'utf8'))
for (const [name, version] of plugins) {
  if (after.dependencies?.[name] !== version) fail(`${manifestPath} does not pin ${name}@${version}`)
  const installed = JSON.parse(readFileSync(join(profile, 'node_modules', name, 'package.json'), 'utf8'))
  if (!gitPin.test(version) && installed.version !== version) fail(`${name}: installed ${installed.version}, expected ${version}`)
  if (!installed.dsh?.bundle?.patch) fail(`${name} is not a dsh bundle`)
  if (after.dsh.profile.bundles.includes(name) !== enabled.has(name)) fail(`${name} selection is not ${enabled.has(name) ? 'enabled' : 'disabled'}`)
}
for (const base of ['@deepseek-ai/dsh-base', '@deepseek-ai/dsh-web-app']) {
  if (!after.dsh.profile.bundles.includes(base)) fail(`template bundle ${base} missing from the seed profile`)
}
if (!readFileSync(join(profile, 'node_modules', '.modules.yaml'), 'utf8').includes(`storeDir: ${store}`)) {
  fail(`profile node_modules is not linked to ${store}`)
}
if (superagentDir) {
  if (after.dependencies?.[SUPERAGENT] !== `link:${superagentDir}`) fail(`${manifestPath} does not link ${SUPERAGENT} to ${superagentDir}`)
  if (!after.dsh.profile.bundles.includes(SUPERAGENT)) fail(`${SUPERAGENT} is not enabled`)
  if (!existsSync(join(profile, 'node_modules', SUPERAGENT, 'cordis.patch.yml'))) fail(`${SUPERAGENT} is not linked into ${profile}/node_modules`)
}
console.log(`seed web profile ready (dsh ${runtime}): bundles=${JSON.stringify(after.dsh.profile.bundles)} exemptions=${JSON.stringify(exemptions)}`)
