# Superagent variant

`superagent` is the **bwrap** variant (everything the other images add, plus
what that variant needs: see
[Hosts without Landlock](install.md#hosts-without-landlock)) with **Chromium,
`chromium-docker` and the Xvfb/noVNC desktop stack removed** and the
[DSH Super Agent prototype](https://github.com/deepseek-ai/dsh-superagent-prototype)
pre-installed and enabled. That is a research prototype, not an official
DeepSeek product: an orchestrator that watches a GitHub repository (or Feishu
chats), decides which requests become work under a Policy you write, and runs
an Executor Session per Ticket. It is built from **our fork**,
[louisremi/dsh-superagent-prototype](https://github.com/louisremi/dsh-superagent-prototype)
(branch `augmented`), not the stock prototype. The fork carries the
container-compatibility changes of upstream's own `-superagent.1` image
(runzhliu/deepseek-harness-docker's `superagent/container-compat.patch`), as
commits rather than a patch file, plus the changes below.

## What our fork changes

| Change | Why |
| --- | --- |
| `engines.dsh` covers dsh 0.2.2 and 0.2.3 | Without it dsh refuses to load the plugin on the bundled dsh |
| Panel API only for the **signed-in owner** | Stock checks Host, Origin and a header, which any client reaching the port can forge |
| `DSH_SUPERAGENT_PUBLIC_PORT` | Docker publishes the Web server on another host port; the panel API refused every call |
| `DSH_SUPERAGENT_TRUSTED_HOSTS` | The panel API behind a reverse proxy name (e.g. tsdproxy) |
| Model catalog on dsh 0.2.3+ | Reads `ctx.modelController.catalog()` with fallback to `sessionController.modelCatalog()` so model suggestions work on 0.2.3+ |
| Declarative first-start seeding (`./seed`) & default workspace | Seeds `orchestrator.sqlite` from env vars and/or a YAML/JSON seed file, and registers the repo directory once in `workspaceRegistry` |
| `Closes #<issue>` on the agent's PRs | A PR made for an Issue closes it on merge |
| A seeded `pr-review` Policy rule | Reviews new PRs with `ocr` in delegation mode (in this image) |
| A race-free Feishu consumer test | The fork's tests run in the image build |

## How it is built

The build downloads the pinned commit (`ARG SUPERAGENT_REVISION`), checks its
sha256, installs the fork's own lockfile with the pnpm its `packageManager`
names (pinned by hash, which corepack verifies), and runs its type-check, its tests
and its build before packing it into `/opt/dsh-superagent` (read-only). Its
production dependencies come from that same frozen lockfile, and the build
fails unless what it installed matches the lockfile exactly: dependency
updates are reviewed in the fork, not in this repository. The
build fails if dsh's own compatibility check would refuse the plugin. Renovate
follows the fork's `augmented` branch and refreshes the checksum
(`python3 scripts/refresh-checksums.py --tool dsh-superagent`). The image
strips Chromium, `chromium-docker`, Xvfb, noVNC and their X11 desktop packages
(`DSH_DESKTOP_ENABLED=0`, `CHROMIUM_FLAVOR=none`) so a prompt-injected Executor
cannot launch a `--no-sandbox` browser inside the agent container, and bakes the
headless copy of `agents/AGENTS.md` (with no local Browser/noVNC section). It
also adds `git-lfs`: the worker git configuration the plugin writes declares
the LFS filters.

## First start

Seeding works as for the other variants (see
[Updating](install.md#updating)): a Harness
home without a `web` profile gets one with dsh-superagent enabled and its
`stateDir` at `$DSH_HOME/state/superagent`. Without declarative settings, a home
without that directory gets a database that is **paused, with every Source and
evaluation off** (with the GitHub CLI pre-filled to `/usr/local/bin/gh`).
Nothing is processed and no repository is touched until you set it up in the
**Superagent** sidebar entry (the prototype's
[deployment guide](https://github.com/louisremi/dsh-superagent-prototype/blob/augmented/docs/006-deployment.md)
covers accounts and settings). An existing profile or state is never
modified. The superagent image **refuses to start** on a home whose existing
`web` profile does not enable the plugin (even with `DSH_AUGMENTED_SEED=0`):
that is another Harness's home, such as your personal one mounted by
mistake, and the Superagent's Executors would run next to its credentials.
The log says how to enable the plugin in that profile if you mean to. It
also refuses to seed its profile into a home that has no `web` profile and
no Superagent state but already holds another Harness's data (credentials,
`gh`/`glab` tokens, sessions, other profiles or a pnpm store); with
`DSH_AUGMENTED_SEED=0` it seeds nothing, so that check is skipped. If
the defaults or declarative settings cannot be written or validated (a
read-only volume or invalid variable), the container **stops** rather than
start the Superagent with its own defaults; fix the volume or configuration,
or set `DSH_AUGMENTED_SEED=0` to start without seeding anything (it also
skips the declarative settings and the auto-clone below; a configured gh
token still logs in).

## Declarative setup from Docker Compose

To skip the post-start UI checklist
completely, copy [.env.superagent.example](../.env.superagent.example) to its own
file, `.env.superagent` (git-ignored), and pass it with `--env-file`. Do not
copy it to `.env`: that file is read by the personal Harness (and the Pocket
ID overlay) in the same directory, which would then move to the Superagent's
ports. For Docker secrets (`*_FILE`), add a `compose.superagent.secrets.yaml`
(git-ignored; the example is in the header of
[compose.superagent.yaml](../compose.superagent.yaml)) with one more `-f`, not a
`compose.override.yaml`: Compose ignores that one whenever `-f` is given, and
loads it into the personal Harness.

```bash
cp .env.superagent.example .env.superagent && $EDITOR .env.superagent
# Hosts WITH Landlock (add -f compose.bwrap.yaml before compose.superagent.yaml on hosts without Landlock):
docker compose --env-file .env.superagent \
  -f compose.yaml -f compose.superagent.yaml up -d
```

Four settings cover a complete zero-UI GitHub deployment:

- `DEEPSEEK_API_KEY_FILE` (Docker secret, recommended; all variants, see
  [the install guide](install.md#api-keys-and-secrets-from-files))
  or `DEEPSEEK_API_KEY`: supplies the DeepSeek API key to dsh's credential
  resolver (a key saved later in **Settings → Models** still takes precedence,
  and rotating the secret takes effect on restart). For non-DeepSeek providers,
  use `DSH_SECRET_<NAME>_FILE` (below).
- `DSH_SUPERAGENT_GH_TOKEN_FILE` (Docker secret, recommended) or
  `DSH_SUPERAGENT_GH_TOKEN`: authenticates `gh` into `$GH_CONFIG_DIR` via
  `gh auth login --with-token` and is unset before `dsh` starts (because
  dsh-superagent strips `GH_TOKEN`/`GITHUB_TOKEN` from worker shells). Use a
  **classic** personal access token of the agent account with the `repo`,
  `read:org` and `notifications` scopes: gh refuses a classic token without
  `read:org`, and the GitHub Source polls notifications, which fine-grained
  tokens cannot read. If gh cannot log in with it, the container stops with a
  message. A rotated secret re-authenticates automatically; a manual
  `gh auth login` is left untouched.
- `DSH_SUPERAGENT_GITHUB_REPOSITORY`: `owner/name` of the repository to watch.
  When no checkout exists yet, the entrypoint atomically clones it into
  `/workspace/<repo>` (or reuses `/workspace` if it already has `.git`) using a
  transient `gh` credential helper so `.git/config` stays clean, wires the
  per-ticket worktree `prepare` command automatically, and registers the repo
  directory once in dsh's workspace sidebar (`DSH_SUPERAGENT_DEFAULT_WORKSPACE`).
  The directory may be an empty mount point, such as `/workspace` itself
  (`DSH_SUPERAGENT_REPO_DIR=/workspace`), but upstream sets `HOME=/workspace`,
  so tools' dotfiles (`.local`, `.cache`, …) then land in the checkout as
  untracked files; the default `/workspace/<repo>` keeps them out of it.
- `DSH_SUPERAGENT_GITHUB_ALLOWED`: comma-separated GitHub logins allowed to
  request work. When **both** `REPOSITORY` and `ALLOWED` are set on a fresh
  volume, the GitHub Source starts **enabled** and processing starts
  **unpaused** (proactive `eval.mode` still defaults to `off`; set
  `DSH_SUPERAGENT_PAUSED=true` to stay paused, or `DSH_SUPERAGENT_EVAL_MODE=observe|auto`
  to opt into evaluation).

These settings only seed a fresh volume, and there they **fail closed**: until
`state/superagent` exists, an invalid setting or a clone that fails (a private repository without a token, a network error) stops the
container before anything is seeded, so the Superagent never starts unpaused
on a Source whose checkout is missing. The next start tries again, so with
`restart: unless-stopped` a transient error heals by itself. Once the state
exists, the panel owns the settings: the same problems (a seed file removed
later, a missing checkout that cannot be cloned again) only log a warning.

Optional env vars in [compose.superagent.yaml](../compose.superagent.yaml) cover
`DSH_SUPERAGENT_COMMIT_AUTHOR` (appended to **Prompts → Delivery requirements**),
`DSH_SUPERAGENT_DISCLOSURE_LINE` (customizes the opening GitHub line in
**Prompts → Communication**, or `none` to omit it), `DSH_SUPERAGENT_EVAL_MODEL`
/ `DSH_SUPERAGENT_EXECUTOR_MODEL` (`provider/model` or `provider/model:effort`),
`DSH_SUPERAGENT_GITHUB_BOTS`, observation switches
(`DSH_SUPERAGENT_GITHUB_OBSERVE_ISSUES`/`PULLS`/`COMMENTS`/`CI`),
`DSH_SUPERAGENT_MAX_WORKERS`, `DSH_SUPERAGENT_PREPARE_COMMAND`,
`DSH_SUPERAGENT_REPO_DIR`, and `DSH_SUPERAGENT_AUTO_CLONE=0`.

For custom Policy rules, admission tables, Feishu, or full prompt overrides,
mount a YAML or JSON file and point `DSH_SUPERAGENT_SEED_FILE` at it (env vars
override matching seed-file fields).

For non-DeepSeek model providers (`@deepseek-ai/dsh-llm-pi-ai`), add a dsh
`--patch` overlay defining the provider row with `apiKeyEnv: MYPROVIDER_API_KEY`,
reference it in `DSH_SUPERAGENT_EVAL_MODEL` / `DSH_SUPERAGENT_EXECUTOR_MODEL`,
and pass the key from a Docker secret with
`DSH_SECRET_MYPROVIDER_API_KEY_FILE=/run/secrets/myprovider_api_key` in
`compose.superagent.secrets.yaml` (all variants; see
[API keys and secrets from files](install.md#api-keys-and-secrets-from-files)):

```yaml
services:
  deepseek-harness:
    secrets: [myprovider_api_key, superagent_gh_token]
    environment:
      DSH_SECRET_MYPROVIDER_API_KEY_FILE: /run/secrets/myprovider_api_key
      DSH_SUPERAGENT_GH_TOKEN_FILE: /run/secrets/superagent_gh_token
secrets:
  myprovider_api_key:  { file: ./secrets/myprovider_api_key }
  superagent_gh_token: { file: ./secrets/superagent_gh_token }
```

To let `ocr review` use the same provider and secret, add the `ocr` config
from [Native `ocr review`](install.md#native-ocr-review-optional) to that
file. Keep `OCR_HOME` outside `/workspace`, which is the repository checkout
here.

**Testing pitfall (`docker compose exec`):** `docker compose exec deepseek-harness dsh headless …`
starts a new process directly inside the container and does **not** run the
entrypoint, so it does not inherit variables exported from `DEEPSEEK_API_KEY_FILE`
or `DSH_SECRET_<NAME>_FILE`. It will report `MISSING_CREDENTIAL` even though
the running `dsh web` server process (and the Superagent's sessions) has the
key in its environment. To test with `dsh headless` via `exec`, pass the env
var explicitly on that command, or verify through a session in the running
server.

## Manual setup

If you prefer manual interactive setup instead of declarative env vars:

```bash
# Hosts WITH Landlock (recommended: keeps Docker's default seccomp, AppArmor
# and /proc masking active against prompt-injected Executors):
DSH_PORT=3082 DSH_SUPERAGENT_WORKSPACE=/abs/path/to/project \
  docker compose -f compose.yaml -f compose.superagent.yaml up -d
docker compose -p dsh-superagent exec deepseek-harness gh auth login   # as the agent's GitHub account

# Hosts WITHOUT Landlock (e.g. Unraid): add compose.bwrap.yaml BEFORE compose.superagent.yaml:
DSH_PORT=3082 DSH_SUPERAGENT_WORKSPACE=/abs/path/to/project \
  docker compose -f compose.yaml -f compose.bwrap.yaml -f compose.superagent.yaml up -d

# Public repositories (optional): also restrict outbound traffic through an
# allowlisting Squid proxy on an internal Docker network (the panel stays on
# 127.0.0.1:${DSH_PORT}, published by a small forwarder, `ingress`):
DSH_PORT=3082 DSH_SUPERAGENT_WORKSPACE=/abs/path/to/project \
  docker compose -f compose.yaml -f compose.superagent.yaml \
    -f compose.superagent-egress.yaml up -d
```

## What the overlay sets

[compose.superagent.yaml](../compose.superagent.yaml) selects the `superagent`
tag, keeps `DSH_DESKTOP_ENABLED=0` with a web-only healthcheck and no port
`6080` (the `superagent` image removes Chromium and the desktop stack entirely
and refuses `DSH_DESKTOP_ENABLED=1`), passes through an optional
`DSH_BROWSER_CDP_URL` for a browser sidecar (below), bounds CPU and memory
(`DSH_SUPERAGENT_CPUS=2`, `DSH_SUPERAGENT_MEM_LIMIT=4g`), and sets
`DSH_SUPERAGENT_PUBLIC_PORT` to `DSH_PORT`; set `DSH_SUPERAGENT_TRUSTED_HOSTS`
(and `--trusted-host`, see [Behind a reverse proxy](install.md#behind-a-reverse-proxy))
for a proxy name. It is a **separate project with its own volumes**: the overlay
names the project `dsh-superagent` and mounts `dsh-superagent-home` and
`DSH_SUPERAGENT_WORKSPACE` (default: the `dsh-superagent-workspace` volume)
in place of `compose.yaml`'s home and `DSH_WORKSPACE`, so it can neither
replace your personal Harness nor see its home or workspace.

## Prompt-injection threat model and hardening

Anyone who can open an issue,
comment, or submit a PR to the watched repository can inject prompts into the
Router and Executor sessions. Because the prototype's Executors currently run
with `danger-full-access` as the same `node` user that owns `$DSH_HOME`,
**assume a prompt injection can read and write everything inside the container**:
`$DSH_HOME/gh/hosts.yml` (the agent's GitHub token), `$DSH_HOME/.credentials.yaml`
(model API keys and the dsh session secret), `$DSH_HOME/state/superagent/orchestrator.sqlite`
(Policies, Sources, pause/eval state), `$DSH_HOME/profiles/web/`, and
`$DSH_HOME/AGENTS.md`. Treat the entire Superagent container and its volumes as
a single-repository, disposable blast radius:

- **Omit `compose.bwrap.yaml` on Landlock-capable hosts.** The single
  `superagent` image works without `compose.bwrap.yaml`; keeping Docker's
  default seccomp, AppArmor and `/proc` masking closes the user-namespace
  kernel attack surface.
- **No local browser in the agent container.** Chromium, `chromium-docker` and
  the Xvfb/noVNC desktop stack are removed from the `superagent` image
  (`DSH_DESKTOP_ENABLED=0`; setting `DSH_DESKTOP_ENABLED=1` refuses to start).
  Because the container drops all capabilities and sets `no-new-privileges`, a
  local Chromium has to run `--no-sandbox`, meaning a renderer exploit would
  land directly inside the agent container next to its secrets and workspace.
  If Executors need a browser, attach an isolated browser sidecar instead (below).
- **Use a dedicated, least-privilege GitHub account/token** scoped strictly to
  the single target repository (no org/admin/workflow scopes), with branch
  protection and required human review on `main`.
- **Restrict outbound network egress** for public repositories using
  [compose.superagent-egress.yaml](../compose.superagent-egress.yaml) and
  [superagent/egress-allowlist.txt](../superagent/egress-allowlist.txt) (blocks
  arbitrary internet exfiltration, LAN RFC1918, cloud metadata
  `169.254.169.254`, and Tailscale CGNAT `100.64.0.0/10`; also direct DNS).
  Docker publishes no port for a container that is only on an internal
  network, so the overlay's `ingress` service (a TCP forwarder run by the same
  image) publishes `127.0.0.1:${DSH_PORT}` and relays it to the Harness; the
  desktop port is not forwarded. `scripts/smoke-egress.sh` tests the whole
  overlay in CI. Never place a
  container holding `/var/run/docker.sock` (such as `tsdproxy`) on the
  Superagent's network without isolating its admin interface.
- **Mount only the target project** (`DSH_SUPERAGENT_WORKSPACE`), never a
  Docker socket, personal home directory, or unrelated repos. One instance
  serves one repository. Deeper per-ticket privilege separation (e.g., running
  `pr-review` or Workers under a restricted sandbox separate from
  `orchestrator.sqlite` and `gh` tokens) is tracked in the
  `dsh-superagent-prototype` fork.

## Running Docker containers inside tests (Sysbox)

If the repository's test
suite spins up disposable containers (for example `postgres:16-alpine`), add
[compose.dind-sysbox.yaml](../compose.dind-sysbox.yaml) and then
[compose.dind-sysbox.superagent.yaml](../compose.dind-sysbox.superagent.yaml) to
the commands above. This gives the agents an unprivileged `docker:27-dind`
sidecar run by [Nestybox Sysbox](https://github.com/nestybox/sysbox) (no
`--privileged`, no host `/var/run/docker.sock`; the Harness home is never
mounted into it). It works with every variant, but read its security model
first: every session that can run `docker` gets root over the workspace. The
guide is [docs/sysbox-docker.md](sysbox-docker.md): prerequisites (Sysbox
CE ≥ v0.7.1, Linux ≥ 5.19, `ext4`/`xfs`), Unraid, verification, resource
limits.

## Browsing through an isolated sidecar

Because the `superagent` image has no Chromium, `chromium-docker`, or Xvfb/noVNC
desktop, **Playwright and browser tests inside a project cannot launch a local
browser out of the box**. Executors that need to render pages, take PR
screenshots, or run browser tests must either connect to an isolated browser
sidecar over Chrome DevTools Protocol (`connectOverCDP`) or manage their own
browser binary (note that the image sets `PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1`
and `PLAYWRIGHT_BROWSERS_PATH=0`, and strips Chromium's shared X11/GTK
libraries from the rootfs).

When you configure `DSH_BROWSER_CDP_URL` (e.g.
`ws://browser:8787/devtools/browser`), the entrypoint generates a read-only
model-facing `AGENTS.md` that advertises only that CDP endpoint (with no
mention of a local browser or noVNC). Without `DSH_BROWSER_CDP_URL`,
`AGENTS.md` omits the Browser section entirely.

### Sidecar security requirements

Neither engine below authenticates its CDP endpoint, so **network isolation is
the only access control**:

- **Own network, reachable only from `deepseek-harness`:** publish no host port.
  Upstream's Web relay (`dsh-web-relay`) requires a single concrete interface
  when the Harness joins multiple networks: set `DSH_WEB_RELAY_INTERFACE: eth0`
  and give the primary web network a higher Compose `priority` than the browser
  network, so nothing listens on the Harness's browser-network interface.
- **No mounts, no secrets:** no workspace, no Harness home, no credentials; no
  route to the host, LAN, cloud metadata (`169.254.169.254`), or other
  services.
- **Disposable:** no persistent browser profile (for Chromium, mount a `tmpfs`
  `--user-data-dir`), recreated rather than reused.
- **Restricted egress:** limit outbound access to an allowlist (see the
  Squid proxy caveat per engine below).

### Choosing the engine

| | Kitesurf sidecar (default example) | Chromium headless-shell sidecar |
| --- | --- | --- |
| Fit | Lighter (~350–550 MiB); stateless by design; fast start | Full web compatibility; real screenshots and PDFs |
| Own SSRF guard | Yes (loopback & private IPs blocked by default) | No: network isolation / Squid `private_nets` must enforce it |
| Squid allowlist proxy | `workerd` does **not** honour `HTTP_PROXY`/`HTTPS_PROXY` natively | Supports `--proxy-server=http://egress-proxy:3128` natively |
| Sandbox | Upstream README warns local `workerd` is not a hardened sandbox — do not open untrusted sites locally without isolation | Chromium's own sandbox can stay on with a suitable seccomp profile / user namespaces |
| Gaps | Experimental; no video/WebGL/bot challenges/authenticated sessions; `page.pdf()` not supported locally | Heavier (~1 GB); DevTools rejects non-IP/non-localhost `Host` headers |

For genuinely untrusted web pages,
[Cloudflare Browser Run](https://developers.cloudflare.com/browser-run/) with
`browser=kitesurf` moves page execution off your machine entirely (requires a
Cloudflare account; page requests go through Cloudflare).

### Example: Kitesurf sidecar (default)

Save this as a local overlay (for example `compose.superagent-browser.yaml`)
and layer it after `compose.superagent.yaml`. Pin `ghcr.io/cloudflare/kitesurf`
to a specific release tag and digest in production:

```yaml
services:
  browser:
    image: ghcr.io/cloudflare/kitesurf:2026.12.6
    read_only: true
    tmpfs:
      - /tmp:rw,noexec,nosuid,nodev,size=64m
    cap_drop:
      - ALL
    security_opt:
      - no-new-privileges:true
    pids_limit: 128
    mem_limit: 1g
    networks:
      - superagent-browser
    restart: unless-stopped

  deepseek-harness:
    environment:
      DSH_BROWSER_CDP_URL: ws://browser:8787/devtools/browser
      # Pin upstream's web relay to the primary network (eth0) so nothing
      # listens on the browser network interface.
      DSH_WEB_RELAY_INTERFACE: eth0
    networks:
      default:
        priority: 100
      superagent-browser:
        priority: 10
    depends_on:
      browser:
        condition: service_healthy

networks:
  # Set `internal: true` when browsing only other containers on this network.
  # Note: Kitesurf runs on workerd and ignores HTTP_PROXY/HTTPS_PROXY, so it
  # cannot route through compose.superagent-egress.yaml's Squid proxy.
  superagent-browser:
```

When layered with [compose.superagent-egress.yaml](../compose.superagent-egress.yaml),
replace `default:` under `deepseek-harness.networks` with `superagent-internal:`
(keeping `priority: 100`), and enforce outbound egress filtering on
`superagent-browser` at the host firewall or use the Chromium sidecar below.

### Alternative: Chromium headless-shell behind the Squid egress proxy

When you need full Chromium rendering, `page.pdf()`, or outbound egress
restricted through [compose.superagent-egress.yaml](../compose.superagent-egress.yaml)'s
Squid allowlist, use `chromedp/headless-shell` (amd64 and arm64) on an
`internal: true` network with `--proxy-server`:

```yaml
services:
  browser:
    image: docker.io/chromedp/headless-shell:stable
    user: "65534:65534"
    command:
      - --user-data-dir=/tmp/chrome-profile
      - --proxy-server=http://egress-proxy:3128
      - --disable-dev-shm-usage
    read_only: true
    tmpfs:
      - /tmp:rw,noexec,nosuid,nodev,size=512m,uid=65534,gid=65534
    cap_drop:
      - ALL
    security_opt:
      - no-new-privileges:true
    pids_limit: 256
    mem_limit: 2g
    networks:
      - superagent-browser
    restart: unless-stopped

  egress-proxy:
    networks:
      - superagent-internal
      - superagent-browser
      - superagent-egress

  deepseek-harness:
    environment:
      DSH_BROWSER_CDP_URL: http://browser:9222
      DSH_WEB_RELAY_INTERFACE: eth0
    networks:
      superagent-internal:
        priority: 100
      superagent-browser:
        priority: 10
    depends_on:
      browser:
        condition: service_started

networks:
  superagent-browser:
    internal: true
```

Note on Chromium's `Host` header check: Chromium's DevTools HTTP server rejects
requests whose `Host` header is a DNS name rather than an IP or `localhost`.
In Node Playwright, resolve the sidecar IP before calling `connectOverCDP`:

```js
import { lookup } from "node:dns/promises";
import { chromium } from "playwright";

const { address } = await lookup("browser");
const browser = await chromium.connectOverCDP(`http://${address}:9222`);
```
