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
| `DSH_SUPERAGENT_TRUSTED_HOSTS` | The panel API behind a reverse proxy name (e.g. tsdproxy). A bare name matches only an `https://` Origin; list a plain-HTTP proxy as `http://<name>` |
| Model catalog on dsh 0.2.3+ | Reads `ctx.modelController.catalog()` with fallback to `sessionController.modelCatalog()` so model suggestions work on 0.2.3+ |
| Declarative first-start seeding (`./seed`) & default workspace | Seeds `orchestrator.sqlite` from env vars and/or a YAML/JSON seed file, and registers the repo directory once in `workspaceRegistry` |
| Pinned `login:id` GitHub allowed accounts | Pins allowed GitHub senders to their numeric account ID so a renamed or re-registered login cannot inherit access |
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
removes the Chromium, `chromium-docker`, Xvfb and noVNC packages
(`DSH_DESKTOP_ENABLED=0`, `CHROMIUM_FLAVOR=none`), so the image ships no
`--no-sandbox` browser for a prompt-injected Executor to launch, and bakes a
copy of `agents/AGENTS.md` that says there is no browser. It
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
ports. Write the agent's GitHub token to `./secrets/superagent_gh_token` (and,
recommended, your model/auth keys under `./secrets/`) and mount them through
`compose.superagent.secrets.yaml` (git-ignored; the example is in the header of
[compose.superagent.yaml](../compose.superagent.yaml)) with one more `-f`, not a
`compose.override.yaml`: Compose ignores that one whenever `-f` is given, and
loads it into the personal Harness.

```bash
cp .env.superagent.example .env.superagent && $EDITOR .env.superagent
mkdir -p secrets && (umask 077 && cat > secrets/superagent_gh_token)  # paste PAT, then Ctrl-D
# Compose mounts it with this owner and mode 0600, and the container runs as
# uid 1000 (with `user:`, that uid instead): unless that is you, give it the
# file (as root, e.g. on Unraid, without sudo).
[ "$(id -u)" = 1000 ] || sudo chown 1000:1000 secrets/superagent_gh_token
# The smallest secrets file: the GitHub token only. The header of
# compose.superagent.yaml shows how to add the DeepSeek key (then remove
# DEEPSEEK_API_KEY from .env.superagent) and the sign-in client secret.
cat > compose.superagent.secrets.yaml <<'EOF'
services:
  deepseek-harness:
    secrets: [superagent_gh_token]
    environment:
      DSH_SUPERAGENT_GH_TOKEN_FILE: /run/secrets/superagent_gh_token
secrets:
  superagent_gh_token: { file: ./secrets/superagent_gh_token }
EOF
# Hosts WITH Landlock (add -f compose.bwrap.yaml before compose.superagent.yaml on hosts without Landlock):
docker compose --env-file .env.superagent \
  -f compose.yaml -f compose.superagent.yaml -f compose.superagent.secrets.yaml up -d
```

Four settings cover a complete zero-UI GitHub deployment:

- `DEEPSEEK_API_KEY_FILE` (Docker secret, recommended; all variants, see
  [the install guide](install.md#api-keys-and-secrets-from-files))
  or `DEEPSEEK_API_KEY`: supplies the DeepSeek API key to dsh's credential
  resolver (a key saved later in **Settings → Models** still takes precedence,
  and rotating the secret takes effect on restart). For non-DeepSeek providers,
  use `DSH_SECRET_<NAME>_FILE` (below).
- `DSH_SUPERAGENT_GH_TOKEN_FILE` (Docker secret, mounted via
  `compose.superagent.secrets.yaml`): authenticates `gh` into `$GH_CONFIG_DIR`
  via `gh auth login --with-token` and is unset before `dsh` starts (because
  dsh-superagent strips `GH_TOKEN`/`GITHUB_TOKEN` from worker shells). Use a
  **classic** personal access token of the agent account with the `repo`,
  `read:org` and `notifications` scopes: gh refuses a classic token without
  `read:org`, and the GitHub Source polls notifications, which fine-grained
  tokens cannot read. Without Swarm, Compose mounts the file with its host
  owner and mode, so it must be readable by the container's user (`node`, uid
  1000, or the uid of a `user:` override such as Unraid's `99:100`); otherwise
  the container stops with "is missing or unreadable". Keep it `0600` and
  `chown` it to that uid, as the quick start does. If gh cannot log in with
  it, the container stops with a message. A rotated secret re-authenticates
  automatically; a manual `gh auth login` is left untouched. Plain-text
  `DSH_SUPERAGENT_GH_TOKEN` has been removed (setting it refuses to start);
  migrate by moving the token to `./secrets/superagent_gh_token` and setting
  `DSH_SUPERAGENT_GH_TOKEN_FILE` — the stored login hash marker keeps an
  unchanged token from logging in again.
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
- `DSH_SUPERAGENT_GITHUB_ALLOWED`: comma-separated GitHub logins (or
  `login:id` to pin each account's numeric ID) allowed to request work. When
  **both** `REPOSITORY` and `ALLOWED` are set on a fresh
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
`DSH_SUPERAGENT_REPO_DIR`, `DSH_SUPERAGENT_TICKET_ROOT` (below) and
`DSH_SUPERAGENT_AUTO_CLONE=0`.

### Ticket directories

Each Ticket's Executor works in its own directory (with the default prepare
command, a `git worktree` of the checkout), under the **Execution → Ticket
directory root** setting. The plugin's own default is
`$DSH_HOME/state/superagent/work`, in the Harness home; this image seeds
`/workspace/.superagent-tickets` instead, beside the checkout
`/workspace/<repo>`. Under `/workspace`, a Docker daemon that mounts only the
workspace ([below](#running-docker-containers-inside-tests-kata-containers-or-sysbox)) sees a
Ticket's files at the same path, and the worktree's `.git` reaches the
checkout's. `DSH_SUPERAGENT_TICKET_ROOT` (an absolute path) or the seed file's
`executor.directory` choose another root; an empty `executor.directory` keeps
the plugin's default. With `DSH_SUPERAGENT_REPO_DIR=/workspace` the root lies
inside the checkout: add `.superagent-tickets/` to its `.git/info/exclude`.

An Executor's shell gets `TMPDIR=<ticket>/.tmp`, which ignores itself for git,
when its Ticket lives under one of the roots above: the seeded one, the
plugin's default, or `DSH_SUPERAGENT_TICKET_ROOT`. A root set only in the
panel or in the seed file's `executor.directory` is not recognized (#375):
Tickets there may share one `.tmp` or get no `TMPDIR` at all.

Like every declarative setting, this only seeds a fresh volume. To move an
existing deployment, see
[Moving the ticket directory root](#moving-the-ticket-directory-root).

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

### Provider overlay example

[superagent/provider.example.patch.yml](../superagent/provider.example.patch.yml)
is a complete, annotated overlay for an OpenAI-compatible provider. Copy it,
rename `myprovider`, and add it to `command:` **after** the image's two patches,
with a read-only mount (the commented lines in
[compose.superagent.yaml](../compose.superagent.yaml) show where):

```yaml
services:
  deepseek-harness:
    command:
      - web
      - --patch
      - /opt/deepseek-harness/plugins/dsh-always-on/cordis.patch.yml
      - --patch
      - /opt/deepseek-harness/web.cordis.patch.yml
      - --patch
      - /opt/superagent/myprovider.patch.yml
      - --no-open
    volumes:
      - ./superagent/myprovider.patch.yml:/opt/superagent/myprovider.patch.yml:ro
    environment:
      # provider/model[:effort], split on the FIRST "/": a model id that
      # contains "/" works.
      DSH_SUPERAGENT_EXECUTOR_MODEL: myprovider/vendor/Model-Name:high
```

Points that are easy to miss:

- `apiKeyEnv` must match the `<NAME>` in `DSH_SECRET_<NAME>_FILE` and contain
  `KEY` or `TOKEN`, so that dsh keeps the variable out of agent shells.
- `DSH_SUPERAGENT_EXECUTOR_MODEL=myprovider/vendor/Model-Name:high` parses as
  provider `myprovider`, model `vendor/Model-Name`, effort `high`, although the
  model id contains a `/`.
- `agent-default-model` sets the default of interactive sessions; the
  Superagent's Executor model (and the Eval model) are set separately, by
  `DSH_SUPERAGENT_EXECUTOR_MODEL` / `DSH_SUPERAGENT_EVAL_MODEL`.
- `reasoningEfforts` lists the effort levels the model offers (`null` is sent as
  "no value"), and `compat.thinkingFormat: deepseek` is only for models that
  return DeepSeek-style reasoning output. Leave both out for a model without
  reasoning control.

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

## Signing in to the Superagent panel

The recommended way for collaborators to sign in to the Superagent web UI is
**"Login with GitHub"** ([docs/github-login.md](github-login.md)), backed by a
zero-permission GitHub App:

- `DSH_GITHUB_AUTH_ALLOWED_USERS` lists the owners who may sign in (pin
  `login:id`). A fresh state also takes it as the allowed senders of the GitHub
  Source unless `DSH_SUPERAGENT_GITHUB_ALLOWED` or a seed file is set (with a
  repository, that enables the Source; see
  [github-login.md](github-login.md#superagent-variant-composesuperagentyaml)).
- Configure `DSH_GITHUB_AUTH_CLIENT_ID`, `DSH_GITHUB_AUTH_CLIENT_SECRET_FILE`
  (in `compose.superagent.secrets.yaml`) and `DSH_GITHUB_AUTH_PUBLIC_URL`, and
  declare the public hostname in both `DSH_SUPERAGENT_TRUSTED_HOSTS` and
  `--trusted-host`.
- Works behind [compose.superagent-egress.yaml](../compose.superagent-egress.yaml)
  with no allowlist changes (`github.com` and `api.github.com` are already
  allowed).

If you prefer a self-hosted OIDC provider instead of GitHub,
`@louisremi/dsh-oidc-login` ([docs/pocket-id.md](pocket-id.md)) works as an
alternative and its session is also accepted as an owner by the panel API.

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

## Friction logs (opt-in)

To help improve the harness while it is being developed, set
`DSH_SUPERAGENT_FRICTION_LOGS=1` (`1`/`true`/`yes` to enable;
`0`/`false`/`no` or unset to disable; off by default) in `.env.superagent` or
[compose.superagent.yaml](../compose.superagent.yaml). Unlike the seed-once
declarative settings, this is a live runtime toggle: it takes effect on restart
even on existing volumes, and disabling it restores the default instructions on
the next restart.

When enabled on the `superagent` variant, `augmented-entrypoint` switches
`DSH_AGENTS_HOME` to a baked, read-only directory
(`/opt/deepseek-harness-augmented/agents-friction`) that appends
[superagent/friction-log.md](../superagent/friction-log.md) to
[agents/AGENTS.md](../agents/AGENTS.md). That reaches both Superagent Worker
sessions and interactive sessions in the container. An invalid boolean value or
a custom `DSH_AGENTS_HOME` (a trailing slash on the default path is fine)
fails closed at startup; on non-`superagent` variants the variable logs a
warning and is ignored whatever its value.

- **What gets filed:** before finishing a task or handing off a ticket, if the
  agent hit friction with the harness, container tools, sandbox, `AGENTS.md` or
  `dsh-superagent` (not bugs in the watched project itself), it files at most
  one `[friction]` issue per session on `louisremi/dsh-software-factory`, using
  the container's existing `gh` authentication. It first searches open issues
  and comments on an existing one instead of duplicating it. It tries
  `--label friction-log` and, if labeling fails, checks that the issue was not
  created anyway before retrying without the label. Smooth sessions file
  nothing, and failures to authenticate or create an issue are skipped without
  failing the task. On the watched repository the agent says in its final
  handoff only that a friction report was filed, without a link.
- **Token requirements:** filing needs a token that may open issues on
  `louisremi/dsh-software-factory`. A fine-grained token scoped to your single
  target repository (the hardening advice above) cannot, so every attempt is
  skipped silently and nothing is reported; a classic token with `public_repo`
  works but is broader than that advice. Labels only apply when the account
  has triage rights on the repository: GitHub drops them silently for other
  accounts, and you cannot create the label on a repository you do not
  maintain. They matter only when the Superagent watches
  `louisremi/dsh-software-factory` itself.
- **Disclosures that cannot be redacted:** each issue is publicly authored by
  the container's GitHub account, with its login, creation time and activity
  pattern. A bot account named after your organization or project therefore
  links your deployment to it, however clean the issue body is. Use a generic
  account name if that matters.
- **Privacy and prompt-injection caveat:** `louisremi/dsh-software-factory` is
  a public repository. The instructions require strict redaction (no target
  repository name/URL, issue/PR links, source code, proprietary file paths,
  secrets, tokens, hostnames or user identities; only generic harness friction
  plus image/dsh/superagent version metadata). Because redaction is
  prompt-enforced rather than a technical filter, weigh the data-leakage and
  prompt-injection risks before enabling it on repositories with sensitive code
  or untrusted public contributors. `api.github.com` is on the egress
  allowlist, so the egress overlay does not stop a prompt-injected agent from
  posting there. If the Superagent watches `louisremi/dsh-software-factory`
  itself, keep the agent's GitHub account out of `allowed` (and keep proactive
  `eval.mode` in mind) so its own friction issues do not loop back as work.

## Running Docker containers inside tests (Kata Containers or Sysbox)

If the repository's test suite spins up disposable containers (for example
`postgres:16-alpine`), attach a `docker:29-dind` sidecar (never the host
`/var/run/docker.sock`, and never mounting the Harness home into it). Two
swappable overlays are provided:

- **VM-isolated with [Kata Containers](https://katacontainers.io/)
  (recommended on KVM-capable hosts; for untrusted repositories keep the
  workspace a named volume, see the guide's security model):**
  add [compose.dind-kata.yaml](../compose.dind-kata.yaml) and then
  [compose.dind-kata.superagent.yaml](../compose.dind-kata.superagent.yaml).
  Runs `dind` in a lightweight QEMU microVM with its own guest Linux kernel
  (`runtime-rs`), so a kernel exploit in test code stops at the hypervisor.
  The shared `/workspace` is the exception: with a host directory, root in
  `dind` can plant root-owned files in it.
  Guide: [docs/kata-docker.md](kata-docker.md).
- **OS-level isolation with [Nestybox Sysbox](https://github.com/nestybox/sysbox)
  (when `/dev/kvm` is unavailable):** add
  [compose.dind-sysbox.yaml](../compose.dind-sysbox.yaml) and then
  [compose.dind-sysbox.superagent.yaml](../compose.dind-sysbox.superagent.yaml).
  Runs an unprivileged `dind` sidecar in a Linux user namespace (shared host
  kernel; requires Sysbox CE ≥ v0.7.1, Linux ≥ 5.19, `ext4`/`xfs`). Guide:
  [docs/sysbox-docker.md](sysbox-docker.md).

Both work with every variant, share the same `dind-guard.sh` firewall, and use
separate storage volumes (`dind-kata-data` vs `dind-data`). Read the security
model first: under either runtime, every session that can run `docker` gets
root over `/workspace`.

Bind mounts (`docker run -v`) resolve on the `dind` side, where only
`/workspace` exists: Ticket directories must be under it, which is the default
of a volume seeded by this image (see [Ticket directories](#ticket-directories)).
A deployment seeded before that keeps its Tickets in
`$DSH_HOME/state/superagent/work`: move its root first.

### Moving the ticket directory root

For a deployment whose **Execution → Ticket directory root** is empty (it
shows *Empty uses /home/node/.dsh/state/superagent/work*), as every
deployment seeded before this setting existed is, and an image update does
not change that:

Run the commands from the stack's checkout, with its `COMPOSE_FILE` (see
[kata-docker.md](kata-docker.md) or [sysbox-docker.md](sysbox-docker.md)).

1. Check that `dind` mounts the Superagent's workspace (the stack includes
   `compose.dind-kata.superagent.yaml` or `compose.dind-sysbox.superagent.yaml`):
   `docker compose -p dsh-superagent exec dind ls /workspace` lists the checkout.
2. With `DSH_SUPERAGENT_REPO_DIR=/workspace` only (checkout at the mount
   root), keep the new root out of `git status` first:
   `docker compose -p dsh-superagent exec deepseek-harness sh -c 'echo .superagent-tickets/ >> /workspace/.git/info/exclude'`.
3. In the panel, set **Execution → Ticket directory root** to
   `/workspace/.superagent-tickets` and save. Only the panel (or its API) can
   change it; the Superagent's own Sessions cannot. It takes effect without
   a restart. The default prepare command needs no change: it creates each
   worktree at `$DSH_SUPERAGENT_DIR`, wherever the root is (check a custom one
   for paths under `state/superagent/work`).
4. Tickets accepted from now on get a directory there. Every existing Ticket
   keeps the directory it was given, including one resumed later by a new
   comment, so its containers still cannot mount it. Do not move those
   directories: the Ticket and git's worktree list both record the old path,
   and a Ticket whose directory is missing runs the prepare command again,
   which fails because its `agent/<name>` branch already exists.
5. Once the old Tickets are finished, remove their worktrees from the
   checkout:
   `docker compose -p dsh-superagent exec deepseek-harness git -C /workspace/<repo> worktree list`,
   then `… git -C /workspace/<repo> worktree remove <path>` for each path under
   `/home/node/.dsh/state/superagent/work` (`--force` for one holding changes
   you no longer need; their `agent/*` branches stay).
6. Verify from a new Ticket's directory, or from any directory under the new
   root: `docker run --rm -v "$PWD:$PWD" -w "$PWD" alpine:3 ls` lists its
   files.

## Browsing through an isolated sidecar

Because the `superagent` image has no Chromium, `chromium-docker`, or Xvfb/noVNC
desktop, **Playwright and browser tests inside a project cannot launch a local
browser out of the box**. Executors that need to render pages, take PR
screenshots, or run browser tests connect to an isolated browser sidecar over
Chrome DevTools Protocol (`connectOverCDP` in Node, `connect_over_cdp` in
Python). The image sets `PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1` and
`PLAYWRIGHT_BROWSERS_PATH=0`, but an Executor can still download a browser into
`/workspace` when its network allows it; the
[egress overlay](../compose.superagent-egress.yaml) is what stops that.

When you configure `DSH_BROWSER_CDP_URL` (e.g.
`ws://browser:8787/devtools/browser`), the entrypoint serves a read-only
model-facing `AGENTS.md` (`/tmp/dsh-augmented-agents`, regenerated on every
start) made of the image's copy, then the friction-log instructions when that
mode is on, then a `## Browser sidecar` section naming the endpoint and
explaining how to open a local dev server in the Harness container from the
sidecar. An `http(s)://` URL that names a host (not an IP) also adds a hint
about the DevTools `Host` check (below).
Without `DSH_BROWSER_CDP_URL`, `AGENTS.md` says the container has no browser
and that browser tests are not possible.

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
  Squid proxy caveat per engine below). Both examples below only isolate the
  sidecar from the Harness's networks: Kitesurf's own SSRF guard (not the
  network) is what keeps it away from LAN and metadata addresses there, and the
  Chromium example uses an `internal: true` network.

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
        condition: service_started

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
The overlay sends the Harness's HTTP(S) traffic through Squid, which would
refuse the sidecar: also set `NO_PROXY` and `no_proxy` to
`localhost,127.0.0.1,::1,browser` in the Harness's `environment` (the overlay's
value, plus `browser`).

### Alternative: Chromium headless-shell behind the Squid egress proxy

When you need full Chromium rendering, `page.pdf()`, or outbound egress
restricted through [compose.superagent-egress.yaml](../compose.superagent-egress.yaml)'s
Squid allowlist, use `chromedp/headless-shell` (amd64 and arm64) on an
`internal: true` network with `--proxy-server`. Two details make this work
together with the egress overlay:

- Chromium's DevTools HTTP server rejects requests whose `Host` header is a DNS
  name rather than an IP or `localhost`, so the sidecar gets a fixed address
  and `DSH_BROWSER_CDP_URL` uses it (pick a subnet that is free on your host).
  The agent never has to resolve a name.
- The overlay sends the Harness's HTTP(S) traffic through Squid, which refuses
  private addresses: that address is added to `NO_PROXY` and `no_proxy`
  (the overlay's value, plus the sidecar).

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
      superagent-browser:
        ipv4_address: 172.30.250.10
    restart: unless-stopped

  egress-proxy:
    networks:
      - superagent-internal
      - superagent-browser
      - superagent-egress

  deepseek-harness:
    environment:
      DSH_BROWSER_CDP_URL: http://172.30.250.10:9222
      NO_PROXY: localhost,127.0.0.1,::1,172.30.250.10
      no_proxy: localhost,127.0.0.1,::1,172.30.250.10
      DSH_WEB_RELAY_INTERFACE: eth0
    networks: !override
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
    ipam:
      config:
        - subnet: 172.30.250.0/24
```

Because the URL is already an IP address, the model-facing `AGENTS.md` only
needs to say `connectOverCDP("http://172.30.250.10:9222")` (the `Host`-header
hint is only added for a URL that names a host). A name in
`DSH_BROWSER_CDP_URL` (for example `http://browser:9222`) works only when the
agent resolves it to an IP first, and then that IP must be in `NO_PROXY` too.

### Reaching a local dev server from the sidecar

Because the browser sidecar runs in its own container, `localhost` inside the
browser is the sidecar itself, not `deepseek-harness`. When an Executor starts
a local server inside `deepseek-harness` for screenshots or browser tests:

- **Bind and URL path:** bind the server to `0.0.0.0` (not `127.0.0.1`) and
  have the sidecar navigate to `http://<harness-browser-ip>:<port>` using
  `deepseek-harness`'s IP on `superagent-browser` (from `ip -4 addr`). The
  injected `## Browser sidecar` section of `AGENTS.md` gives the agent these
  instructions automatically.
- **Dev-server origin checks (Next.js, Vite, …):** opening the app by
  container IP or hostname instead of `localhost` triggers cross-origin dev
  guards in frameworks such as Next.js (`allowedDevOrigins` blocks `/_next/*`
  and `/_next/hmr`, so SSR HTML renders while React stays unhydrated) and Vite
  (`server.allowedHosts`). For screenshots and UI verification, prefer running
  a production build (`next build && next start`, `vite preview`), which does
  not enforce dev-origin checks; when dev mode is required, allow the Harness's
  browser-network IP (or `superagent-browser` subnet) in the project's
  dev-origin config—or add it temporarily and revert before committing.
- **Sidecar egress and SSRF rules:** Kitesurf blocks private/RFC1918 IPs by
  default, and the Chromium-behind-Squid example routes all HTTP traffic
  through Squid (which denies non-CONNECT requests and `private_nets`). If
  Chromium needs to reach a dev server on `deepseek-harness` alongside the
  egress overlay, add `--proxy-bypass-list=<harness-browser-ip>` (or the
  `superagent-browser` subnet, never all RFC1918 space) to Chromium's
  `command:` so LAN and metadata addresses remain blocked. Keep DSH's own Web
  relay off `superagent-browser` as required above.
