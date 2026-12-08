// Build-time patch: let a top-level page load from another site through dsh's
// request-source fence (Dockerfile "Patch: cross-site page loads"; why:
// README "What's added on top of upstream", item 1).
//
//   node patch-dsh-fence.mjs <dsh-client-connection/lib/index.js>
//
// dsh 0.2.3 refuses every request a browser marks `Sec-Fetch-Site:
// cross-site` with 403, on every route. That includes the page itself:
// launching the installed PWA, following a link from another site, or
// returning from a sign-in provider on another site. Up to 0.2.2 only /api
// and /connect ran that check. The patch exempts only a request that is all
// of the following:
//   - GET or HEAD, and not a WebSocket upgrade;
//   - `Sec-Fetch-Mode: navigate` and `Sec-Fetch-Dest: document`, i.e. the
//     browser is loading a page in a tab or window: not fetch()/XHR, an
//     <iframe>, an <img>, a <form method=post> or a WebSocket;
//   - for a path outside /api and /connect, which keep the full check.
// Everything else is untouched: the Host check (DNS rebinding), the Origin
// check, and the cross-site refusal for every other request.
//
// The edit is two guarded text replacements in compiled output (the check
// line, and the helper inserted before isTrustedApiRequest), like the
// SameSite=Lax patch: if upstream changes any line they rely on, the build
// fails instead of shipping an unpatched or half-patched image. The module
// also exports patchFence() for scripts/test-dsh-fence.mjs.
//
// Reported upstream in runzhliu/deepseek-harness-docker#52 (the software
// repo, deepseek-ai/deepseek-harness, has issues disabled). A dsh release
// that admits top-level page loads itself makes this patch removable;
// test-dsh-fence.mjs reports that case, and docs/maintenance/bump-upstream.md has
// the steps.

import { readFileSync, writeFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

const MARK = 'deepseek-harness-augmented: cross-site page loads';

// The two path prefixes that keep dsh's full check. Named once: the anchors
// below prove dsh still mounts its API and its launch-token exchange there,
// and the helper's list is generated from these names, so adding one is a
// single edit. test-dsh-fence.mjs keeps its own copy on purpose (see there).
const API_PATH = '/api';
const CONNECT_PATH = '/connect';
const RESERVED_PATHS = [API_PATH, CONNECT_PATH];

// Lines the patch relies on. Each must appear exactly once: CROSS_SITE_CHECK
// is dsh's own line, PATCHED_CROSS_SITE_CHECK is what replaces it.
const CROSS_SITE_CHECK = '\tif (header(request.headers, "sec-fetch-site") === "cross-site") return false;';
const TRUST_FN = 'function isTrustedApiRequest(request, trustedHosts, bindHost, protocol = "http:") {';
const HEADER_FN = 'function header(headers, name) {';
const API_PATH_LINE = `const API_PATH = "${API_PATH}";`;
const CONNECT_PATH_LINE = `const CONNECT_PATH = "${CONNECT_PATH}";`;

const PATCHED_CROSS_SITE_CHECK = '\tif (header(request.headers, "sec-fetch-site") === "cross-site" && !isAugmentedPageLoad(request)) return false;';

// The list as it appears in the helper's loop: `"/api", "/connect"`.
const RESERVED_LIST = RESERVED_PATHS.map((path) => JSON.stringify(path)).join(', ');

const HELPER = `/**
* ${MARK} (build-time patch, not upstream code).
* Whether a cross-site request is a top-level page load outside /api and
* /connect: GET or HEAD, \`Sec-Fetch-Mode: navigate\`, \`Sec-Fetch-Dest:
* document\`, not an upgrade. Anything it cannot read is refused.
*/
function isAugmentedPageLoad(request) {
	if (request.transport === "upgrade") return false;
	if (request.method !== "GET" && request.method !== "HEAD") return false;
	if (header(request.headers, "sec-fetch-mode") !== "navigate") return false;
	if (header(request.headers, "sec-fetch-dest") !== "document") return false;
	if (request.url === void 0 || request.url === null) return false;
	let pathname;
	try {
		pathname = new URL(String(request.url), "http://dsh.invalid").pathname;
	} catch {
		return false;
	}
	for (const reserved of [${RESERVED_LIST}]) if (pathname === reserved || pathname.startsWith(\`\${reserved}/\`)) return false;
	return true;
}
`;

function count(source, needle) {
  let n = 0;
  for (let at = source.indexOf(needle); at !== -1; at = source.indexOf(needle, at + needle.length)) n++;
  return n;
}

/** Patch the compiled dsh-client-connection module; throws if upstream changed. */
export function patchFence(source) {
  if (source.includes(MARK)) throw new Error('already patched');
  for (const [label, needle] of [
    ['cross-site check', CROSS_SITE_CHECK],
    ['isTrustedApiRequest', TRUST_FN],
    ['header()', HEADER_FN],
    [`API_PATH = "${API_PATH}"`, API_PATH_LINE],
    [`CONNECT_PATH = "${CONNECT_PATH}"`, CONNECT_PATH_LINE],
  ]) {
    const n = count(source, needle);
    if (n !== 1) throw new Error(`expected exactly one ${label} line, found ${n}: upstream changed the fence`);
  }
  if (source.includes('isAugmentedPageLoad')) throw new Error('isAugmentedPageLoad already defined');
  const patched = source.replace(CROSS_SITE_CHECK, PATCHED_CROSS_SITE_CHECK).replace(TRUST_FN, `${HELPER}${TRUST_FN}`);
  if (count(patched, PATCHED_CROSS_SITE_CHECK) !== 1 || count(patched, CROSS_SITE_CHECK) !== 0 || count(patched, MARK) !== 1) {
    throw new Error('patch did not apply cleanly');
  }
  return patched;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) {
  const file = process.argv[2];
  if (!file) throw new Error('usage: patch-dsh-fence.mjs <dsh-client-connection/lib/index.js>');
  try {
    writeFileSync(file, patchFence(readFileSync(file, 'utf8')));
  } catch (error) {
    console.error(`PATCH GUARD: ${file}: ${error.message}`);
    process.exit(1);
  }
  console.log(`patched ${file}: ${MARK}`);
}
