# Secure deployment: dsh + Pocket ID + tsdproxy, tailnet only

This guide deploys dsh with passkey sign-in, reachable only from your
[Tailscale](https://tailscale.com) tailnet over HTTPS, with no port open to the
internet. It combines three compose files from this repository:

| File | Adds |
| --- | --- |
| [compose.yaml](../compose.yaml) | dsh, hardened (read-only root, `cap_drop: ALL`, `no-new-privileges`) |
| [compose.pocket-id.yaml](../compose.pocket-id.yaml) | [Pocket ID](https://pocket-id.org), a passkey-only OIDC provider, and the one-shot `pocket-id-bootstrap` |
| [compose.tsdproxy.yaml](../compose.tsdproxy.yaml) | [tsdproxy](https://github.com/almeidapaulopt/tsdproxy), which gives each service its own tailnet machine and HTTPS certificate |

The result:

| URL | Service |
| --- | --- |
| `https://dsh.<tailnet>.ts.net/auth/login` | dsh (sign in with your passkey; bookmark this URL) |
| `https://auth.<tailnet>.ts.net` | Pocket ID (passkeys, **My Apps**) |

`<tailnet>` is your tailnet's DNS name, such as `tail1234ab`. The machine
names `dsh` and `auth` are the defaults; `TSDPROXY_DSH_NAME` and
`TSDPROXY_AUTH_NAME` change them.

## Security model

- **No public port.** Pocket ID and dsh's web port are not published at all;
  tsdproxy reaches them on the compose network and serves them only on the
  tailnet. Who can reach them is decided by your tailnet's access controls.
- **Two factors in practice:** being on your tailnet, then a passkey. Only the
  e-mails in `DSH_OIDC_ALLOWED_EMAILS` are let in by dsh, and Pocket ID has no
  sign-up and no password.
- **noVNC (6080) has no authentication.** It stays on `127.0.0.1` of the host
  and is never proxied. Reach it with an SSH tunnel:
  `ssh -L 6080:127.0.0.1:6080 <host>`.
- **The Pocket ID admin API key** is mounted only into the one-shot
  `pocket-id-bootstrap` container, never into dsh, whose agent runs with your
  authority.
- **tsdproxy holds the Docker socket**, which is root-equivalent on the host:
  run this on a host you trust tsdproxy with, and keep its image pinned (the
  overlay pins `2.3.4` by digest; Renovate keeps it on 2.x).
- **tsdproxy's dashboard must stay on its loopback.** In Docker, tsdproxy
  treats every request from a private address as an admin, with no token or
  Tailscale identity. Any container that reaches port 8080, dsh and the
  superagent included, could pause or restart every proxy (Pocket ID's too,
  which locks everyone out) and list their internal targets. tsdproxy has no
  option to turn the dashboard off, and in Docker it rewrites
  `http.hostname: 127.0.0.1` to `0.0.0.0`. So
  [tsdproxy/tsdproxy.yaml](../tsdproxy/tsdproxy.yaml) sets
  `http.hostname: localhost`, which it does not rewrite. Keep that value if
  you copy the file. CI runs `scripts/smoke-tsdproxy.sh` on every tsdproxy
  bump to check that port 8080 still refuses connections from outside the
  container. If you run a tsdproxy version this repository has not tested,
  check it yourself: from another container on its network,
  `curl http://tsdproxy:8080/` must fail to connect.

## Prerequisites

1. **A Linux host on your tailnet**, running Tailscale. This is required, not
   just convenient: containers have no MagicDNS, so dsh reaches Pocket ID by
   its tailnet IP, routed through the host's Tailscale.
2. **Docker with Compose ≥ 2.24** (the overlay uses `!reset` and `!override`).
   On Ubuntu: `sudo apt install docker.io docker-compose-v2`.
3. **Landlock** in the host kernel (`cat /sys/kernel/security/lsm` lists
   `landlock`). Without it, also add `compose.bwrap.yaml` (see
   [Hosts without Landlock](install.md#hosts-without-landlock)).
4. **In the Tailscale admin console:**
   - DNS: **MagicDNS** and **HTTPS Certificates** enabled. tsdproxy needs both
     for `https://<name>.<tailnet>.ts.net`.
   - Settings → Keys: a **reusable, non-ephemeral** auth key. tsdproxy
     registers one machine per service with it. (An ephemeral key would make
     the machines, and their IPs, disappear on restart.)

## 1. Secrets and configuration

From a checkout of this repository on the host, as the user that will own the
files (its uid/gid go into `.env`):

```bash
scripts/pocket-id-setup.sh ./pocket-id   # data dir + three generated secrets, mode 600

# The tsdproxy auth key, typed or pasted, never in shell history or git:
( umask 077; cat > tsdproxy/authkey )    # paste the key, Enter, Ctrl-D

cp .env.pocket-id.example .env
```

Edit `.env`:

```bash
DSH_AUTH_DIR=./pocket-id
DSH_AUTH_DATA_DIR=./pocket-id/data
DSH_AUTH_UID=1000                         # `id -u` / `id -g` of the file owner
DSH_AUTH_GID=1000
DSH_AUTH_PUBLIC_URL=https://auth.<tailnet>.ts.net
DSH_AUTH_OWNER=<username>
DSH_OIDC_PUBLIC_URL=https://dsh.<tailnet>.ts.net
DSH_OIDC_ALLOWED_EMAILS=<your e-mail>
POCKET_ID_HOST=auth.<tailnet>.ts.net
POCKET_ID_ADDRESS=127.0.0.1               # placeholder, set in step 2
DSH_TRUSTED_HOST=dsh.<tailnet>.ts.net
COMPOSE_FILE=compose.yaml:compose.pocket-id.yaml:compose.tsdproxy.yaml
```

`COMPOSE_FILE` makes a plain `docker compose …` use all three files. Your
tailnet's name is in the admin console (DNS page), or on any machine:
`tailscale status --json | jq -r .MagicDNSSuffix`.

[tsdproxy/tsdproxy.yaml](../tsdproxy/tsdproxy.yaml) needs no change.

## 2. Start Pocket ID and its tailnet machine

dsh must know the tailnet IP of the `auth` machine, which only exists once
tsdproxy has registered it. Start the two first:

```bash
docker compose up -d tsdproxy pocket-id
docker compose logs -f tsdproxy          # wait for "TLS certificate generated" for auth
tailscale status | grep -w auth          # e.g. 100.101.102.103  auth  …
```

Put that IP in `POCKET_ID_ADDRESS` in `.env`. It stays the same as long as
tsdproxy keeps its state (the `tsdproxy-data` volume).

## 3. Start dsh and register the account

```bash
docker compose up -d
docker compose run --rm pocket-id-bootstrap
```

The bootstrap creates your admin account (e-mail already verified), the `dsh`
OIDC client with its secret and launch URL, and prints a one-time link:

1. Open it from a device on your tailnet. It is single use and valid for one
   hour; re-run the bootstrap for a new one.
2. Click **Add Passkey**. Add a second one (another device, or a hardware key):
   there is no password and no recovery e-mail.
3. Open `https://dsh.<tailnet>.ts.net/auth/login` and sign in. dsh also shows
   up on Pocket ID's **My Apps** page.

Then configure your model provider (DeepSeek API key) in dsh: the image ships
none.

## 4. Verify

```bash
docker compose ps                        # all services healthy
tailscale status | grep -wE 'auth|dsh'   # both machines present

# From any device on the tailnet:
curl -s -o /dev/null -w '%{http_code}\n' https://auth.<tailnet>.ts.net/.well-known/openid-configuration  # 200
curl -s -o /dev/null -w '%{http_code}\n' https://dsh.<tailnet>.ts.net/                                   # 401 until signed in

# dsh can reach its issuer (it fetches discovery and tokens server-side):
docker compose exec deepseek-harness curl -s https://auth.<tailnet>.ts.net/.well-known/openid-configuration | head -c 80; echo

# Nothing new listens publicly (expect only what you already had, e.g. SSH;
# 127.0.0.1:6080 is noVNC):
sudo ss -tlnp
```

## Troubleshooting

Each of these came up in a real deployment.

- **tsdproxy restarts in a loop with `field dashboard not found in type
  config.config`.** tsdproxy 2.x refuses unknown keys; the documentation site
  already shows options for 3.x. Keep to the keys in
  [tsdproxy/tsdproxy.yaml](../tsdproxy/tsdproxy.yaml).
- **HTTP 502, and tsdproxy logs `dial tcp 172.17.0.1:<port>: connect:
  connection refused` with `url=http://host.docker.internal:<port>`.**
  tsdproxy is dialling the published host port, which doesn't exist (or is
  bound to loopback). `tryDockerInternalNetwork: true` makes it use the
  container's address on the shared network; the log then says
  `Successfully connected using internal ip and internal port`.
- **The login page refuses the code: it must be at least 12 characters.** An
  older bootstrap asked for a 15-minute code, which Pocket ID makes 6
  characters long. Update this repository, or get a working link from Pocket
  ID directly:
  `docker compose exec pocket-id /app/pocket-id one-time-access-token <username>`.
- **dsh is missing from My Apps.** Pocket ID lists a client there only when it
  has a launch URL. Re-run the bootstrap (it sets
  `https://dsh.<tailnet>.ts.net/auth/login` when none is set), or set it in
  Administration → OIDC Clients → dsh. Not the Pocket ID URL: the launch URL is
  where the tile sends you.
- **`/auth/login` answers 403.** The name in the address bar must equal
  `DSH_TRUSTED_HOST`.
- **Sign-in fails after the `auth` machine was re-created** (tsdproxy's volume
  deleted, or the machine removed from the tailnet): it has a new IP. Update
  `POCKET_ID_ADDRESS` and `docker compose up -d`.
- **A name doesn't resolve on your devices** or has no certificate: check
  MagicDNS and HTTPS Certificates in the admin console, and that the machine
  appears in `tailscale status`. Without an auth key, tsdproxy instead prints
  one approval link per machine in its logs (`https://login.tailscale.com/a/…`).
- **After replacing a container**, tsdproxy may keep its old proxy stopped:
  `docker compose restart tsdproxy` makes it re-scan; machines keep their
  address.
