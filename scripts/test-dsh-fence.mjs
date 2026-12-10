// Test for scripts/patch-dsh-fence.mjs against a real, unpatched
// dsh-client-connection/lib/index.js:
//
//   node test-dsh-fence.mjs <unpatched dsh-client-connection/lib/index.js>
//
// The Dockerfile runs it on the base image's file right before patching it, so
// the build fails if the patch would change any decision it is not meant to.
// scripts/static-check.sh --online runs it against the npm package of the
// pinned dsh version.
//
// It loads dsh's own fence (isTrustedApiRequest) twice, unpatched and
// patched, and compares them over every combination of method, transport,
// path, Host, Origin and Fetch Metadata below. The two must agree on every
// request except one kind: a cross-site, top-level GET/HEAD page load
// (navigate + document) outside /api and /connect, with a trusted Host and
// no foreign Origin. The patch admits that one; dsh refuses it.

import { readFileSync } from 'node:fs';
import { runInNewContext } from 'node:vm';
import { patchFence } from './patch-dsh-fence.mjs';

const file = process.argv[2];
if (!file) throw new Error('usage: test-dsh-fence.mjs <unpatched dsh-client-connection/lib/index.js>');
const original = readFileSync(file, 'utf8');
const patched = patchFence(original);

let failures = 0;
const fail = (message) => {
  failures++;
  console.error(`FAIL ${message}`);
};

/** The fence's two regions, evaluated on their own: they use no imports. */
function loadFence(source) {
  const start = source.indexOf('//#region lib/types/loopback-hostname.js');
  const trust = source.indexOf('//#region lib/types/api-request-trust.js');
  const end = source.indexOf('//#endregion', trust);
  if (start === -1 || trust === -1 || end === -1 || start > trust) {
    throw new Error('fence regions not found: upstream reorganised the module, update this test');
  }
  const sandbox = { URL, Headers };
  runInNewContext(`${source.slice(start, end)}\nthis.isTrustedApiRequest = isTrustedApiRequest;`, sandbox);
  return sandbox.isTrustedApiRequest;
}
const before = loadFence(original);
const after = loadFence(patched);

const TRUSTED = ['dsh.example.ts.net'];
const decide = (fence, request) => fence(request, TRUSTED, '127.0.0.1', 'http:');

// The request dimensions dsh's fence and the patch read. undefined = header absent.
const methods = ['GET', 'HEAD', 'POST', 'PUT', 'PATCH', 'DELETE', 'OPTIONS', 'get', undefined];
const transports = ['http', 'upgrade'];
const paths = [
  '/', '/?login=qr', '/index.html', '/auth/callback?state=x', '/auth/login', '/plugins/x.js',
  '/pairing/client.js', '/open-in-app/apps',
  '/api', '/api/', '/api/download.file?path=x', '/api/remote.mux', '/API/x',
  '/connect', '/connect?interactions=answer', '/connect/x',
  '/apis', '/connector', '//api/x', '/%61pi/x', '/./api/x', '/x/../api/y',
];
const hosts = ['dsh.example.ts.net', '127.0.0.1:3080', 'evil.example', undefined];
const origins = [undefined, 'https://dsh.example.ts.net', 'https://evil.example', 'null'];
const sites = [undefined, 'cross-site', 'same-site', 'same-origin', 'none'];
const modes = [undefined, 'navigate', 'cors', 'no-cors', 'websocket', 'same-origin'];
const dests = [undefined, 'document', 'iframe', 'frame', 'embed', 'object', 'empty', 'image', 'script'];

function pathname(url) {
  return new URL(url, 'http://dsh.invalid').pathname;
}
/**
* The paths the patch is expected to keep fenced. Deliberately a second copy of
* the patch's list, not an import: an independent copy is what lets this test
* notice a wrong entry in the patch's. Importing it makes the test agree with
* whatever the patch says, and a patch that dropped /connect from its list then
* passes here (verified: the mutation survives).
*/
function reserved(url) {
  const p = pathname(url);
  return ['/api', '/connect'].some((r) => p === r || p.startsWith(`${r}/`));
}

// Precompute URL shapes and reserved-path classification once per path:
// keeps all ~3.4M request combinations identical while avoiding ~5M redundant
// URL allocations in the inner loops.
const pathEntries = paths.map((path) => ({
  path,
  isReserved: reserved(path),
  urls: [new URL(path, 'http://x'), `http://x${path}`],
}));

let cases = 0;
let admitted = 0;
for (const method of methods)
  for (const transport of transports)
    for (const { path, isReserved, urls } of pathEntries)
      for (const host of hosts)
        for (const origin of origins)
          for (const site of sites)
            for (const mode of modes)
              for (const dest of dests) {
                const headers = {};
                if (host !== undefined) headers.host = host;
                if (origin !== undefined) headers.origin = origin;
                if (site !== undefined) headers['sec-fetch-site'] = site;
                if (mode !== undefined) headers['sec-fetch-mode'] = mode;
                if (dest !== undefined) headers['sec-fetch-dest'] = dest;
                // Only the one kind of request may change, and only from refused to admitted.
                const exempt =
                  site === 'cross-site' &&
                  (method === 'GET' || method === 'HEAD') &&
                  transport === 'http' &&
                  mode === 'navigate' &&
                  dest === 'document' &&
                  !isReserved;
                // The webserver hands the fence a parsed URL; Connection.admit a string.
                for (const url of urls) {
                  const request = { headers, method, url, transport };
                  const was = decide(before, request);
                  const is = decide(after, request);
                  cases++;
                  if (!exempt && is !== was) {
                    fail(`changed a decision it must not: ${JSON.stringify({ method, transport, path, headers })} was ${was}, now ${is}`);
                  }
                  if (exempt) {
                    // Same answer dsh gives the same request without Sec-Fetch-Site.
                    const { 'sec-fetch-site': _, ...rest } = headers;
                    const expected = decide(before, { ...request, headers: rest });
                    if (is !== expected) {
                      fail(`page load not treated like a same-site one: ${JSON.stringify({ method, path, headers })} is ${is}, expected ${expected}`);
                    }
                    if (is && !was) admitted++;
                  }
                }
              }

// The phone's request: the reason this patch exists.
const phone = {
  method: 'GET',
  url: new URL('/', 'http://x'),
  transport: 'http',
  headers: { host: 'dsh.example.ts.net', 'sec-fetch-site': 'cross-site', 'sec-fetch-mode': 'navigate', 'sec-fetch-dest': 'document' },
};
if (decide(before, phone) !== false) fail('unpatched dsh no longer refuses the PWA launch: the patch may be obsolete');
if (decide(after, phone) !== true) fail('the PWA launch is still refused after the patch');
if (admitted === 0) fail('the patch admitted nothing');

// A repeated header reaches node as an array (or a joined string); never admitted.
const repeated = { ...phone, headers: { ...phone.headers, 'sec-fetch-mode': ['navigate', 'navigate'] } };
if (decide(after, repeated) !== false) fail('a repeated Sec-Fetch-Mode header was admitted');
// A Fetch Headers object (Connection.admit's other caller shape) behaves the same.
const fetchHeaders = { ...phone, headers: new Headers(phone.headers) };
if (decide(after, fetchHeaders) !== true) fail('the PWA launch with Fetch Headers is refused after the patch');
// A request with no usable URL is refused.
for (const url of [undefined, null, 'http://[bad']) {
  if (decide(after, { ...phone, url }) !== false) fail(`a cross-site page load with url ${String(url)} was admitted`);
}

// The guards: each fails the build rather than ship a half-patched image.
const guards = [
  ['already patched', () => patchFence(patched)],
  ['check line reworded', () => patchFence(original.replace('=== "cross-site") return false;', '=== "cross-site") { return false; }'))],
  ['check line duplicated', () => patchFence(original.replace(
    'function isTrustedApiRequest(',
    '\tif (header(request.headers, "sec-fetch-site") === "cross-site") return false;\nfunction isTrustedApiRequest(',
  ))],
  ['API path moved', () => patchFence(original.replace('const API_PATH = "/api";', 'const API_PATH = "/v2/api";'))],
  ['connect path moved', () => patchFence(original.replace('const CONNECT_PATH = "/connect";', 'const CONNECT_PATH = "/login";'))],
  ['helper renamed away', () => patchFence(original.replace('function header(headers, name) {', 'function readHeader(headers, name) {'))],
];
for (const [label, attempt] of guards) {
  try {
    attempt();
    fail(`guard did not fire: ${label}`);
  } catch {
    // expected
  }
}

if (failures > 0) {
  console.error(`test-dsh-fence: ${failures} failure(s) over ${cases} requests`);
  process.exit(1);
}
console.log(`test-dsh-fence: ok, ${cases} requests compared; only cross-site top-level page loads outside /api and /connect changed (${admitted} admitted)`);
