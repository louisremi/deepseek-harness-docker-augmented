# deepseek-harness-docker-augmented

`docker.io/louisremi/deepseek-harness-augmented`: every image of
[runzhliu/deepseek-harness](https://github.com/runzhliu/deepseek-harness-docker)
(the community DeepSeek Harness container) except `-market`, rebuilt with a few
additions and kept as close to upstream as possible. It rebuilds itself
whenever upstream, a bundled tool or a bundled plugin releases.

## Variants and tags

| Variant | Built from upstream | Immutable tag | Moving tag |
| --- | --- | --- | --- |
| **default** | `<X-rN>` | `<X-rN>-augmented.<N>` | `latest` |
| **bwrap** (bubblewrap sandbox, for kernels without Landlock) | `<X-rN>-bwrap.<B>` | `<X-rN>-bwrap.<B>-augmented.<N>` | `bwrap` |
| **ungoogled** (ungoogled-chromium) | `<X-rN>-ungoogled.<U>` | `<X-rN>-ungoogled.<U>-augmented.<N>` | `ungoogled` |
| **superagent** (bwrap + our [dsh-superagent fork](#superagent-variant)) | `<X-rN>-bwrap.<B>` | `<X-rN>-bwrap.<B>-superagent-augmented.<N>` | `superagent` |

For example, `0.2.1-alpha.2-r1-augmented.2`, `0.2.1-alpha.2-r1-bwrap.1-augmented.2`,
`0.2.1-alpha.2-r1-ungoogled.1-augmented.2` and
`0.2.1-alpha.2-r1-bwrap.1-superagent-augmented.2` are one publish. N counts
publishes per upstream release and is shared by the four variants. Each
publish has one [GitHub Release](https://github.com/louisremi/deepseek-harness-docker-augmented/releases),
named after the default tag, listing all four images. Images are linux/amd64
and linux/arm64. Upstream's `-market` image is not derived: its plugin market
ships here as a plugin you can switch on (below).

## What's added on top of upstream

**1. Two patches for a remote browser** (all variants). Both sit in code
compiled into dsh (the cookie's `SameSite` value; the request-source fence),
so guarded build-time patches make the changes, and an upstream change fails
the build instead of shipping an unpatched image.

- **SameSite=Lax session cookie.** With `Strict`, an installed Android PWA
  can't log in, because it launches through an intent-initiated navigation.
- **Cross-site page loads are admitted.** Since dsh 0.2.3, a request the
  browser marks `Sec-Fetch-Site: cross-site` gets a bare `403 forbidden` on
  every route, before sign-in, with no setting to change it (`--trusted-host`
  does not help). Launching the installed PWA, following a link to the Harness
  from another site, and returning from a sign-in provider on another site
  are all such requests, so they ended on a black page reading `forbidden`,
  while the same address typed into the browser worked. dsh 0.2.2 checked only
  `/api` and `/connect`. The patch admits only a **top-level page load**: a
  `GET`/`HEAD` in a tab or window (`Sec-Fetch-Mode: navigate`,
  `Sec-Fetch-Dest: document`) outside `/api` and `/connect`. dsh still checks
  the Host and the `Origin`, still asks for a session, and still refuses every
  other cross-site request: a form post, a `fetch()`, a frame, a WebSocket,
  and anything under `/api` or `/connect`.

  **What it costs:** another site can make your browser open a page of your
  Harness, as any link can. It cannot read the page, and every action the app
  takes goes through `/api`, which stays closed to it. A plugin route that
  changes something on a plain `GET` page load could be triggered that way;
  none that ships in this image does (the closest: dsh-oidc-login's
  `/auth/logout` can sign you out). The build compares dsh's own check,
  unpatched and patched, over ~3.4 million requests and fails if anything
  else changed ([scripts/test-dsh-fence.mjs](scripts/test-dsh-fence.mjs)).

  This is a deliberate deviation from dsh, reported upstream in
  [runzhliu/deepseek-harness-docker#52](https://github.com/runzhliu/deepseek-harness-docker/issues/52)
  (the software repository, `deepseek-ai/deepseek-harness`, has issues
  disabled). When a dsh release admits these page loads itself, the patch is
  removed: the build's test reports it, and
  [docs/maintenance/bump-upstream.md](docs/maintenance/bump-upstream.md) lists everything
  to delete.

**2. dsh plugins**: dsh-always-on switched on, the others pre-installed in the `web` profile:

| Plugin | Default | What it does |
| --- | --- | --- |
| [@louisremi/dsh-always-on](https://github.com/louisremi/dsh-always-on) | **on** (bundled by upstream, which ships it off) | The Harness runs remotely, so "show file location" and "Open in app" have no desktop to reach. This plugin replaces them with **Download file**, **Show files** (sidebar explorer) and an in-browser **Edit** button, and adds file management to the Files tree: **New file / New folder**, **Upload files** from your computer, **Rename or move**, **Delete** (to a `.tmp/deleted/` trash, with a 10-second **Restore**) and **Download as .zip** for folders. It also tells the Harness it has no desktop, so menus stop offering "Show in folder" and "Open in <app>". |
| [dshmarket](https://github.com/dsh-market/dsh-market) | off | Community plugin market. Seeded with `allowRestart: false`, because the container owns the lifecycle: restart the container instead. |
| [dsh-plugin-subscriptions](https://github.com/V1ki/dsh-plugin-subscriptions) | off | Use ChatGPT (Codex), Claude, Grok, Copilot and Antigravity subscriptions as model providers. |
| [@xbzbing/dsh-git-panel](https://github.com/xbzbing/dsh-git-panel) | off | IDE-style **Git** panel: branch and history graph, commit / amend / stage / discard, stash, tags and syntax-highlighted diffs, plus a branch marker in the input bar. It reads **and writes** the workspace repository, and its "AI suggest" button sends the diff to your configured model provider. |
| [@louisremi/dsh-oidc-login](https://github.com/louisremi/dsh-oidc-login) | **on** (inert until configured) | Sign in with an OpenID Connect provider (e.g. a self-hosted Pocket ID: passkey-only) instead of the launch-token link. Does nothing until `DSH_OIDC_ISSUER` is set; the token link always keeps working. See [Optional: sign in with Pocket ID](#optional-sign-in-with-pocket-id). |
| [dsh-plugin-chrome-controller](https://github.com/cyberofficial/dsh-plugin-chrome-controller) | off | `dsh_browser_*` tools that drive **your own Chrome** (tabs, clicks, typing, downloads) through a companion Chrome extension that pairs with DSH Web. The extension is not in the image: load the plugin's `extension` folder in Chrome and pair it from **Settings → Chrome browser**. Pairing over a remote DSH Web needs HTTPS. Its `dsh_browser_save_file` tool saves files fetched with a tab's signed-in session into the workspace, under `.tmp/downloads/`. |
| [@momojie-s/dsh-workspace-mcp](https://github.com/Momojie-S/dsh-workspace-mcp) | off | Loads **MCP servers per workspace**. A project's own `.dsh/mcp.servers.yml` (stdio or streamable-http servers, same fields as dsh's official MCP client) applies only to sessions whose working directory is that project; the tools are registered for the agent and removed with it, so projects never see each other's servers. It reconnects dropped servers automatically and reloads when the file changes. A project without the file loads nothing. **It starts the commands that file names**, so only enable it for projects you trust. |

Upstream bundles dsh-always-on in every image but leaves it off
(`DSH_ALWAYS_ON=0`); this image sets `DSH_ALWAYS_ON=1`, so it runs with no
configuration. Its version is upstream's (see upstream's release notes). Two
environment variables, both read at start-up (also in
[compose.yaml](compose.yaml)):

- `DSH_ALWAYS_ON=0` switches it off: the Harness behaves exactly as stock dsh
  ("Show in folder" and "Open in <app>" come back).
- `DSH_ALWAYS_ON_CDN=0` opens files in a plain-text editor and never loads
  Monaco from `cdn.jsdelivr.net` (air-gapped or restricted networks).

Its patch is an argument of the image's `CMD`, so a `command:` of your own
must keep it (see [Behind a reverse proxy](#behind-a-reverse-proxy-or-with-the-desktop-off)).

Turn the "off" plugins on from the sidebar's **Plugins** page. They are
already installed, so this needs no network. A plugin that ships off may
declare DSH peer ranges that exclude the bundled dsh (currently
dsh-plugin-subscriptions). The build then records an exact-version exemption
so that it stays installable. **Enabling it is at your own risk** until its
author widens the range. A plugin that ships on must be compatible, or the
build fails.

dsh-git-panel is the one bundled plugin with a **Web client half**: its bundle
manifest is fixed when `dsh web` starts, so if the Git tab does not appear
after you enable it, restart the container (`docker compose restart`) and
refresh the page. Its peers match the bundled dsh, so no exemption is needed.

dsh-plugin-chrome-controller is not published to npm, so it is pinned to a
release commit of [cyberofficial's repository](https://github.com/cyberofficial/dsh-plugin-chrome-controller)
(`github:cyberofficial/dsh-plugin-chrome-controller#<sha>`). The extension
must match: load the `extension` folder of the same release
([v0.1.106](https://github.com/cyberofficial/dsh-plugin-chrome-controller/releases/tag/v0.1.106)).

dsh-workspace-mcp is not published to npm and has no releases, so it is pinned
to a Git commit (`github:Momojie-S/dsh-workspace-mcp#<sha>`) and built while
the image is built. Example `.dsh/mcp.servers.yml` in a project:

```yaml
servers:
  my-server:
    transport: stdio
    command: npx
    args: ["-y", "some-mcp-server@latest"]
  remote:
    transport: streamable-http
    url: https://example.com/mcp
```

Its tools appear as `mcp__<server>__<tool>`; a project server with the same
name as a global one shadows it for that project only.

Seeding happens at start-up: a Harness home (`/home/node/.dsh`, named volume
or bind mount) **without** a `web` profile gets a copy of the image's profile
and pnpm store. An **existing** profile is never modified. Instead the logs
print the command for every bundled plugin it lacks, and for a plugin to
remove:

```bash
docker compose exec deepseek-harness dsh plugin --profile web add @louisremi/dsh-oidc-login@<version>
# seeded by images before 0.2.3-alpha.3-r2: upstream's copy now runs, a profile
# copy would load the plugin twice
docker compose exec deepseek-harness dsh plugin --profile web remove @louisremi/dsh-always-on
# replaced by dsh-always-on (same routes)
docker compose exec deepseek-harness dsh plugin --profile web remove @louisremi/dsh-docker-adapter
```

If you created your volume with an earlier image and `dsh plugin add` fails with
`ERR_PNPM_UNEXPECTED_STORE`, run upstream's one-time migration
(`dsh-market-repair-store`, see upstream's README). Alternatively, back up
`profiles/web` and let the image re-seed it. Set `DSH_AUGMENTED_SEED=0` to
disable seeding.

**3. Developer tools** a coding agent reaches for daily, added to what
upstream already ships (git, curl, wget, jq, ripgrep, zip, unzip, rsync,
ssh, gcc/make, ImageMagick, Chromium, pnpm). Upstream's `dsh`, `node`,
`python3` and `pnpm` keep PATH precedence; everything below is appended.
AI coding-agent CLIs are out of scope on purpose. The one LLM-backed tool is
`ocr` (OpenCodeReview): it is a code-review CLI, installed in **delegation
mode**, where the agent's own model performs the review, so the image carries
no provider configuration and no API key.

_Debian packages_ (apt; the browser needs the emoji font):

| Tool | What it's for |
| --- | --- |
| `fd` | Fast file-name search |
| `bat` | `cat` with syntax highlighting |
| `tree` | Directory trees |
| `tmux` | Terminal multiplexer — keep servers running while you work |
| `nano` | Terminal editor |
| `shellcheck` | Shell-script linting |
| `dig` | DNS queries |
| `ip`, `ss` | Networking: interfaces, routes, sockets |
| `strace` | System-call tracing |
| `lsof` | Open files and network sockets per process |
| `htop` | Process monitor |
| `psql` | PostgreSQL client |
| `redis-cli` | Redis client |
| `sqlite3` | SQLite client |
| `mysql`, `mysqldump` | MySQL clients (Debian's MariaDB) |
| `docker`, `docker-compose` | Docker CLI plus `docker compose` and `docker buildx` plugins (client only, no daemon; see [Running Docker containers from the Harness with Sysbox](docs/sysbox-docker.md)) |
| `pkg-config` | Build-time library discovery |

_Release binaries_, sha256-pinned per architecture:

| Tool | What it's for |
| --- | --- |
| `gh`* | GitHub CLI: PRs, issues, releases from the terminal |
| `glab`* | GitLab CLI: merge requests, issues, pipelines from the terminal |
| `yq` | Mike Farah's YAML/JSON/XML processor |
| `fzf` | Fuzzy finder |
| `atuin` | Shell-history client (installed without account setup or shell integration) |
| `ocr` | [OpenCodeReview](https://github.com/alibaba/open-code-review): deterministic file selection and review rules for the agent's own review (delegate mode; no LLM endpoint or key configured) |

\* Bundled in the upstream image (checksum-pinned by upstream since
`0.2.3-alpha.3-r3`), not installed by this one. Their logins persist in the
Harness home (`GH_CONFIG_DIR=/home/node/.dsh/gh`,
`GLAB_CONFIG_DIR=/home/node/.dsh/glab-cli`), so `gh auth login` survives a
restart.

`ocr` is meant to be driven in **delegation mode**, which needs no provider
setup: `ocr delegate preview --format json` lists the changed files worth
reviewing, `ocr delegate rule --format json <path...>` returns the review
rules that apply to them, and the agent (inside dsh, with its own model)
reviews the diffs and reports the findings. Delegate mode writes nothing to
`$HOME` and makes no network calls. The native pipeline (`ocr review`, which
calls an LLM itself) is not configured: if a user wants it, `ocr config
provider` / `ocr config model` write `$HOME/.opencodereview/config.json`, and
`OCR_LLM_URL`/`OCR_LLM_TOKEN`/`OCR_LLM_MODEL` (or the `ANTHROPIC_*`
equivalents) are read from the environment. Telemetry is off by default
(enable it only with `OCR_ENABLE_TELEMETRY=1` or `telemetry.enabled: true` in
that file), and the binary has no update check or self-updater.

_npm CLIs_ (`/opt/devtools/npm`, pinned by lockfile):

| Tool | What it's for |
| --- | --- |
| `tsc`, `tsx` | TypeScript compilation and execution |
| `vite`, `esbuild` | Fast build tools |
| `eslint`, `prettier` | Code quality and formatting |
| `serve` | Static file server |
| `nodemon` | Auto-restarting dev server |
| `concurrently` | Run multiple scripts in parallel |
| `dotenv` | Load env vars from `.env` files |
| `playwright` | Browser automation, Node and Python; uses upstream's Chromium |

_Python libraries_ (venv at `/opt/devtools/venv`; it is the `python`/`pip`
on PATH, while `python3` stays upstream's bare interpreter):

| Package | What it's for |
| --- | --- |
| `requests`, `httpx` | HTTP clients |
| `aiohttp`, `aiomqtt` | Async HTTP and MQTT clients |
| `beautifulsoup4`, `lxml` | HTML/XML parsing |
| `Pillow` | Image processing (pre-compiled) |
| `pandas`, `numpy` | Data manipulation (pre-compiled) |
| `openpyxl` | Read/write Excel files |
| `python-docx` | Read/write Word documents |
| `defusedxml` | Hardened XML parsing |
| `jinja2`, `markdown` | Templating and markdown rendering |
| `pyyaml`, `python-dotenv` | Config-file parsing |
| `rich`, `click`, `tqdm` | Pretty CLIs and progress bars |
| `pytest`, `pytest-asyncio`, `flake8` | Python tests, async tests, linting |
| `desloppify` | Code-quality review (`scan`, then `next`); writes `.desloppify/` |
| `bandit` | Python security checks |
| `tree-sitter` (+ language pack) | Parser-backed code analysis |
| `playwright` | Browser automation (pairs with the npm one) |
| `apprise` | Notifications (library and `python -m apprise`; the `apprise` CLI is not on PATH) |

**4. A model-facing `AGENTS.md`** that tells the agent what it is running in
and which tools it has: [agents/AGENTS.md](agents/AGENTS.md). It covers the
read-only rootfs, `python` vs `python3`, how to install more without root, the
shared Chromium on CDP `:9222`, and handing files over through Download buttons.
The mechanism is dsh's own:
since 0.2.1-alpha.2, dsh loads a shared user-global `$DSH_AGENTS_HOME/AGENTS.md`
after your `$DSH_HOME/AGENTS.md`. The image sets
`DSH_AGENTS_HOME=/opt/deepseek-harness-augmented/agents` (read-only, so it always
matches the image). Your own `~/.dsh/AGENTS.md` still loads first, and project
`AGENTS.md` files take precedence. To use a shared root of your own instead,
override `DSH_AGENTS_HOME`, e.g. `/workspace/.agents`. CI checks that every
command the file lists exists in the image.

**5. `DEEPSEEK_API_KEY_FILE`** (all variants): the DeepSeek API key from a
file, such as a Docker secret, instead of an environment variable. The
entrypoint reads it, passes it to dsh as `DEEPSEEK_API_KEY` (which upstream
already reads from the environment) and drops `DEEPSEEK_API_KEY_FILE`, so the
key stays out of compose files and `docker inspect`. A key saved later in
**Settings → Models** still takes precedence, and a rotated secret applies on
restart. Setting both variables, or a missing, unreadable or empty file,
stops the container with a message. For the personal Harness, in a
`compose.override.yaml` (the superagent overlay uses
[a file of its own](#superagent-variant)):

```yaml
services:
  deepseek-harness:
    secrets: [deepseek_api_key]
    environment:
      DEEPSEEK_API_KEY_FILE: /run/secrets/deepseek_api_key
secrets:
  deepseek_api_key: { file: ./secrets/deepseek_api_key }
```

## Superagent variant

`superagent` is the **bwrap** variant (all of the above, plus everything that
variant needs: see [Run](#run)) with the
[DSH Super Agent prototype](https://github.com/deepseek-ai/dsh-superagent-prototype)
pre-installed and enabled. That is a research prototype, not an official
DeepSeek product: an orchestrator that watches a GitHub repository (or Feishu
chats), decides which requests become work under a Policy you write, and runs
an Executor Session per Ticket. It is built from **our fork**,
[louisremi/dsh-superagent-prototype](https://github.com/louisremi/dsh-superagent-prototype)
(branch `augmented`), not the stock prototype. The fork carries the
container-compatibility changes of upstream's own `-superagent.1` image
(runzhliu/deepseek-harness-docker's `superagent/container-compat.patch`), as
commits rather than a patch file, plus ours:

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
also adds `git-lfs`: the worker git configuration the plugin writes declares
the LFS filters.

**First start.** Seeding works as for the other plugins (above): a Harness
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

**Declarative setup from Docker Compose.** To skip the post-start UI checklist
completely, copy [.env.superagent.example](.env.superagent.example) to its own
file, `.env.superagent` (git-ignored), and pass it with `--env-file`. Do not
copy it to `.env`: that file is read by the personal Harness (and the Pocket
ID overlay) in the same directory, which would then move to the Superagent's
ports. For Docker secrets (`*_FILE`), add a `compose.superagent.secrets.yaml`
(git-ignored; the example is in the header of
[compose.superagent.yaml](compose.superagent.yaml)) with one more `-f`, not a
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
  [above](#whats-added-on-top-of-upstream))
  or `DEEPSEEK_API_KEY`: supplies the DeepSeek API key to dsh's credential
  resolver (a key saved later in **Settings → Models** still takes precedence,
  and rotating the secret takes effect on restart).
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

Optional env vars in [compose.superagent.yaml](compose.superagent.yaml) cover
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
override matching seed-file fields). For non-DeepSeek model providers
(`@deepseek-ai/dsh-llm-pi-ai`), add a dsh `--patch` overlay defining the
provider row and reference it in `DSH_SUPERAGENT_EVAL_MODEL` /
`DSH_SUPERAGENT_EXECUTOR_MODEL`.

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

[compose.superagent.yaml](compose.superagent.yaml) selects the `superagent`
tag, switches off the desktop/noVNC/Chromium CDP stack by default
(`DSH_DESKTOP_ENABLED=0`, web-only healthcheck, no port `6080`), bounds CPU and
memory (`DSH_SUPERAGENT_CPUS=2`, `DSH_SUPERAGENT_MEM_LIMIT=4g`), and sets
`DSH_SUPERAGENT_PUBLIC_PORT` to `DSH_PORT`; set `DSH_SUPERAGENT_TRUSTED_HOSTS`
(and `--trusted-host`, see [Behind a reverse proxy](#behind-a-reverse-proxy-or-with-the-desktop-off))
for a proxy name. It is a **separate project with its own volumes**: the overlay
names the project `dsh-superagent` and mounts `dsh-superagent-home` and
`DSH_SUPERAGENT_WORKSPACE` (default: the `dsh-superagent-workspace` volume)
in place of `compose.yaml`'s home and `DSH_WORKSPACE`, so it can neither
replace your personal Harness nor see its home or workspace.

**Prompt-injection threat model & hardening.** Anyone who can open an issue,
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
- **Keep `DSH_DESKTOP_ENABLED=0`.** Leaves unauthenticated Chromium CDP
  (`:9222`) and noVNC (`:6080`) stopped.
- **Use a dedicated, least-privilege GitHub account/token** scoped strictly to
  the single target repository (no org/admin/workflow scopes), with branch
  protection and required human review on `main`.
- **Restrict outbound network egress** for public repositories using
  [compose.superagent-egress.yaml](compose.superagent-egress.yaml) and
  [superagent/egress-allowlist.txt](superagent/egress-allowlist.txt) (blocks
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

**Running Docker containers inside tests (Sysbox):** if the repository's test
suite spins up disposable containers (for example `postgres:16-alpine`), add
[compose.dind-sysbox.yaml](compose.dind-sysbox.yaml) and then
[compose.dind-sysbox.superagent.yaml](compose.dind-sysbox.superagent.yaml) to
the command above. This gives the agents an unprivileged `docker:27-dind`
sidecar run by [Nestybox Sysbox](https://github.com/nestybox/sysbox) (no
`--privileged`, no host `/var/run/docker.sock`; the Harness home is never
mounted into it). It works with every variant, but read its security model
first: every session that can run `docker` gets root over the workspace. The
guide is [docs/sysbox-docker.md](docs/sysbox-docker.md): prerequisites (Sysbox
CE ≥ v0.7.1, Linux ≥ 5.19, `ext4`/`xfs`), Unraid, verification, resource
limits.

## Scratch files and `/tmp`

Under the bwrap sandbox (the `bwrap` variant, or any host where dsh falls back
to bubblewrap) every tool call runs in a fresh cage with its own empty `/tmp`:
a file the agent writes to `/tmp` is gone by its next call. Setting
`TMPDIR=/workspace/.tmp` does not help, because inside the cage only the
session's project directory is writable; `/workspace` itself is read-only.

So every variant sets `BASH_ENV=/opt/deepseek-harness-augmented/augmented-bash-env`
([scripts/augmented-bash-env](scripts/augmented-bash-env)). bash sources it
before each tool call. It points `TMPDIR` at `<project>/.tmp` (the topmost
writable directory between `$HOME` and the current directory), creating it if
needed. It persists, works from subdirectories, and lives on the workspace
mount, so it is not limited by the container's small `noexec` `/tmp` that the
Landlock sandbox exposes. It proves the directory writable with a probe file
of its own, created atomically by `mktemp` and removed again, so a named pipe
or symlink in `.tmp` cannot block or redirect it. It leaves `TMPDIR` alone when
that is already a writable directory, and does nothing outside
`$HOME/<project>`. Upstream sets `HOME=/workspace`, the workspace mount; if
you mount projects elsewhere, set `HOME` to that mount point too.

`.tmp` ignores itself: the script gives it a `.gitignore` containing `*` (only
when there is none; an existing one is never touched), so you do not need to
add `.tmp/` to your projects' `.gitignore`, which may not be yours to edit.
This matters beyond `git status`: dsh records each turn's file changes by
snapshotting every file git does not ignore into the container's `/tmp`
(`dsh-workspace-changes-*`), which is a 512 MB tmpfs in `compose.yaml`. A few
gigabytes of scratch files in an unignored `.tmp` fill it, and anything else
that needs `/tmp` then fails.

Upstream's `bwrap` image ships the same mechanism since
[runzhliu/deepseek-harness-docker#49](https://github.com/runzhliu/deepseek-harness-docker/pull/49)
(`BASH_ENV=/opt/deepseek-harness/bwrap-bash-env`, ported from this script).
Ours still replaces it, in every variant, for two reasons. Upstream's only
exists in the `bwrap` image, while ours gives all four variants the same rule.
And upstream also uses `$HOME/.tmp`, for sessions rooted at `/workspace`
itself, while ours never creates `/workspace/.tmp`, where scratch files from
every project would pile up. Apart from that rule the two scripts are the same
code.

**Your own `BASH_ENV` replaces ours.** If you set `BASH_ENV` (e.g. to an
environment file on a tools volume), source ours from it:

```bash
. /opt/deepseek-harness-augmented/augmented-bash-env
```

Source it instead of keeping a `TMPDIR` fallback of your own, not in addition
to one placed earlier: ours leaves an already-writable `TMPDIR` alone, so the
first fallback wins. Also make your file safe under `set -u`: agents often run
`bash -euo pipefail`, which aborts sourcing at the first unset variable (write
`${LD_LIBRARY_PATH:-}`, not `$LD_LIBRARY_PATH`), so everything after it,
`TMPDIR` included, is silently skipped.

**Leave `TMPDIR` out of your compose.** It does not reach the agent's shell,
because the script replaces it on every call. It does move the files of the
dsh server itself, which runs outside the cage: `dsh-workspace-changes-*`,
`dsh-spill-*` and similar, which can be hundreds of MB each. Unset, those go to
the container's 512 MB `/tmp`, which is what the examples above do and what
upstream does. Setting it to a directory on a share trades a bounded in-memory
budget for unbounded files that nothing prunes. If `/tmp` fills up, give that
tmpfs more room (`size=2g` in the `tmpfs:` entry) and watch it with
`docker exec <container> df -h /tmp`.

## Run

```bash
DSH_WORKSPACE=/abs/path/to/project docker compose up -d
docker compose logs deepseek-harness | grep 'dsh web:'
```

[compose.yaml](compose.yaml) mirrors upstream's hardened service: loopback-only
ports, read-only rootfs, `cap_drop: ALL`, `no-new-privileges`. Pick a variant
with `DSH_AUGMENTED_TAG` (`latest`, `ungoogled`, or an immutable tag); the
superagent variant has [its own overlay](#superagent-variant).

**Hosts without Landlock** (dsh's sandbox otherwise fails closed and every shell
call needs approval): use the bwrap variant and its overlay:

```bash
docker compose -f compose.yaml -f compose.bwrap.yaml up -d
```

[compose.bwrap.yaml](compose.bwrap.yaml) adds `seccomp=unconfined`,
`systempaths=unconfined` and `apparmor=unconfined` (a no-op without AppArmor);
capabilities stay dropped. On Ubuntu 23.10+ also set the host sysctl
`kernel.apparmor_restrict_unprivileged_userns=0`. History: we reported the
missing-Landlock case as runzhliu/deepseek-harness-docker#35, and upstream has
published the `-bwrap.N` variant since `0.2.1-alpha.1-r1`.

### Running as another user (e.g. Unraid `99:100`)

The image runs as `node` (uid 1000). To have the files the agent writes land
with your share's ownership, you can override `user:`. Three things then need
to follow, all verified on Unraid with `user: "99:100"`:

- **Move the Harness home.** The default `/home/node/.dsh` sits under a
  `drwx------` home owned by uid 1000, which another uid cannot enter, and the
  read-only rootfs means you cannot fix that at runtime. Set `DSH_HOME` to a
  volume of your own (mount it there instead of at `/home/node/.dsh`), and
  `NPM_CONFIG_CACHE` under it, and make the volume writable by your uid with a
  one-shot init container:

  ```yaml
  deepseek-harness-init:
    image: alpine:3
    user: "0:0"
    restart: "no"
    volumes: [dsh-home:/dsh]
    command: ["chown", "-R", "99:100", "/dsh"]
  deepseek-harness:
    user: "99:100"
    depends_on:
      deepseek-harness-init: { condition: service_completed_successfully }
    volumes: [dsh-home:/dsh, ...]
    environment:
      DSH_HOME: /dsh
      NPM_CONFIG_CACHE: /dsh/npm-cache
      GH_CONFIG_DIR: /dsh/gh
      GLAB_CONFIG_DIR: /dsh/glab-cli
      SHELL: /bin/bash
  ```

  `GH_CONFIG_DIR` and `GLAB_CONFIG_DIR` keep the `gh` and `glab` logins in
  the moved home: upstream's values stay under `/home/node/.dsh`, on the
  read-only rootfs (reported as
  [runzhliu/deepseek-harness-docker#58](https://github.com/runzhliu/deepseek-harness-docker/issues/58)).
  The superagent variant moves `GH_CONFIG_DIR` by itself when it still holds
  upstream's value.

- **Set `SHELL`.** Your uid has no `/etc/passwd` entry in the image. With
  `SHELL` unset, dsh asks the system for the user's login shell, and every
  sidebar terminal (**New terminal**, and plugins that open one) fails with
  `Could not open a sidebar terminal: … uv_os_get_passwd returned ENOENT`.
  `SHELL=/bin/bash` (or `/bin/sh`) avoids the lookup.
- **Expect other user lookups to fail.** Tools that need a passwd entry refuse
  to run, for instance `ssh` (`No user exists for uid 99`). Workarounds such as
  an `LD_PRELOAD` shim faking the entry are outside this image.

### Behind a reverse proxy, or with the desktop off

- **Reverse proxy** (Tailscale, Caddy, …): dsh checks the `Host`/`Origin`
  header, so add `--trusted-host <public name>` to `command:`. Restating
  `command:` replaces the image's `CMD`, so keep its arguments too:
  `["web", "--patch", "/opt/deepseek-harness/plugins/dsh-always-on/cordis.patch.yml", "--patch", "/opt/deepseek-harness/web.cordis.patch.yml", "--no-open", "--trusted-host", "<public name>"]`.
  Without the first `--patch`, dsh-always-on does not load.
  Since dsh 0.2.3 an undeclared name gets **403 on every route**, including
  the sign-in routes of dsh-oidc-login (before, only some routes checked it).
  A `forbidden` page *with* the name declared is a different check, the
  cross-site refusal. Inside the container,
  `curl -o /dev/null -w '%{http_code}\n' -H 'Sec-Fetch-Site: cross-site' -H 'Sec-Fetch-Mode: navigate' -H 'Sec-Fetch-Dest: document' http://127.0.0.1:3080/`
  answers 401 on this image (a page load is admitted, then asks for sign-in)
  and 403 on an older or a plain upstream one (item 1 above).
- **`DSH_DESKTOP_ENABLED=0`** turns off Xvfb, Chromium and noVNC, so ports 6080
  and 9222 never listen and [compose.yaml](compose.yaml)'s healthcheck stays
  unhealthy. Probe the web port alone:

  ```yaml
  healthcheck:
    test: ["CMD", "node", "-e", "fetch('http://127.0.0.1:3080/').then(r => process.exit(r.status === 401 ? 0 : 1)).catch(() => process.exit(1))"]
  ```

## Optional: sign in with Pocket ID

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

```bash
scripts/pocket-id-setup.sh ./pocket-id     # data dir + three generated secrets
cp .env.pocket-id.example .env             # then edit the URLs, e-mail, uid/gid
docker compose -f compose.yaml -f compose.pocket-id.yaml up -d
docker compose -f compose.yaml -f compose.pocket-id.yaml run --rm pocket-id-bootstrap
```

Reach dsh under the name in `DSH_OIDC_PUBLIC_URL`, and declare that name
with `--trusted-host` (see [Behind a reverse proxy](#behind-a-reverse-proxy-or-with-the-desktop-off)):
since dsh 0.2.3, `/auth/login` answers 403 without it.

**Tailnet only, no public port:** [compose.tsdproxy.yaml](compose.tsdproxy.yaml)
adds [tsdproxy](https://github.com/almeidapaulopt/tsdproxy) on top of this
overlay, so dsh and Pocket ID are served only on your Tailscale tailnet, each
with its own HTTPS name. The step-by-step guide, with its security model and
troubleshooting, is [docs/tailnet-pocket-id-tsdproxy.md](docs/tailnet-pocket-id-tsdproxy.md).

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


What the overlay enforces:

| Setting | Value | Why |
| --- | --- | --- |
| `ALLOW_USER_SIGNUPS` | `disabled` | only the admin creates accounts; no public sign-up |
| `EMAILS_VERIFIED` | `true` | dsh-oidc-login refuses an identity its provider marks unverified, and Pocket ID defaults this to `false` |
| `ANALYTICS_DISABLED`, `VERSION_CHECK_DISABLED` | `true` | no telemetry, no GitHub update checks |
| `TRUST_PROXY` | `true` | TLS is terminated in front of the container |
| `ENCRYPTION_KEY_FILE` | Docker secret | the key never appears in the environment or the compose file |
| container | `read_only`, `cap_drop: ALL`, `no-new-privileges`, loopback port | same posture as the dsh container |

**Sign out:** the plugin's own **Sign out** row sits at the end of
**Settings → General** and links to `/auth/logout` (it appears only when the
plugin is configured). dsh has no server-side session store, so that clears
this browser's cookie only.

Notes from a real deployment (each of these cost us a debugging session):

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
  setup: [docs/tailnet-pocket-id-tsdproxy.md](docs/tailnet-pocket-id-tsdproxy.md)).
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
  `dsh plugin --profile web add @louisremi/dsh-oidc-login@<version>` command.

## How it stays up to date

```
Renovate (every 2h, self-hosted in Actions)
  └─ PR per update: upstream images (3 pins, one PR) · yq/fzf/atuin/ocr (+ sha256 refresh)
                    · ocr (weekly, + sha256 refresh) · dsh plugins · dsh-superagent fork commit (+ sha256 refresh)
                    · npm CLIs · Python libs · Actions                                                       + "Dependency Dashboard" issue
       └─ CI: static checks → build 4 variants × amd64+arm64 → smoke test each → `images`
            ├─ green → GitHub auto-merge → main CI (build + smoke)
            │            └─ if the PR changed an upstream image pin → publish the 4 variant tags + moving tags
            │               and create the GitHub Release (generated notes)
            └─ red   → stays open until a maintainer pushes a fix to the PR (docs/maintenance/)
Weekly rebuild (Mon 04:00 UTC) picks up Debian security updates and any tool/plugin bump merged meanwhile;
it publishes (and creates a release) only if some variant's image inventory changed.
Other merged bumps do not publish by themselves. To ship them sooner, cut a release by hand:

    gh release create "$(scripts/next-tag.sh)" --generate-notes

CI then builds that commit and publishes the four variant tags for that N (plus the moving tags). The tag must be
the next free `<X-rN>-augmented.<N>` and the commit must be on `main`; otherwise the run fails before pushing anything
(and the release you created stays, without images: delete it and retry). A release on an older commit of `main`
is published under its own tags but does not move the moving tags. Push, weekly and manual runs only ever publish the
tip of `main`, so re-running an old run cannot republish old code.

Every other PR needs an approving review (or a deliberate admin bypass) before it merges.
```

Upstream sometimes publishes the variants of a release at different times. The
grouped upstream PR stays red, because static-check requires all three pins
to name the same release, until every variant exists.

### Why Renovate and not Dependabot

Dependabot opens PRs only, never issues. It can't follow `FROM ${ARG}`
([dependabot-core#4597](https://github.com/dependabot/dependabot-core/issues/4597)),
binaries downloaded from GitHub Releases, or packages installed inline by a
Dockerfile. It also treats `-rc`/`-alpha` tags as prereleases. Renovate
handles all of these with one config, and its Dependency Dashboard issue gives
the issue-based overview.

## Development

See [AGENTS.md](AGENTS.md). In short: `scripts/static-check.sh --online`, then
`docker buildx build --load --build-arg VARIANT=default -t dsh-aug:default . && scripts/smoke.sh dsh-aug:default default`.

Setting up this repository or a fork from scratch (secrets, Renovate app,
branch protection): see [SETUP.md](SETUP.md).

## Contributing

Contributions are welcome through [issues](https://github.com/louisremi/deepseek-harness-docker-augmented/issues) and [pull requests](https://github.com/louisremi/deepseek-harness-docker-augmented/pulls).
