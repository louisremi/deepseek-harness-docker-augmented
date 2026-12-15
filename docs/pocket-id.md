# Sign in with Pocket ID (OIDC alternative)

> **Looking for the simplest setup?** The recommended way to sign in to DSH
> Software Factory is **"Login with GitHub"**
> ([docs/github-login.md](github-login.md)), which needs only a zero-permission
> GitHub App and no extra container. Use Pocket ID below if you prefer a fully
> self-hosted, passkey-only OIDC provider.

By default you open dsh with the `?token=` link printed in the container logs.
Since 0.2.3, dsh also offers **remote login** at `/`: paste that link, or
request device pairing and approve it from a device that is already signed in
(or scan a QR invitation from Settings → Remote connection). Each of these
still needs the token or a signed-in device.

To sign in from any device on its own (including the installed PWA) through a
real login, run a self-hosted [Pocket ID](https://pocket-id.org) next to dsh.
The bundled [dsh-oidc-login](https://github.com/louisremi/dsh-oidc-login)
plugin sends your browser from `<DSH_OIDC_PUBLIC_URL>/auth/login` to Pocket ID.
Once Pocket ID vouches for you, the plugin gives the browser **its own signed
session cookie**, which dsh accepts through the plugin's authentication
provider. Nothing in dsh is patched, and dsh's own sign-in at `/` keeps
working (use it if Pocket ID is down). The plugin leaves `/` to dsh, so
**bookmark `/auth/login`**.

Pocket ID is passkey-only and needs **no SMTP and no one-time codes**. The
account, the OIDC client and its secret are registered through Pocket ID's own
API, so the only manual step left is the passkey itself — which WebAuthn
requires a human and an authenticator for.

## Setup

From a clone of this repository:

```bash
scripts/pocket-id-setup.sh ./pocket-id     # data dir + three generated secrets
cp .env.pocket-id.example .env             # then edit the URLs, e-mail, uid/gid
docker compose -f compose.yaml -f compose.pocket-id.yaml up -d
docker compose -f compose.yaml -f compose.pocket-id.yaml run --rm pocket-id-bootstrap
```

Reach dsh under the name in `DSH_OIDC_PUBLIC_URL`, and declare that name
with `--trusted-host` (see [Behind a reverse proxy](install.md#behind-a-reverse-proxy)):
since dsh 0.2.3, `/auth/login` answers 403 without it.

**Tailnet only, no public port:** [compose.tsdproxy.yaml](../compose.tsdproxy.yaml)
adds [tsdproxy](https://github.com/almeidapaulopt/tsdproxy) on top of this
overlay, so dsh and Pocket ID are served only on your Tailscale tailnet, each
with its own HTTPS name. The step-by-step guide, with its security model and
troubleshooting, is [tailnet-pocket-id-tsdproxy.md](tailnet-pocket-id-tsdproxy.md).

## The bootstrap

The bootstrap prints one link. Open it, click **Add Passkey**, and you are in
dsh. The link is single use and valid for one hour: the bootstrap asks for a
one-hour code because Pocket ID gives codes of 15 minutes or less (its default)
only 6 characters, which its login page refuses (it requires at least 12). It
is idempotent: re-run it any time for a fresh link (for example after losing a
device), and it reuses the existing account, client and secret. It creates:

- the owner account from `DSH_AUTH_OWNER` / `DSH_OIDC_ALLOWED_EMAILS`, as an
  admin whose e-mail is already verified (Pocket ID only sets that on sign-up,
  so doing it here matters: dsh-oidc-login refuses an identity its provider
  marks unverified);
- the `dsh` OIDC client (confidential, callback
  `https://<DSH_OIDC_PUBLIC_URL>/auth/callback`, **All Users**), so no client
  ID has to be copied anywhere — `compose.pocket-id.yaml` sets it to `dsh`.
  Its launch URL is `https://<DSH_OIDC_PUBLIC_URL>/auth/login`, so dsh appears
  on Pocket ID's **My Apps** page (without one, Pocket ID hides the client).
  A client created by an earlier bootstrap gets the launch URL on the next
  run; one whose launch URL was set to something else is left alone, with a
  warning;
- that client's secret, from `pocket-id/secrets/dsh_oidc_client_secret`, a
  file `scripts/pocket-id-setup.sh` generated. Pocket ID only keeps its hash.

How it talks to Pocket ID: `STATIC_API_KEY_FILE` gives Pocket ID a fixed admin
API key (`pocket_id/secrets/pocket_id_api_key`). Only the `pocket-id-bootstrap`
one-shot container mounts it — never the dsh container, whose agent runs with
your authority. The bootstrap uses the dsh image itself (`curl` and `jq` are
already there), so there is no extra image to trust.

Keep a second device (or a hardware key) enrolled as a backup passkey: **there
is no password and no recovery e-mail**, so losing every passkey locks you out
of Pocket ID (the dsh token link still gets you into dsh).

## What the overlay enforces


| Setting | Value | Why |
| --- | --- | --- |
| `ALLOW_USER_SIGNUPS` | `disabled` | only the admin creates accounts; no public sign-up |
| `EMAILS_VERIFIED` | `true` | dsh-oidc-login refuses an identity its provider marks unverified, and Pocket ID defaults this to `false` |
| `ANALYTICS_DISABLED`, `VERSION_CHECK_DISABLED` | `true` | no telemetry, no GitHub update checks |
| `TRUST_PROXY` | `true` | TLS is terminated in front of the container |
| `ENCRYPTION_KEY_FILE` | Docker secret | the key never appears in the environment or the compose file |
| container | `read_only`, `cap_drop: ALL`, `no-new-privileges`, loopback port | same posture as the dsh container |

## Signing out

The plugin's own **Sign out** row sits at the end of
**Settings → General** and links to `/auth/logout` (it appears only when the
plugin is configured). dsh has no server-side session store, so that clears
this browser's cookie only.

## Notes from a real deployment

Each of these cost us a debugging session:

- **Finish the passkey before leaving `/setup`.** Pocket ID closes the setup
  page as soon as the first account exists. If the passkey step fails (for
  example in a browser without a platform authenticator, such as the in-app
  noVNC desktop), you are left with an account that cannot authenticate, and
  the fix is to stop the container, move `data/` aside and start over — or use
  the bootstrap service, which creates the account and prints a login link
  instead of the setup form.
- **`EMAILS_VERIFIED` only covers sign-ups.** The account created at `/setup`
  keeps `email_verified: false` until the address is ticked in
  **Administration → Users**; the bootstrap sets `emailVerified: true` itself.
  The plugin refuses an identity its provider marks unverified
  (`… is not verified by the provider`), and
  `DSH_OIDC_REQUIRE_VERIFIED_EMAIL=0` relaxes that check.
- **Container user:** the overlay runs Pocket ID as `DSH_AUTH_UID:DSH_AUTH_GID`
  (99:100 on Unraid). Starting it as root instead makes the image entrypoint
  create a user and `su-exec` into it, which `cap_drop: ALL` refuses
  (`su-exec: setgroups(100): Operation not permitted`).
- **Replacing the proxy's container:** if you swap the container behind a
  tsdproxy name, tsdproxy may keep the old proxy stopped. `docker restart
  tsdproxy` makes it re-scan; the node keeps its address and approval.
- **Unraid:** keep Pocket ID's `data` directory off `/mnt/user` (shfs/FUSE);
  use `DSH_AUTH_DATA_DIR=/mnt/cache/appdata/pocket-id/data`. The `secrets`
  directory is fine on the share.
- **tsdproxy** provisions one Tailscale node per proxied service (complete
  setup: [tailnet-pocket-id-tsdproxy.md](tailnet-pocket-id-tsdproxy.md)).
  With a reusable auth key (`authKeyFile`) nodes join on their own; without
  one, the first start of the proxy prints a one-time approval link in
  `docker logs tsdproxy` (`https://login.tailscale.com/a/…`): open it, or the
  name never resolves. If no web port is published, set
  `tryDockerInternalNetwork: true`, or tsdproxy dials `host.docker.internal`
  and answers 502. Note the node's address (`tailscale status | grep <proxy name>`); dsh has no
  MagicDNS in its container, so it must reach the name explicitly:

  ```yaml
  extra_hosts:
    - "id.example.com:<proxy node tailnet IP>"
  ```

  The address is stable while the node key survives (tsdproxy keeps its state
  in `/data`); if the node is ever deleted and re-approved, update it.
- dsh has no server-side session store: logout clears the current browser's
  cookie only. To revoke every dsh session, delete the
  `client-connection/browser-session` entry from `/home/node/.dsh/.credentials.yaml`
  and restart the container.
- The noVNC port 6080 has no authentication of its own: never publish it.
- An existing `web` profile (created by an earlier image) does not get the
  plugin automatically; the container logs print the
  `dsh plugin --profile web add @louisremi/dsh-oidc-login@<version>` command
  (see [Updating](install.md#updating)).
