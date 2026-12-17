// In-container check of a real "Login with GitHub" sign-in through the seeded
// @louisremi/dsh-github-login, run by scripts/smoke.sh through
// `docker exec -i ... node`:
//
//   node --input-type=module - < scripts/smoke-github-login.mjs
//
// It starts a mock GitHub OAuth + REST API server on
// 127.0.0.1:${GITHUB_MOCK_PORT} (the container's own loopback:
// dsh-github-login accepts http: web/api URLs only on loopback), then walks
// the browser's OAuth 2.0 + PKCE S256 flow against dsh on
// 127.0.0.1:${DSH_PORT} under the HTTPS public origin
// https://${GITHUB_PUBLIC_HOST} (so __Host- and Secure cookies are exercised),
// which the container must declare with --trusted-host and
// DSH_GITHUB_AUTH_PUBLIC_URL. With SUPERAGENT=1 it also checks that the GitHub
// session is an owner for the Superagent panel API on that trusted host
// (DSH_SUPERAGENT_TRUSTED_HOSTS).
//
// Prints one line per check; exits non-zero on the first failure. Pure node:
// nothing is imported from the image, nothing is written to disk.
import assert from 'node:assert/strict';
import { createHash, randomBytes } from 'node:crypto';
import { createServer, request } from 'node:http';

const mockPort = Number(process.env.GITHUB_MOCK_PORT ?? 39998);
const dshPort = Number(process.env.DSH_PORT ?? 3080);
const publicHost = process.env.GITHUB_PUBLIC_HOST ?? 'dsh.smoke.test';
const publicUrl = `https://${publicHost}`;
const clientId = process.env.GITHUB_CLIENT_ID ?? 'Iv1.smoke';
const clientSecret = process.env.GITHUB_CLIENT_SECRET ?? 'smoke-github-secret';
const allowedLogin = process.env.GITHUB_ALLOWED_LOGIN ?? 'octocat';
const allowedId = Number(process.env.GITHUB_ALLOWED_ID ?? 1);
const superagent = process.env.SUPERAGENT === '1';
const mockBase = `http://127.0.0.1:${mockPort}`;

const ok = (message) => console.log(`ok   github-login: ${message}`);

// ---- mock GitHub OAuth + REST API (token, /user, token revocation) ----------
const grants = new Map(); // code -> { challenge, redirectUri, login, id }
const tokens = new Map(); // access token -> { login, id }
const revoked = [];
let signInLogin = allowedLogin;
let signInId = allowedId;

const mockGitHub = createServer(async (req, res) => {
  const json = (status, body) =>
    res.writeHead(status, { 'content-type': 'application/json' }).end(JSON.stringify(body));
  const url = new URL(req.url ?? '/', mockBase);
  try {
    if (req.method === 'POST' && url.pathname === '/login/oauth/access_token') {
      let raw = '';
      for await (const chunk of req) raw += chunk;
      const form = new URLSearchParams(raw);
      if (form.get('client_id') !== clientId || form.get('client_secret') !== clientSecret) {
        return json(200, { error: 'incorrect_client_credentials' });
      }
      const code = form.get('code') ?? '';
      const grant = grants.get(code);
      grants.delete(code);
      if (!grant || grant.redirectUri !== form.get('redirect_uri')) {
        return json(200, { error: 'bad_verification_code' });
      }
      const challenge = createHash('sha256').update(form.get('code_verifier') ?? '').digest('base64url');
      if (challenge !== grant.challenge) {
        return json(200, { error: 'bad_verification_code', error_description: 'pkce' });
      }
      const access = `ghu_${randomBytes(16).toString('hex')}`;
      tokens.set(access, { login: grant.login, id: grant.id });
      return json(200, { access_token: access, token_type: 'bearer', scope: '' });
    }
    if (req.method === 'GET' && url.pathname === '/user') {
      const auth = req.headers.authorization ?? '';
      const token = auth.startsWith('Bearer ') ? auth.slice('Bearer '.length) : '';
      const account = tokens.get(token);
      if (!account) return json(401, { message: 'Bad credentials' });
      return json(200, { id: account.id, login: account.login, name: 'Smoke User' });
    }
    if (req.method === 'DELETE' && url.pathname === `/applications/${clientId}/token`) {
      let raw = '';
      for await (const chunk of req) raw += chunk;
      const expected = `Basic ${Buffer.from(`${clientId}:${clientSecret}`).toString('base64')}`;
      if (req.headers.authorization !== expected) return json(404, { message: 'Not Found' });
      const token = String(JSON.parse(raw).access_token ?? '');
      if (!tokens.delete(token)) return json(404, { message: 'Not Found' });
      revoked.push(token);
      return res.writeHead(204).end();
    }
    return res.writeHead(404).end();
  } catch (error) {
    return json(500, { error: String(error) });
  }
});

/** Simulate the user approving the GitHub App authorization; returns callback URL. */
function approve(authorizeUrl) {
  const url = new URL(authorizeUrl);
  assert.equal(`${url.origin}${url.pathname}`, `${mockBase}/login/oauth/authorize`, 'redirected to GitHub authorize');
  assert.equal(url.searchParams.get('client_id'), clientId);
  assert.equal(url.searchParams.get('code_challenge_method'), 'S256');
  const redirectUri = url.searchParams.get('redirect_uri') ?? '';
  assert.equal(redirectUri, `${publicUrl}/auth/github/callback`, 'redirect_uri matches publicUrl callback');
  const code = randomBytes(16).toString('hex');
  grants.set(code, {
    challenge: url.searchParams.get('code_challenge') ?? '',
    redirectUri,
    login: signInLogin,
    id: signInId,
  });
  const back = new URL(redirectUri);
  back.searchParams.set('code', code);
  back.searchParams.set('state', url.searchParams.get('state') ?? '');
  return back;
}

// ---- the browser -------------------------------------------------------------
// node:http rather than fetch: fetch can set neither Host nor Sec-Fetch-*.
const nav = { accept: 'text/html', 'sec-fetch-mode': 'navigate', 'sec-fetch-dest': 'document', 'sec-fetch-site': 'none' };
function send(path, headers = {}, { host = publicHost, method = 'GET' } = {}) {
  return new Promise((resolve, reject) => {
    const req = request({ host: '127.0.0.1', port: dshPort, path, method, headers: { host, ...headers } }, (res) => {
      let body = '';
      res.setEncoding('utf8');
      res.on('data', (chunk) => { body += chunk; });
      res.on('end', () => resolve({ status: res.statusCode ?? 0, headers: res.headers, body }));
    });
    req.on('error', reject);
    req.end();
  });
}
const rawCookies = (res) => [res.headers['set-cookie'] ?? []].flat();
const cookieLine = (res, prefix, except) =>
  rawCookies(res).find((c) => {
    const pair = c.split(';')[0] ?? '';
    return pair.startsWith(prefix) && !(except && pair.startsWith(except)) && !pair.endsWith('=');
  });
const cookiePair = (line) => (line ? (line.split(';')[0] ?? '') : undefined);

async function signIn() {
  const login = await send('/auth/github/login', nav);
  assert.equal(login.status, 302, `/auth/github/login gave ${login.status}: ${login.body}`);
  const stateLine = cookieLine(login, '__Host-dsh-github-state=');
  assert.ok(stateLine, `/auth/github/login set no __Host-dsh-github-state cookie: ${JSON.stringify(rawCookies(login))}`);
  assert.match(stateLine, /;\s*Secure\b/iu, 'state cookie missing Secure attribute on https: publicUrl');
  assert.match(stateLine, /;\s*HttpOnly\b/iu, 'state cookie missing HttpOnly');
  assert.match(stateLine, /;\s*SameSite=Lax\b/iu, 'state cookie missing SameSite=Lax');
  assert.match(stateLine, /;\s*Path=\//iu, 'state cookie missing Path=/ for __Host-');
  const back = approve(String(login.headers.location ?? ''));
  // Returning from GitHub on another origin is a cross-site top-level navigation:
  // exercises patch-dsh-fence.mjs together with dsh-github-login.
  return send(`${back.pathname}${back.search}`, {
    ...nav,
    'sec-fetch-site': 'cross-site',
    cookie: cookiePair(stateLine),
  });
}

await new Promise((resolve) => mockGitHub.listen(mockPort, '127.0.0.1', resolve));
try {
  // Status route reports enabled for the Settings UI client half.
  const status = await send('/auth/github/status');
  assert.equal(status.status, 200, `/auth/github/status gave ${status.status}`);
  assert.deepEqual(JSON.parse(status.body), { enabled: true });

  // Unauthenticated "/" on publicHost renders 401 with Login with GitHub + native fallback.
  const gate = await send('/', nav);
  assert.equal(gate.status, 401, `unauthenticated GET / gave ${gate.status}`);
  assert.match(gate.body, /Login with GitHub/u, 'sign-in page missing Login with GitHub button');
  assert.match(gate.body, /href="\/auth\/github\/login"/u, 'sign-in page missing /auth/github/login link');
  assert.match(gate.body, /href="\/\?login=native"/u, 'sign-in page missing /?login=native fallback link');

  // Loopback healthcheck bypasses the GitHub hook and gets dsh's native 401;
  // /?login=native on publicHost reaches dsh's native device-pairing page.
  const loopback = await send('/', {}, { host: `127.0.0.1:${dshPort}` });
  assert.equal(loopback.status, 401, `loopback GET / gave ${loopback.status}`);
  assert.doesNotMatch(loopback.body, /Login with GitHub/u, 'loopback healthcheck hit the GitHub login hook');
  const nativeLogin = await send('/?login=native', nav);
  assert.equal(nativeLogin.status, 401, `GET /?login=native gave ${nativeLogin.status}`);
  assert.match(nativeLogin.body, /dsh-device-pairing/u, 'GET /?login=native did not reach dsh native login');
  ok('status enabled, GET / shows Login with GitHub (401), loopback and /?login=native keep dsh native login');

  // Allowed pinned user: callback returns 200 with meta refresh, __Host- session cookie,
  // and revokes the GitHub OAuth access token.
  const revokedBefore = revoked.length;
  const done = await signIn();
  assert.equal(done.status, 200, `callback gave ${done.status}: ${done.body}`);
  assert.match(done.body, /<meta[^>]+http-equiv="refresh"[^>]+url=\//iu, 'callback missing same-origin meta refresh to /');
  const sessionLine = cookieLine(done, '__Host-dsh-github-', '__Host-dsh-github-state=');
  assert.ok(sessionLine, `callback set no __Host-dsh-github-* session cookie: ${JSON.stringify(rawCookies(done))}`);
  assert.match(sessionLine, /;\s*Secure\b/iu, 'session cookie missing Secure');
  assert.match(sessionLine, /;\s*HttpOnly\b/iu, 'session cookie missing HttpOnly');
  assert.match(sessionLine, /;\s*SameSite=Lax\b/iu, 'session cookie missing SameSite=Lax');
  assert.match(sessionLine, /;\s*Path=\//iu, 'session cookie missing Path=/');
  assert.equal(cookieLine(done, 'dsh-auth-'), undefined, 'launch token cookie was set unexpectedly');
  // The plugin may revoke after answering: allow a short, bounded wait.
  for (let i = 0; i < 50 && revoked.length < revokedBefore + 1; i += 1) await new Promise((r) => setTimeout(r, 100));
  assert.equal(revoked.length, revokedBefore + 1, 'GitHub OAuth access token was not revoked after /user lookup');
  const session = cookiePair(sessionLine);
  ok(`${allowedLogin}:${allowedId} signed in (200 meta-refresh, __Host- Secure cookie, GitHub token revoked)`);

  // dsh itself accepts the session (the plugin's authentication provider).
  const index = await send('/', { ...nav, 'sec-fetch-site': 'same-origin', cookie: session });
  assert.equal(index.status, 200, `signed-in GET / gave ${index.status}`);
  assert.doesNotMatch(index.body, /Login with GitHub|dsh-device-pairing/u, 'signed-in GET / still shows a sign-in page');
  assert.notEqual((await send('/api/download.file', { cookie: session })).status, 401, 'dsh /api refuses the GitHub session');
  assert.equal((await send('/api/download.file')).status, 401, 'dsh /api answers without a session');
  ok('dsh accepts the GitHub session: / is the app (200), /api is no longer 401');

  // Undeclared Host is refused everywhere.
  assert.equal((await send('/', { ...nav, cookie: session }, { host: 'evil.example' })).status, 403, 'undeclared Host / not 403');
  assert.equal((await send('/auth/github/login', nav, { host: 'evil.example' })).status, 403, 'undeclared Host login not 403');
  assert.equal(
    (await send('/auth/github/callback?code=x&state=y', { ...nav, 'sec-fetch-site': 'cross-site' }, { host: 'evil.example' })).status,
    403,
    'undeclared Host callback not 403',
  );
  ok('an undeclared Host is refused (403) on /, login and callback');

  // Forged callback without state cookie is refused.
  const forged = await send('/auth/github/callback?code=x&state=forged', { ...nav, 'sec-fetch-site': 'cross-site' });
  assert.equal(forged.status, 403, `forged callback gave ${forged.status}`);
  assert.equal(cookieLine(forged, '__Host-dsh-github-', '__Host-dsh-github-state='), undefined, 'forged callback set a session');

  // A GitHub user outside DSH_GITHUB_AUTH_ALLOWED_USERS gets 403 and no session.
  signInLogin = 'intruder';
  signInId = 999;
  const refused = await signIn();
  signInLogin = allowedLogin;
  signInId = allowedId;
  assert.equal(refused.status, 403, `non-allowed user gave ${refused.status}`);
  assert.equal(cookieLine(refused, '__Host-dsh-github-', '__Host-dsh-github-state='), undefined, 'non-allowed user got a session');

  // Account id pinning: same login with a different numeric id is refused (403).
  signInId = allowedId + 1;
  const squatted = await signIn();
  signInId = allowedId;
  assert.equal(squatted.status, 403, `mismatched account id gave ${squatted.status}`);
  assert.equal(cookieLine(squatted, '__Host-dsh-github-', '__Host-dsh-github-state='), undefined, 'mismatched account id got a session');
  ok('forged callback, non-allowed user and mismatched account id all refused (403, no session)');

  if (superagent) {
    // Panel API accepts the GitHub session as an owner on the trusted host.
    const panel = { 'x-orchestrator-request': '1', origin: publicUrl };
    const state = await send('/orchestrator/api/state', { ...panel, cookie: session });
    assert.equal(state.status, 200, `panel GET state with GitHub session gave ${state.status}: ${state.body}`);
    assert.equal(JSON.parse(state.body).paused, true, 'a fresh deployment is not paused');
    assert.equal((await send('/orchestrator/api/state', panel)).status, 401, 'panel answered without a session');
    assert.equal(
      (await send('/orchestrator/api/state', { ...panel, cookie: session, origin: 'https://evil.example' })).status,
      403,
      'panel answered a foreign Origin',
    );
    assert.equal(
      (await send('/orchestrator/api/state', { ...panel, cookie: session, origin: 'https://evil.example' }, { host: 'evil.example' })).status,
      403,
      'panel answered an undeclared Host',
    );
    ok('Superagent panel: GitHub session is an owner on the trusted host (200, paused); no session 401, foreign Origin or Host 403');
  }

  // Logout requires same-origin POST (GET is 405, cross-site/foreign Origin is 403),
  // clears the session cookie, 303s to /, and revokes the cookie in memory.
  assert.equal((await send('/auth/github/logout', { ...nav, cookie: session })).status, 405, 'GET /auth/github/logout was not 405');
  assert.equal(
    (await send('/auth/github/logout', { ...nav, 'sec-fetch-site': 'cross-site', origin: 'https://evil.example', cookie: session }, { method: 'POST' })).status,
    403,
    'cross-site POST /auth/github/logout was not 403',
  );
  const logout = await send(
    '/auth/github/logout',
    { ...nav, origin: publicUrl, 'sec-fetch-site': 'same-origin', cookie: session },
    { method: 'POST' },
  );
  assert.equal(logout.status, 303, `POST /auth/github/logout gave ${logout.status}: ${logout.body}`);
  assert.equal(logout.headers.location, '/', 'logout did not redirect to /');
  const sessionName = session.slice(0, session.indexOf('='));
  const cleared = rawCookies(logout).some((c) => {
    const [pair = '', ...attributes] = c.split(';').map((part) => part.trim());
    return pair === `${sessionName}=` && attributes.some((a) => /^Max-Age=0$/iu.test(a));
  });
  assert.ok(cleared, `POST /auth/github/logout did not clear ${sessionName}: ${JSON.stringify(rawCookies(logout))}`);
  assert.equal((await send('/', { ...nav, 'sec-fetch-site': 'same-origin', cookie: session })).status, 401, 'revoked session cookie still worked after logout');
  ok('POST /auth/github/logout clears and revokes the session cookie (GET 405, cross-site 403, replay 401)');
} finally {
  mockGitHub.close();
}
