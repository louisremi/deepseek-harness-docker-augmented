# Sign in with GitHub

By default you open dsh with the `?token=` link printed in the container logs,
or approve a device through dsh's built-in pairing/QR flow at `/`. Each of
those still needs the token or a device that is already signed in.

The recommended way to sign in to **DSH Software Factory** from any browser or
phone — across every variant, personal Harness and Superagent alike — is the
bundled [@louisremi/dsh-github-login](https://github.com/louisremi/dsh-github-login)
plugin. It puts a **"Login with GitHub"** button on `/` backed by a
**zero-permission GitHub App** (OAuth 2.0 + PKCE `S256`) and an explicit
allowlist of GitHub accounts. No extra sidecar container is required.

- **Zero repository permissions, no installation, no private key.** The GitHub
  App only needs its `Client ID` and a `Client Secret`. The OAuth access token
  is used once to call `GET /user`, then revoked at GitHub
  (`DELETE /applications/{client_id}/token`).
- **Native sign-in stays intact.** The `401` sign-in page on `/` links to
  `/?login=native`, and launch-token links (`/?token=`), QR invitations
  (`/?login=qr`) and loopback healthchecks keep working untouched.
- **Inert until configured.** The plugin ships enabled in every variant and
  does nothing until `DSH_GITHUB_AUTH_CLIENT_ID` is set. Any invalid
  configuration (empty allowlist, conflicting secret vars, missing secret file)
  **fails closed**.

If you prefer a fully self-hosted, passkey-only identity provider instead of
GitHub, [@louisremi/dsh-oidc-login](https://github.com/louisremi/dsh-oidc-login)
also ships enabled in every variant — see [Sign in with Pocket ID](pocket-id.md).

## 1. Create a zero-permission GitHub App

1. Open **GitHub → Settings → Developer settings → GitHub Apps → New GitHub
   App** (or your organization's Developer settings).
2. Fill in:
   - **GitHub App name**: any unique name (for example `my-dsh-login`).
   - **Homepage URL**: your `DSH_GITHUB_AUTH_PUBLIC_URL` (for example
     `https://dsh.example.com`).
   - **Redirect URI** (under *Identifying and authorizing users*; older
     GitHub screens and API docs call it the callback URL):
     `<DSH_GITHUB_AUTH_PUBLIC_URL>/auth/github/callback` (for example
     `https://dsh.example.com/auth/github/callback`). Leave **Allow wildcard
     matching** unticked.
   - **Webhook**: uncheck **Active** (no webhook is used).
   - **Permissions**: leave **all** Repository, Organization and Account
     permissions at **No access**.
   - **Where can this GitHub App be installed?** (last field): choose **Any
     account** as soon as anybody other than the app's owner will sign in
     (every Superagent with several owners). With *Only on this account*,
     GitHub refuses other accounts at its authorize step. This does not open
     access: the app is never installed, and `DSH_GITHUB_AUTH_ALLOWED_USERS`
     decides who gets in. *Only on this account* is enough when the owner is
     the only person who signs in.
   - Leave the other boxes of that section at their defaults: **Expire user
     authorization tokens** (the plugin uses the token once, then revokes it),
     **Request user authorization (OAuth) during installation**, **Enable
     Device Flow** and **Setup URL**.
3. Create the app. Do **not** generate a private key and do **not** install the
   app on any account or repository.
4. Copy the **Client ID** and click **Generate a new client secret** to create
   a **Client Secret**.

## 2. Configure Docker Compose

[compose.yaml](../compose.yaml) passes the `DSH_GITHUB_AUTH_*` variables
through to the container:

| Variable | Required | Meaning |
| --- | --- | --- |
| `DSH_GITHUB_AUTH_CLIENT_ID` | yes | GitHub App Client ID. Empty or unset leaves the plugin inert. |
| `DSH_GITHUB_AUTH_CLIENT_SECRET_FILE` | yes¹ | Path to a file holding the Client Secret (recommended: Docker secret). |
| `DSH_GITHUB_AUTH_CLIENT_SECRET` | yes¹ | Inline fallback (removed from `process.env` at startup so agent subprocesses never inherit it). |
| `DSH_GITHUB_AUTH_PUBLIC_URL` | yes | External origin as browsers see dsh, e.g. `https://dsh.example.com` (no path, query, fragment or trailing slash). |
| `DSH_GITHUB_AUTH_ALLOWED_USERS` | yes | Comma- or whitespace-separated GitHub logins (case-insensitive), best pinned as `login:id` (see below). Empty fails closed. |
| `DSH_GITHUB_AUTH_SESSION_DAYS` | no | Session lifetime in whole days (`1`–`365`, default `7`). |

¹ Set **either** `DSH_GITHUB_AUTH_CLIENT_SECRET_FILE` **or**
`DSH_GITHUB_AUTH_CLIENT_SECRET`, not both. Setting both non-empty values fails
closed.

### Personal Harness (`compose.yaml`)

Store the client secret in a file (`chmod 600 ./secrets/dsh_github_client_secret`)
and mount it in a `compose.override.yaml` alongside `--trusted-host` (required
behind a reverse proxy; see [Behind a reverse proxy](install.md#behind-a-reverse-proxy)):

```yaml
services:
  deepseek-harness:
    command:
      - web
      - --patch
      - /opt/deepseek-harness/plugins/dsh-always-on/cordis.patch.yml
      - --patch
      - /opt/deepseek-harness/web.cordis.patch.yml
      - --no-open
      - --trusted-host
      - dsh.example.com
    secrets:
      - dsh_github_client_secret
    environment:
      DSH_GITHUB_AUTH_CLIENT_ID: Iv23li...
      DSH_GITHUB_AUTH_CLIENT_SECRET_FILE: /run/secrets/dsh_github_client_secret
      DSH_GITHUB_AUTH_PUBLIC_URL: https://dsh.example.com
      DSH_GITHUB_AUTH_ALLOWED_USERS: your-login:123456
secrets:
  dsh_github_client_secret:
    file: ./secrets/dsh_github_client_secret
```

### Superagent variant (`compose.superagent.yaml`)

Everyone on `DSH_GITHUB_AUTH_ALLOWED_USERS` is an **owner**: a signed-in
user reaches the panel API and dsh's agent shells. Name owners explicitly
there (pinned as `login:id`, recommended below); an empty list lets nobody in.

To keep the config short, a **fresh** Superagent state is seeded with that
list as the GitHub Source's allowed senders (the accounts whose requests the
agent acts on), when `DSH_GITHUB_AUTH_CLIENT_ID` is set and neither
`DSH_SUPERAGENT_GITHUB_ALLOWED` nor `DSH_SUPERAGENT_SEED_FILE` is. Owners can
already do more than request work, so this grants nothing new. A pinned
`login:id` entry stays pinned there (the Superagent checks the numeric id too);
logins must be unique in the list, or the Superagent refuses to start. With
`DSH_SUPERAGENT_GITHUB_REPOSITORY` set, this enables the GitHub Source and
starts unpaused, as any allowed sender does; set `DSH_SUPERAGENT_GITHUB_ALLOWED`
yourself to choose another list. That list is used exactly as written, so
only the seeded copy keeps its pins automatically: write the entries of an
explicit list as `login:id` too (as in `.env.superagent.example`), or they stay
plain logins in the Superagent panel's GitHub allowed senders while the
sign-in list is pinned. It only seeds: later edits to either list do
not follow the other (removing an owner from `DSH_GITHUB_AUTH_ALLOWED_USERS`
and restarting revokes their sign-in session, as below, but does not remove
them from an already-seeded Superagent's allowed senders — edit the
Superagent panel too).

Put the client secret in `compose.superagent.secrets.yaml` (git-ignored; see
[Declarative setup](superagent.md#declarative-setup-from-docker-compose)), set
`DSH_GITHUB_AUTH_CLIENT_ID` and `DSH_GITHUB_AUTH_PUBLIC_URL` in
`.env.superagent`, and declare your public hostname in **both**
`DSH_SUPERAGENT_TRUSTED_HOSTS` (for the Superagent panel API) and
`--trusted-host` in `command:` (for dsh's Host fence).

If you also layer [compose.superagent-egress.yaml](../compose.superagent-egress.yaml),
[superagent/egress-allowlist.txt](../superagent/egress-allowlist.txt) already
allows `github.com` and `api.github.com` and sets `NODE_USE_ENV_PROXY=1`, so
the OAuth token exchange, `/user` lookup and token revocation work through the
egress proxy with no extra allowlist entries.

## 3. Pin logins to GitHub account IDs (`login:id`)

A GitHub username can be renamed, and someone else can later register the freed
login. Pin each entry in `DSH_GITHUB_AUTH_ALLOWED_USERS` as `login:id` (for
example `octocat:583231`): a pinned entry only admits that exact numeric GitHub
account ID, both at sign-in and on every subsequent request. Unpinned logins
still work, and the plugin logs a startup warning for them.

To find an account's numeric ID, either:

- sign in once and check the container logs (`octocat (id 583231) signed in; pin this account with octocat:583231`), or
- open `https://api.github.com/users/<login>` and read the `"id"` field.

## Reverse proxy & cookies

1. Terminate TLS at your reverse proxy (Caddy, Nginx, Traefik, Cloudflare
   Tunnel, Tailscale, …) and set `DSH_GITHUB_AUTH_PUBLIC_URL` to the `https://`
   origin.
2. Preserve the `Host` header from the client and pass `--trusted-host <host>`
   to `dsh web` (matching `DSH_GITHUB_AUTH_PUBLIC_URL`, plus
   `DSH_SUPERAGENT_TRUSTED_HOSTS` on the `superagent` variant).
3. On an `https:` `DSH_GITHUB_AUTH_PUBLIC_URL`, the plugin sets
   `__Host-dsh-github-<hash>` and `__Host-dsh-github-state` cookies with
   `Path=/; HttpOnly; SameSite=Lax; Secure`. On an `http:` origin, it omits
   `__Host-` and `Secure` (`dsh-github-<hash>` on `Path=/`, `dsh-github-state`
   on `Path=/auth/github`).
4. Keep container healthchecks aimed at loopback (`http://127.0.0.1:3080/`):
   requests to hosts other than `DSH_GITHUB_AUTH_PUBLIC_URL` bypass the GitHub
   sign-in hook and get dsh's native `401`.
5. On a successful OAuth callback (`GET /auth/github/callback`), the plugin
   returns `200` with `<meta http-equiv="refresh" content="0;url=/">` rather
   than a `303` redirect, so the browser's follow-up load of `/` is same-origin
   instead of carrying GitHub's cross-site navigation into dsh's request fence.

## Signing out & revoking access

- **Sign out one browser:** open **Settings → General** and click **Sign out**
  (which submits a same-origin `POST /auth/github/logout`; `GET`/`HEAD` return
  `405`). This disposes that session's dsh Peer, revokes the cookie in memory
  until its expiry, clears `[__Host-]dsh-github-*`, `dsh-auth-*` and
  `dsh-remote-*` cookies, and redirects (`303`) to `/`. Note that in-memory
  revocations do not survive a container restart.
- **Revoke one user:** remove their entry from `DSH_GITHUB_AUTH_ALLOWED_USERS`
  and restart the container — the allowlist is re-checked on every request.
- **Revoke all GitHub sessions:** remove the `github-login/browser-session`
  entry from `/home/node/.dsh/.credentials.yaml` and restart the container.

## Existing Harness homes

An existing `web` profile (created by an earlier image) is never modified
automatically. The container logs print the exact command to add the plugin
(see [Updating](install.md#updating)):

```bash
docker compose exec deepseek-harness dsh plugin --profile web add @louisremi/dsh-github-login@<version>
```
