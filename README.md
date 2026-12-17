<img src="docs/logo.svg" alt="DSH Software Factory" width="128">

# DSH Software Factory

[![CI](https://github.com/louisremi/dsh-software-factory/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/louisremi/dsh-software-factory/actions/workflows/ci.yml)
[![Docker pulls](https://img.shields.io/docker/pulls/louisremi/dsh-software-factory)](https://hub.docker.com/r/louisremi/dsh-software-factory)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

**An always-on harness for individual developers AND a software factory for an entire team.** `docker.io/louisremi/dsh-software-factory` is a drop-in
derivative of [runzhliu/deepseek-harness-docker](https://github.com/runzhliu/deepseek-harness-docker),
the community container of [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) with built-in [Superagent](https://github.com/deepseek-ai/dsh-superagent-prototype).
It adds a full developer toolbox, curated
plugins and GitHub sign-in (with self-hosted passkey OIDC as an alternative), changes upstream only where it has to, and
rebuilds itself whenever upstream, a tool or a plugin releases.

## Quick start

```bash
git clone https://github.com/louisremi/dsh-software-factory && cd dsh-software-factory
DSH_WORKSPACE=/abs/path/to/project docker compose up -d
docker compose logs deepseek-harness | grep 'dsh web:'   # open the link it prints
```

Hosts without Landlock (e.g. Unraid), reverse proxies, API key secrets,
running as another user, updating: [docs/install.md](docs/install.md).

## What it adds to the Harness

- **File handling for a remote browser.** The Harness runs in a container, so
  stock dsh's "Show in folder" and "Open in app" buttons lead nowhere. Here you
  get **Download**, an in-browser **Edit**, **Upload**, rename, delete with
  restore and folder download as .zip, right in the Files tree
  ([dsh-always-on](docs/plugins.md#dsh-always-on-on), switched on).
- **The tools a coding agent reaches for daily**: fd, bat, tmux, shellcheck,
  database clients, the Docker CLI, yq, TypeScript, Vite, ESLint, Playwright,
  pandas and more ([full list below](#developer-tools)).
- **Curated plugins, pre-installed**: a Git panel, per-project MCP servers,
  ChatGPT/Claude/Copilot subscriptions as model providers, the community
  plugin market… One click on the **Plugins** page turns them on, no download
  needed ([list below](#bundled-plugins)).
- **An agent that knows where it runs.** A model-facing
  [AGENTS.md](agents/AGENTS.md) tells the agent about the read-only system,
  the tools it has, how to install more without root, and how to hand files
  back to you. Scratch files get a persistent, git-ignored `.tmp` in each
  project.

## Use it from your phone

- **The installed Android PWA works.** Stock dsh answers the PWA's launch, a
  link from another site or the return from a sign-in provider with a blank
  `forbidden` page, and its `Strict` cookie keeps the PWA signed out. Two small
  patches, tested against millions of requests, fix both without opening the
  API to other sites ([docs/remote-browser.md](docs/remote-browser.md)).
- **Sign in with GitHub from any device (recommended)**, through a
  zero-permission GitHub App (**"Login with GitHub"** button for an allowlisted
  set of accounts), instead of copying a token link around. No extra container
  needed; the plugin ships switched on in every variant and stays inert until
  configured ([docs/github-login.md](docs/github-login.md)).
- **Or self-host passkey sign-in (alternative)**, through Pocket ID and OpenID
  Connect. That plugin also ships switched on and stays inert until configured
  ([docs/pocket-id.md](docs/pocket-id.md)).

## Optional extras

- **Tailnet only**: serve dsh and Pocket ID on your Tailscale tailnet, with no
  public port ([guide](docs/tailnet-pocket-id-tsdproxy.md)).
- **Docker for the agent**: let the agent run test containers through a
  Docker-in-Docker sidecar, never the host's socket — either VM-isolated with
  Kata Containers ([guide](docs/kata-docker.md)) or unprivileged with Sysbox
  ([guide](docs/sysbox-docker.md)).
- **Superagent**: an autonomous agent that turns a GitHub repository's issues
  into pull requests ([below](#superagent-variant)).

## Why you can rely on it

- **Close to upstream.** Every image is upstream's image of the same release
  plus a short, documented list of additions. Upstream's entrypoint, users,
  ports and sandbox stay as they are.
- **Your Harness home is never touched.** A newer image never modifies an
  existing home; its logs tell you what you could add.
- **Everything is pinned.** Exact versions for every package and plugin, and a
  sha256 check, for both amd64 and arm64, of every binary downloaded.
- **Every change is built and tested.** All four variants are built for amd64
  and arm64 and smoke-tested in CI before anything merges.
- **Patches fail loudly.** The two patches check the code they change; if
  upstream changes it, the build fails instead of shipping a broken image.
- **Hardened by default.** The example compose keeps upstream's posture:
  loopback-only ports, read-only root filesystem, all capabilities dropped,
  `no-new-privileges`.
- **Always current**, with no manual step ([below](#how-it-stays-up-to-date)).

## Bundled plugins

| Plugin | On? | What it does |
| --- | --- | --- |
| [dsh-always-on](docs/plugins.md#dsh-always-on-on) | on | Download, Edit, Upload and file management in place of the desktop-only buttons. |
| [dsh-github-login](docs/plugins.md#dsh-github-login-on) | on | **Recommended sign-in:** "Login with GitHub" button backed by a zero-permission GitHub App. Inert until `DSH_GITHUB_AUTH_CLIENT_ID` is set. |
| [dsh-oidc-login](docs/plugins.md#dsh-oidc-login-on) | on | Alternative sign-in through an OpenID Connect provider such as Pocket ID. Inert until `DSH_OIDC_ISSUER` is set. |
| [dshmarket](docs/plugins.md#dshmarket-off) | off | Community plugin market. |
| [dsh-plugin-subscriptions](docs/plugins.md#dsh-plugin-subscriptions-off) | off | ChatGPT (Codex), Claude, Grok, Copilot and Antigravity subscriptions as model providers. |
| [dsh-git-panel](docs/plugins.md#dsh-git-panel-off) | off | IDE-style Git panel: history graph, commit, stage, stash, diffs. |
| [dsh-plugin-chrome-controller](docs/plugins.md#dsh-plugin-chrome-controller-off) | off | Lets the agent drive your own Chrome through a companion extension. |
| [dsh-workspace-mcp](docs/plugins.md#dsh-workspace-mcp-off) | off | Per-project MCP servers from `.dsh/mcp.servers.yml` (it runs the commands listed there: trusted projects only). |

Turn plugins on from the sidebar's **Plugins** page. Details, settings and
caveats: [docs/plugins.md](docs/plugins.md).

## Developer tools

_Debian packages_:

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
| `docker`, `docker-compose` | Docker CLI plus `docker compose` and `docker buildx` plugins (client only; to give it a daemon, see [docs/kata-docker.md](docs/kata-docker.md) or [docs/sysbox-docker.md](docs/sysbox-docker.md)) |
| `pkg-config` | Build-time library discovery |

_Release binaries_, sha256-pinned per architecture:

| Tool | What it's for |
| --- | --- |
| `gh`* | GitHub CLI: PRs, issues, releases from the terminal |
| `glab`* | GitLab CLI: merge requests, issues, pipelines from the terminal |
| `yq` | Mike Farah's YAML/JSON/XML processor |
| `fzf` | Fuzzy finder |
| `atuin` | Shell-history client (installed without account setup or shell integration) |
| `ocr` | [OpenCodeReview](https://github.com/alibaba/open-code-review): picks the files and review rules, the agent's own model reviews ([no API key needed](docs/install.md#tools-that-need-configuration)) |

\* Shipped by upstream, listed for completeness.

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
| `playwright` | Browser automation, Node and Python; uses upstream's Chromium (or a browser sidecar on `superagent`) |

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

## Superagent variant

The `superagent` image adds the
[DSH Super Agent prototype](https://github.com/deepseek-ai/dsh-superagent-prototype),
a research prototype by DeepSeek: an orchestrator that watches a GitHub
repository (or Feishu chats), decides which requests become work under a
Policy you write, and runs an agent session per ticket. We build
[our fork](https://github.com/louisremi/dsh-superagent-prototype) (branch
`augmented`) with container fixes, owner-only access to its panel, and
declarative setup, and remove Chromium, `chromium-docker` and the Xvfb/noVNC
desktop stack (use an isolated browser sidecar if Executors need a browser).
It starts **paused, with every source off**, and can be
configured entirely from Docker Compose, in its own project and volumes, apart
from your personal Harness. Setup, hardening and threat model:
[docs/superagent.md](docs/superagent.md).

## Variants and tags

| Variant | Use it when | Moving tag | Immutable tag |
| --- | --- | --- | --- |
| **default** | your host kernel has Landlock (most Linux distributions) | `latest` | `<X-rN>-augmented.<N>` |
| **bwrap** | it doesn't (e.g. Unraid): bubblewrap sandbox instead | `bwrap` | `<X-rN>-bwrap.<B>-augmented.<N>` |
| **ungoogled** | you prefer ungoogled-chromium as the built-in browser | `ungoogled` | `<X-rN>-ungoogled.<U>-augmented.<N>` |
| **superagent** | you want the [Superagent](#superagent-variant) (built on bwrap) | `superagent` | `<X-rN>-bwrap.<B>-superagent-augmented.<N>` |

Each immutable tag is the upstream tag it is built from plus
`-augmented.<N>`, where `N` counts publishes of that upstream release. Images
are linux/amd64 and linux/arm64, and each publish has a
[GitHub Release](https://github.com/louisremi/dsh-software-factory/releases).
Upstream's `-market` image is not derived: its plugin market ships here as a
plugin.

## How it stays up to date

DeepSeek releases [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness);
runzhliu packages it in
[deepseek-harness-docker](https://github.com/runzhliu/deepseek-harness-docker).
[Renovate](https://github.com/renovatebot/renovate), which checks for updates
several times a day, opens a pull request here that moves the image to the new
upstream release. CI builds all four variants for both architectures and
smoke-tests each one; when everything is green, Renovate merges the pull
request automatically, and the new images and their GitHub Release are
published. Bundled tools, libraries and plugins
follow the same path, and a weekly rebuild picks them up with the latest
Debian security updates. A failing update is never merged: it waits for a fix.

```mermaid
flowchart LR
  dsh["DeepSeek releases dsh"] --> up["runzhliu publishes<br/>deepseek-harness images"]
  up --> pr["Renovate opens a PR here"]
  deps["A tool, library or<br/>plugin releases"] --> pr
  pr --> ci["CI: 4 variants × 2 architectures,<br/>built and smoke-tested"]
  ci -- green --> merge["Auto-merge"]
  merge -- "upstream release" --> pub["New images +<br/>GitHub Release"]
  merge -- "other updates" --> weekly["Weekly rebuild<br/>+ Debian security updates"]
  weekly --> pub
```

Details for maintainers: [docs/maintenance/releases.md](docs/maintenance/releases.md).

## Credits

This project only packages other people's work:

- [DeepSeek](https://github.com/deepseek-ai) for
  [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) and the
  [DSH Super Agent prototype](https://github.com/deepseek-ai/dsh-superagent-prototype).
- [runzhliu](https://github.com/runzhliu) and the contributors of
  [deepseek-harness-docker](https://github.com/runzhliu/deepseek-harness-docker),
  the images this one is built on.
- The authors of the bundled plugins:
  [dsh-market](https://github.com/dsh-market/dsh-market),
  [V1ki](https://github.com/V1ki/dsh-plugin-subscriptions),
  [xbzbing](https://github.com/xbzbing/dsh-git-panel),
  [cyberofficial](https://github.com/cyberofficial/dsh-plugin-chrome-controller) and
  [Momojie-S](https://github.com/Momojie-S/dsh-workspace-mcp).
- [Pocket ID](https://pocket-id.org), [tsdproxy](https://github.com/almeidapaulopt/tsdproxy),
  [Kata Containers](https://katacontainers.io/) and
  [Sysbox](https://github.com/nestybox/sysbox), used by the optional
  deployments.

## Development

See [AGENTS.md](AGENTS.md). In short: `scripts/static-check.sh --online`, then
`docker buildx build --load --build-arg VARIANT=default -t dsh-aug:default . && scripts/smoke.sh dsh-aug:default default`.

Setting up this repository or a fork from scratch (secrets, Renovate app,
branch protection): see [SETUP.md](SETUP.md).

## Contributing

Contributions are welcome through [issues](https://github.com/louisremi/dsh-software-factory/issues) and [pull requests](https://github.com/louisremi/dsh-software-factory/pulls).

## License

[MIT](LICENSE), like DeepSeek Harness and deepseek-harness-docker.
