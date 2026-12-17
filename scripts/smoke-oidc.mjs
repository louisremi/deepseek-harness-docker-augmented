// In-container check of a real OIDC sign-in through the seeded
// @louisremi/dsh-oidc-login, run by scripts/smoke.sh through
// `docker exec -i ... node`:
//
//   node --input-type=module - < scripts/smoke-oidc.mjs
//
// It starts a mock OpenID Provider on 127.0.0.1:${OIDC_PROVIDER_PORT} (the
// container's own loopback: dsh-oidc-login accepts an http: issuer only there;
// Pocket ID itself is passkey-only, which plain HTTP cannot drive), then walks
// the browser's authorization-code flow against dsh on 127.0.0.1:${DSH_PORT}
// under the public name ${OIDC_PUBLIC_HOST}, which the container must declare
// with --trusted-host and DSH_OIDC_PUBLIC_URL. With SUPERAGENT=1 it also
// checks that the OIDC session is an owner for the Superagent panel API,
// reached through that name as a reverse proxy would (DSH_SUPERAGENT_TRUSTED_HOSTS).
//
// Prints one line per check; exits non-zero on the first failure. Pure node:
// nothing is imported from the image, nothing is written to disk.
import assert from 'node:assert/strict';
import { createHash, generateKeyPairSync, randomBytes, sign } from 'node:crypto';
import { createServer, request } from 'node:http';

const providerPort = Number(process.env.OIDC_PROVIDER_PORT ?? 39999);
const dshPort = Number(process.env.DSH_PORT ?? 3080);
const publicHost = process.env.OIDC_PUBLIC_HOST ?? 'dsh.smoke.test';
const clientId = process.env.OIDC_CLIENT_ID ?? 'dsh';
const clientSecret = process.env.OIDC_CLIENT_SECRET ?? 'smoke-secret';
const allowedEmail = process.env.OIDC_ALLOWED_EMAIL ?? 'owner@example.com';
const superagent = process.env.SUPERAGENT === '1';
const issuer = `http://127.0.0.1:${providerPort}`;

const ok = (message) => console.log(`ok   oidc: ${message}`);

// ---- mock OpenID Provider (discovery, jwks, token, userinfo) ----------------
const { privateKey, publicKey } = generateKeyPairSync('rsa', { modulusLength: 2048 });
const grants = new Map(); // code -> { nonce, challenge, redirectUri, email, emailVerified }
const tokens = new Map(); // access token -> { email, emailVerified }
let signInEmail = allowedEmail;
let signInEmailVerified = true;

const b64url = (value) => Buffer.from(JSON.stringify(value)).toString('base64url');
function idToken(claims) {
  const head = b64url({ alg: 'RS256', kid: 'smoke', typ: 'JWT' });
  const body = b64url(claims);
  return `${head}.${body}.${sign('sha256', Buffer.from(`${head}.${body}`), privateKey).toString('base64url')}`;
}

const provider = createServer(async (req, res) => {
  const json = (status, body) => res.writeHead(status, { 'content-type': 'application/json' }).end(JSON.stringify(body));
  const url = new URL(req.url ?? '/', issuer);
  try {
    switch (url.pathname) {
      case '/.well-known/openid-configuration':
        return json(200, {
          issuer,
          authorization_endpoint: `${issuer}/authorize`,
          token_endpoint: `${issuer}/token`,
          userinfo_endpoint: `${issuer}/userinfo`,
          jwks_uri: `${issuer}/jwks`,
        });
      case '/jwks':
        return json(200, { keys: [{ ...publicKey.export({ format: 'jwk' }), kid: 'smoke', use: 'sig', alg: 'RS256' }] });
      case '/token': {
        let raw = '';
        for await (const chunk of req) raw += chunk;
        const form = new URLSearchParams(raw);
        const basic = Buffer.from((req.headers.authorization ?? '').replace(/^Basic /u, ''), 'base64').toString();
        if (basic !== `${encodeURIComponent(clientId)}:${encodeURIComponent(clientSecret)}`) return json(401, { error: 'invalid_client' });
        const grant = grants.get(form.get('code') ?? '');
        grants.delete(form.get('code') ?? '');
        if (!grant || grant.redirectUri !== form.get('redirect_uri')) return json(400, { error: 'invalid_grant' });
        const challenge = createHash('sha256').update(form.get('code_verifier') ?? '').digest('base64url');
        if (challenge !== grant.challenge) return json(400, { error: 'invalid_grant', error_description: 'pkce' });
        const now = Math.floor(Date.now() / 1000);
        const access = randomBytes(16).toString('hex');
        tokens.set(access, { email: grant.email, emailVerified: grant.emailVerified });
        return json(200, {
          access_token: access,
          token_type: 'Bearer',
          id_token: idToken({ iss: issuer, sub: grant.email, aud: clientId, exp: now + 300, iat: now, nonce: grant.nonce }),
        });
      }
      case '/userinfo': {
        const user = tokens.get((req.headers.authorization ?? '').replace(/^Bearer /u, ''));
        if (user === undefined) return json(401, { error: 'invalid_token' });
        return json(200, { sub: user.email, email: user.email, email_verified: user.emailVerified });
      }
      default:
        return res.writeHead(404).end();
    }
  } catch (error) {
    return json(500, { error: String(error) });
  }
});

/** The user approves the sign-in at the provider: the callback URL the browser is sent back to. */
function approve(authorizeUrl) {
  const url = new URL(authorizeUrl);
  assert.equal(`${url.origin}${url.pathname}`, `${issuer}/authorize`, 'redirected to the provider');
  assert.equal(url.searchParams.get('client_id'), clientId);
  assert.equal(url.searchParams.get('code_challenge_method'), 'S256');
  const code = randomBytes(16).toString('hex');
  grants.set(code, {
    nonce: url.searchParams.get('nonce') ?? '',
    challenge: url.searchParams.get('code_challenge') ?? '',
    redirectUri: url.searchParams.get('redirect_uri') ?? '',
    email: signInEmail,
    emailVerified: signInEmailVerified,
  });
  const back = new URL(url.searchParams.get('redirect_uri') ?? '');
  back.searchParams.set('code', code);
  back.searchParams.set('state', url.searchParams.get('state') ?? '');
  return back;
}

// ---- the browser -------------------------------------------------------------
// node:http rather than fetch: fetch can set neither Host nor Sec-Fetch-Mode.
const nav = { accept: 'text/html', 'sec-fetch-mode': 'navigate', 'sec-fetch-dest': 'document', 'sec-fetch-site': 'none' };
function get(path, headers = {}, host = publicHost) {
  return new Promise((resolve, reject) => {
    const req = request({ host: '127.0.0.1', port: dshPort, path, headers: { host, ...headers } }, (res) => {
      let body = '';
      res.setEncoding('utf8');
      res.on('data', (chunk) => { body += chunk; });
      res.on('end', () => resolve({ status: res.statusCode ?? 0, headers: res.headers, body }));
    });
    req.on('error', reject);
    req.end();
  });
}
const cookies = (res) => [res.headers['set-cookie'] ?? []].flat().map((c) => c.split(';')[0] ?? '');
const cookie = (res, prefix, except) =>
  cookies(res).find((c) => c.startsWith(prefix) && !(except && c.startsWith(except)) && !c.endsWith('='));

async function signIn() {
  const login = await get('/auth/login', nav);
  assert.equal(login.status, 302, `/auth/login gave ${login.status}: ${login.body}`);
  const state = cookie(login, 'dsh-oidc-state=');
  assert.ok(state, '/auth/login set no state cookie');
  const back = approve(String(login.headers.location ?? ''));
  assert.equal(back.host, publicHost, 'redirect_uri is under the public name');
  // Returning from an OIDC provider on another origin is a cross-site top-level
  // navigation: exercises patch-dsh-fence.mjs together with dsh-oidc-login.
  return get(`${back.pathname}${back.search}`, { ...nav, 'sec-fetch-site': 'cross-site', cookie: state });
}

await new Promise((resolve) => provider.listen(providerPort, '127.0.0.1', resolve));
try {
  // An allowed account: dsh-oidc-login hands the browser its session cookie.
  const done = await signIn();
  assert.equal(done.status, 303, `callback gave ${done.status}: ${done.body}`);
  assert.equal(done.headers.location, '/');
  const session = cookie(done, 'dsh-oidc-', 'dsh-oidc-state=');
  assert.ok(session, 'callback set no session cookie');
  assert.equal(cookie(done, 'dsh-auth-'), undefined, 'the launch token was not involved');
  ok(`${allowedEmail} signed in through the provider (302 to the provider, 303 back with a session cookie)`);

  // dsh itself accepts the session (the plugin's authentication provider).
  const index = await get('/', { ...nav, cookie: session });
  assert.equal(index.status, 200, `signed-in GET / gave ${index.status}`);
  assert.doesNotMatch(index.body, /dsh-device-pairing/u, 'signed-in GET / still shows the sign-in page');
  assert.notEqual((await get('/api/download.file', { cookie: session })).status, 401, 'dsh /api refuses the OIDC session');
  assert.equal((await get('/api/download.file')).status, 401, 'dsh /api answers without a session');
  ok('dsh accepts the OIDC session: / is the app (200), /api is no longer 401');

  // The session is bound to the public name: dsh's Host fence refuses any other.
  assert.equal((await get('/', { ...nav, cookie: session }, 'evil.example')).status, 403, 'an undeclared Host was not refused');
  ok('an undeclared Host is refused (403), session or not');

  // An account outside DSH_OIDC_ALLOWED_EMAILS gets no session.
  signInEmail = 'intruder@example.com';
  const refused = await signIn();
  signInEmail = allowedEmail;
  assert.equal(refused.status, 403, `a non-allowed e-mail gave ${refused.status}`);
  assert.equal(cookie(refused, 'dsh-oidc-', 'dsh-oidc-state='), undefined, 'a non-allowed e-mail got a session');
  ok('an e-mail outside DSH_OIDC_ALLOWED_EMAILS is refused (403, no session)');

  // An allowed e-mail whose provider marks email_verified=false is refused.
  signInEmailVerified = false;
  const unverified = await signIn();
  signInEmailVerified = true;
  assert.equal(unverified.status, 403, `an unverified e-mail gave ${unverified.status}`);
  assert.equal(cookie(unverified, 'dsh-oidc-', 'dsh-oidc-state='), undefined, 'an unverified e-mail got a session');
  ok('an e-mail with email_verified=false is refused (403, no session)');

  if (superagent) {
    // The panel API answers only an owner, same-origin, on a host it trusts:
    // here the public name, as behind a reverse proxy. It is served over plain
    // HTTP, so smoke.sh lists it as http://<name> in DSH_SUPERAGENT_TRUSTED_HOSTS.
    const panel = { 'x-orchestrator-request': '1', origin: `http://${publicHost}` };
    const state = await get('/orchestrator/api/state', { ...panel, cookie: session });
    assert.equal(state.status, 200, `panel GET state with the OIDC session gave ${state.status}: ${state.body}`);
    assert.equal(JSON.parse(state.body).paused, true, 'a fresh deployment is not paused');
    assert.equal((await get('/orchestrator/api/state', panel)).status, 401, 'panel answered without a session');
    assert.equal(
      (await get('/orchestrator/api/state', { ...panel, cookie: session, origin: 'http://evil.example' })).status,
      403,
      'panel answered a foreign Origin',
    );
    assert.equal(
      (await get('/orchestrator/api/state', { ...panel, cookie: session, origin: 'http://evil.example' }, 'evil.example')).status,
      403,
      'panel answered an undeclared Host',
    );
    ok('Superagent panel: the OIDC session is an owner on the trusted host (200, paused); no session 401, foreign Origin or Host 403');
  }

  // /auth/logout clears the browser's OIDC session cookie: that very cookie
  // (by name) set empty with Max-Age=0. Another cookie expiring, such as the
  // state cookie or dsh's own, does not count.
  const logout = await get('/auth/logout', { ...nav, cookie: session });
  assert.ok(logout.status === 302 || logout.status === 303 || logout.status === 200, `/auth/logout gave ${logout.status}`);
  const sessionName = session.slice(0, session.indexOf('='));
  const cleared = [logout.headers['set-cookie'] ?? []].flat().some((c) => {
    const [pair = '', ...attributes] = c.split(';').map((part) => part.trim());
    return pair === `${sessionName}=` && attributes.some((a) => /^Max-Age=0$/iu.test(a));
  });
  assert.ok(cleared, `/auth/logout did not clear the session cookie ${sessionName}: ${JSON.stringify(logout.headers['set-cookie'])}`);
  ok('/auth/logout clears the OIDC session cookie');
} finally {
  provider.close();
}
