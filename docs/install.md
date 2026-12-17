# Installing and running

- [Quick start](#quick-start)
- [Choosing an image](#choosing-an-image)
- [Hosts without Landlock](#hosts-without-landlock)
- [API keys and secrets from files](#api-keys-and-secrets-from-files)
- [Running as another user (e.g. Unraid `99:100`)](#running-as-another-user-eg-unraid-99100)
- [Behind a reverse proxy](#behind-a-reverse-proxy)
- [Turning the desktop off](#turning-the-desktop-off)
- [Tools that need configuration](#tools-that-need-configuration)
- [Native `ocr review` (optional)](#native-ocr-review-optional)
- [Your own `BASH_ENV`, and `TMPDIR`](#your-own-bash_env-and-tmpdir)
- [Updating](#updating)

## Quick start

From a clone of this repository:

```bash
DSH_WORKSPACE=/abs/path/to/project docker compose up -d
docker compose logs deepseek-harness | grep 'dsh web:'
```

Open the link the second command prints. [compose.yaml](../compose.yaml)
mirrors upstream's hardened service: loopback-only ports, read-only rootfs,
`cap_drop: ALL`, `no-new-privileges`. To reach the Harness from another
device, put it behind a reverse proxy (below), or keep it on your tailnet
([tailnet-pocket-id-tsdproxy.md](tailnet-pocket-id-tsdproxy.md)).

## Choosing an image

Pick a variant with `DSH_AUGMENTED_TAG`: `latest` (default), `bwrap`,
`ungoogled`, or an immutable tag to pin a release (see
[Variants and tags](../README.md#variants-and-tags)). The superagent variant
has [its own overlay and guide](superagent.md).

## Hosts without Landlock

dsh sandboxes the agent's shell with Landlock. Without it (e.g. Unraid), the
sandbox fails closed and every shell call needs approval. Use the bwrap
variant and its overlay:

```bash
docker compose -f compose.yaml -f compose.bwrap.yaml up -d
```

[compose.bwrap.yaml](../compose.bwrap.yaml) selects the `bwrap` tag and adds
`seccomp=unconfined`, `systempaths=unconfined` and `apparmor=unconfined` (a
no-op without AppArmor); capabilities stay dropped. On Ubuntu 23.10+ also set
the host sysctl `kernel.apparmor_restrict_unprivileged_userns=0`. History: we
reported the missing-Landlock case as runzhliu/deepseek-harness-docker#35, and
upstream has published the `-bwrap.N` variant since `0.2.1-alpha.1-r1`.

## API keys and secrets from files

`DEEPSEEK_API_KEY_FILE` (all variants) reads the DeepSeek API key from a file,
such as a Docker secret, instead of an environment variable. The entrypoint
reads it, strips `\r\n`, passes it to dsh as `DEEPSEEK_API_KEY` (which upstream
already reads from the environment) and drops `DEEPSEEK_API_KEY_FILE`, so the
key stays out of compose files and `docker inspect`. A key saved later in
**Settings → Models** still takes precedence, and a rotated secret applies on
restart.

For any other provider (such as an OpenAI-compatible endpoint configured
through `@deepseek-ai/dsh-llm-pi-ai` with `apiKeyEnv: MYPROVIDER_API_KEY`),
set `DSH_SECRET_<NAME>_FILE` (all variants). For every matching variable, the
entrypoint reads the file, strips trailing line endings (a multi-line secret
keeps its inner ones), exports `<NAME>` to dsh, and unsets
`DSH_SECRET_<NAME>_FILE`.

dsh keeps environment variables whose names contain `KEY`, `PASSWORD`,
`SECRET` or `TOKEN` (and every `DSH_*` one) out of the commands its agents
run; any other name reaches them, and the model can read it with `env`. Give
a secret such a name (`MYPROVIDER_API_KEY`, not `MYPROVIDER_CREDS`).

Both forms fail closed: setting both `<NAME>` and its `*_FILE` variable (or
both `DEEPSEEK_API_KEY_FILE` and `DSH_SECRET_DEEPSEEK_API_KEY_FILE`), or a
missing, unreadable or empty file, stops the container with a message.
`DSH_SECRET_<NAME>_FILE` also refuses invalid environment variable names, any
`<NAME>` ending in `_FILE` (`DEEPSEEK_API_KEY_FILE`,
`DSH_SUPERAGENT_GH_TOKEN_FILE`, …: those hold paths, not secrets), names that
change how the shell, the dynamic loader, Node.js or Python start (`PATH`,
`HOME`, `IFS`, `ENV`, `BASH_ENV`, `PS4`, `LD_*`, `GCONV_PATH`, `NODE_OPTIONS`,
`NODE_PATH`, `NODE_EXTRA_CA_CERTS`, `PYTHON*`, …) and the image's own settings
(`DSH_HOME`, `DSH_AGENTS_HOME`, `DSH_ALWAYS_ON`, `DSH_AUGMENTED_SEED`). This
guards against mistakes; it is not a security boundary, since whoever sets the
container's environment can set those variables directly.

In a `compose.override.yaml` (the superagent overlay uses
[a file of its own](superagent.md#declarative-setup-from-docker-compose)):

```yaml
services:
  deepseek-harness:
    secrets: [deepseek_api_key, myprovider_api_key]
    environment:
      DEEPSEEK_API_KEY_FILE: /run/secrets/deepseek_api_key
      DSH_SECRET_MYPROVIDER_API_KEY_FILE: /run/secrets/myprovider_api_key
secrets:
  deepseek_api_key: { file: ./secrets/deepseek_api_key }
  myprovider_api_key: { file: ./secrets/myprovider_api_key }
```

Note that `docker compose exec` bypasses the container entrypoint, so ad-hoc
commands such as `docker compose exec deepseek-harness dsh headless …` do not
inherit variables exported from `*_FILE` secrets (even though the running `dsh`
server process has them).

## Running as another user (e.g. Unraid `99:100`)

The image runs as `node` (uid 1000). To have the files the agent writes land
with your share's ownership, you can override `user:`. Three things then need
to follow, all verified on Unraid with `user: "99:100"`:

- **Move the Harness home.** The default `/home/node/.dsh` sits under a
  `drwx------` home owned by uid 1000, which another uid cannot enter, and the
  read-only rootfs means you cannot fix that at runtime. Set `DSH_HOME` to a
  volume of your own (mount it there instead of at `/home/node/.dsh`) —
  upstream derives `NPM_CONFIG_CACHE`, `GH_CONFIG_DIR` and `GLAB_CONFIG_DIR`
  under it automatically — and make the volume writable by your uid with a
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
      SHELL: /bin/bash
  ```

- **Set `SHELL`.** Your uid has no `/etc/passwd` entry in the image. With
  `SHELL` unset, dsh asks the system for the user's login shell, and every
  sidebar terminal (**New terminal**, and plugins that open one) fails with
  `Could not open a sidebar terminal: … uv_os_get_passwd returned ENOENT`.
  `SHELL=/bin/bash` (or `/bin/sh`) avoids the lookup.
- **Expect other user lookups to fail.** Tools that need a passwd entry refuse
  to run, for instance `ssh` (`No user exists for uid 99`). Workarounds such as
  an `LD_PRELOAD` shim faking the entry are outside this image.

## Behind a reverse proxy

With Tailscale, Caddy or any other proxy, dsh checks the `Host`/`Origin`
header, so add `--trusted-host <public name>` to `command:`. Restating
`command:` replaces the image's `CMD`, so keep its arguments too:

```yaml
command: ["web", "--patch", "/opt/deepseek-harness/plugins/dsh-always-on/cordis.patch.yml", "--patch", "/opt/deepseek-harness/web.cordis.patch.yml", "--no-open", "--trusted-host", "<public name>"]
```

Without the first `--patch`, dsh-always-on does not load.

Since dsh 0.2.3 an undeclared name gets **403 on every route**, including the
sign-in routes of dsh-github-login and dsh-oidc-login (before, only some routes checked it). A
`forbidden` page *with* the name declared is a different check, the cross-site
refusal this image patches: see
[Is my image patched?](remote-browser.md#is-my-image-patched).

## Turning the desktop off

`DSH_DESKTOP_ENABLED=0` turns off Xvfb, Chromium and noVNC, so ports 6080 and
9222 never listen and [compose.yaml](../compose.yaml)'s healthcheck stays
unhealthy. The entrypoint also switches `DSH_AGENTS_HOME` to a headless copy of
`AGENTS.md` that omits the local Browser/noVNC section; if you attach an
isolated browser sidecar, set `DSH_BROWSER_CDP_URL` (e.g.
`ws://browser:8787/devtools/browser`) to advertise only that CDP endpoint to
agents. Probe the web port alone:

```yaml
healthcheck:
  test: ["CMD", "node", "-e", "fetch('http://127.0.0.1:3080/').then(r => process.exit(r.status === 401 ? 0 : 1)).catch(() => process.exit(1))"]
```

The noVNC port 6080 has no authentication of its own: never publish it.

## Tools that need configuration

- **`gh` and `glab`** (shipped by upstream) keep their logins in the Harness
  home (`GH_CONFIG_DIR=/home/node/.dsh/gh`,
  `GLAB_CONFIG_DIR=/home/node/.dsh/glab-cli`), so `gh auth login` survives a
  restart.
- **`ocr`** (OpenCodeReview) is meant to be driven in **delegation mode**,
  which needs no provider setup: `ocr delegate preview --format json` lists the
  changed files worth reviewing, `ocr delegate rule --format json <path...>`
  returns the review rules that apply to them, and the agent (inside dsh, with
  its own model) reviews the diffs and reports the findings. Delegate mode
  writes nothing to `$HOME` and makes no network calls. The native pipeline
  (`ocr review`, which calls an LLM itself) is not configured: to use it, see
  [Native `ocr review`](#native-ocr-review-optional). Telemetry is off by
  default (enable it only with `OCR_ENABLE_TELEMETRY=1` or
  `telemetry.enabled: true` in its config file), and the binary has no update
  check or self-updater.
- **The model-facing `AGENTS.md`.** dsh loads a shared user-global
  `$DSH_AGENTS_HOME/AGENTS.md` after your `$DSH_HOME/AGENTS.md`. The image sets
  `DSH_AGENTS_HOME=/opt/deepseek-harness-augmented/agents` (read-only, so it
  always matches the image). When `DSH_DESKTOP_ENABLED=0` (always true on the
  `superagent` variant), the entrypoint serves a headless copy with no local
  Browser/noVNC section, and appends a sidecar Browser section only when
  `DSH_BROWSER_CDP_URL` is configured. Your own `~/.dsh/AGENTS.md` still loads
  first, and project `AGENTS.md` files take precedence. To use a shared root of
  your own instead, override `DSH_AGENTS_HOME`, e.g. `/workspace/.agents` (an
  explicit override is left untouched by the entrypoint).

## Native `ocr review` (optional)

The image configures no LLM provider for `ocr`. To let `ocr review` call one
itself, reuse the provider the Harness already uses. Give `ocr` a config file
from your compose file and point `OCR_HOME` at its folder. The file holds four
values and no secret: the key stays in the Docker secret, and `ocr` reads it
on each run through `api_key_cmd`.

Write the file next to your compose file, as `ocr-config.json`:

```json
{
  "provider": "harness",
  "custom_providers": {
    "harness": {
      "url": "https://llm.example.com/v1",
      "protocol": "openai",
      "model": "vendor/Model-Name",
      "api_key_cmd": "cat /run/secrets/myprovider_api_key"
    }
  }
}
```

and mount it with `file:`:

```yaml
services:
  deepseek-harness:
    environment:
      OCR_HOME: /opt/ocr            # outside /workspace
    configs:
      - source: ocr_config
        target: /opt/ocr/config.json
configs:
  ocr_config:
    file: ./ocr-config.json
```

Use `file:`, not an inline `content:` block: Compose refuses `content:` on a
service with `read_only: true`, as in this repository's compose files
(`` `file` is the sole supported option ``).

The values come from what you gave dsh:

| `ocr` field | DeepSeek (dsh's built-in provider) | A `@deepseek-ai/dsh-llm-pi-ai` provider row |
| --- | --- | --- |
| `url` | `https://api.deepseek.com`, or your `DEEPSEEK_BASE_URL` | `baseURL` |
| `protocol` | `openai` | from `api`: `openai-completions` → `openai`; `openai-responses`, `azure-openai-responses` → `openai-responses`; `anthropic-messages` → `anthropic` |
| `model` | `deepseek-v4-flash` (dsh's default), or the model you use | one of `models[].id` |
| `api_key_cmd` | `cat <path given in DEEPSEEK_API_KEY_FILE>` | `cat <path given in DSH_SECRET_<apiKeyEnv>_FILE>` |

- **The key must come from a file**, as described in
  [API keys and secrets from files](#api-keys-and-secrets-from-files). dsh
  strips variables whose names contain `KEY` or `TOKEN` from the agent's
  shell, so an inline `DEEPSEEK_API_KEY`, `printenv` in `api_key_cmd`, or
  ocr's own `OCR_LLM_TOKEN` cannot reach `ocr` there. The secret file is
  readable: dsh's sandbox limits writes, not reads. Never put `api_key` in
  the config file. A key saved only in **Settings → Models** is not visible
  to `ocr`.
- **Use a provider name that is not built into `ocr`** (`ocr llm providers`
  lists them; `harness` is not one). A built-in name is looked up under
  `providers` instead of `custom_providers`.
- **Native review spends API tokens**, and anything an agent runs can use the
  key. The image's model-facing instructions tell agents to prefer delegation
  mode and to run `ocr review` only when asked.
- **Check it** with `ocr llm test`, from a session or from
  `docker compose exec deepseek-harness ocr llm test`. If it reports
  `no valid LLM endpoint configured`, check that `/opt/ocr/config.json`
  exists in the container. A `docker compose up` that failed (for instance
  on a `content:` config) leaves a container that a later `up -d` starts
  as it is, without the config: run `docker compose up -d --force-recreate`.
- **`ocr review` exits with status 1** even when the review succeeds. `ocr`
  saves each review session under `$OCR_HOME/sessions`, and nothing an
  agent runs can write there: dsh's sandbox makes every path outside the
  project read-only, a `tmpfs` at that path included. After the results and
  the `Review complete:` line, `ocr` prints
  `finalize session: create session writer: create session dir: … read-only file system`.
  The findings are complete: read that summary line, not the exit status.
  Without a saved session, `ocr session` and `ocr review --resume` have
  nothing to work with.
- Behind the Superagent's egress allowlist
  ([compose.superagent-egress.yaml](../compose.superagent-egress.yaml)), the
  provider's host must be allowed, as it already is for dsh.

For a one-off setup without editing compose, `ocr`'s own commands write the
same file:

```bash
ocr config set provider harness
ocr config set custom_providers.harness.url https://llm.example.com/v1
ocr config set custom_providers.harness.protocol openai
ocr config set custom_providers.harness.api_key_cmd "cat /run/secrets/myprovider_api_key"
ocr config set model vendor/Model-Name
```

Without `OCR_HOME`, they write `$HOME/.opencodereview/config.json`, which is
on the workspace volume (`/workspace`). On the Superagent variant, that folder
is the repository checkout, so the file can block a later clone or end up in
a commit. Prefer the compose form there.

## Your own `BASH_ENV`, and `TMPDIR`

The image sets `BASH_ENV` so that every agent shell gets a persistent
per-project `TMPDIR` (`<project>/.tmp`, ignored by git).

- **If you set `BASH_ENV` yourself** (e.g. to an environment file on a tools
  volume), it replaces ours: source ours from it, instead of keeping a
  `TMPDIR` fallback of your own:

  ```bash
  . /opt/deepseek-harness-augmented/augmented-bash-env
  ```

  Make your file safe under `set -u`: agents often run `bash -euo pipefail`,
  which aborts sourcing at the first unset variable (write
  `${LD_LIBRARY_PATH:-}`, not `$LD_LIBRARY_PATH`), so everything after it,
  `TMPDIR` included, is silently skipped.
- **Leave `TMPDIR` out of your compose.** It does not reach the agent's shell,
  and it moves the dsh server's own large temporary files (change snapshots,
  spills) off the container's bounded 512 MB `/tmp` to a place nothing prunes.
  If `/tmp` fills up, give that tmpfs more room (`size=2g` in the `tmpfs:`
  entry) and watch it with `docker exec <container> df -h /tmp`.
- Upstream sets `HOME=/workspace`, the workspace mount. If you mount projects
  elsewhere, set `HOME` to that mount point too.

## Updating

Pull the new image and recreate the container (`docker compose pull && docker
compose up -d`). The moving tags (`latest`, `bwrap`, `ungoogled`,
`superagent`) follow every publish; an immutable tag stays put until you change
it.

**Your Harness home is yours.** At start-up, a Harness home (`/home/node/.dsh`,
named volume or bind mount) **without** a `web` profile gets a copy of the
image's profile and pnpm store. An **existing** profile is never modified, so a
newer image does not add a newly bundled plugin to it. Instead the logs print
the command for every bundled plugin it lacks, and for a plugin to remove:

```bash
docker compose exec deepseek-harness dsh plugin --profile web add @louisremi/dsh-github-login@<version>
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
