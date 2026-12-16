# Bundled dsh plugins

The image ships the plugins listed in the
[README](../README.md#bundled-plugins). Those marked **off** are already
installed: turn them on from the sidebar's **Plugins** page, with no network
needed. This page has the details and caveats of each one.

A plugin that ships off may declare DSH peer ranges that exclude the bundled
dsh (currently dsh-plugin-subscriptions). The build then records an
exact-version exemption so that it stays installable. **Enabling such a plugin
is at your own risk** until its author widens the range. A plugin that ships
on must be compatible, or the build fails.

Plugins live in the Harness home's `web` profile. An existing profile is never
modified by a newer image: see [Updating](install.md#updating) for how to add a
plugin it lacks.

## dsh-always-on (on)

[@louisremi/dsh-always-on](https://github.com/louisremi/dsh-always-on). The
Harness runs remotely, so "show file location" and "Open in app" have no
desktop to reach. This plugin replaces them with **Download file**, **Show
files** (sidebar explorer) and an in-browser **Edit** button, and adds file
management to the Files tree: **New file / New folder**, **Upload files** from
your computer, **Rename or move**, **Delete** (to a `.tmp/deleted/` trash, with
a 10-second **Restore**) and **Download as .zip** for folders. It also tells
the Harness it has no desktop, so menus stop offering "Show in folder" and
"Open in <app>".

Upstream bundles it in every image but leaves it off (`DSH_ALWAYS_ON=0`); this
image sets `DSH_ALWAYS_ON=1`. Its version is upstream's (see upstream's release
notes). Two environment variables, both read at start-up (also in
[compose.yaml](../compose.yaml)):

- `DSH_ALWAYS_ON=0` switches it off: the Harness behaves exactly as stock dsh
  ("Show in folder" and "Open in <app>" come back).
- `DSH_ALWAYS_ON_CDN=0` opens files in a plain-text editor and never loads
  Monaco from `cdn.jsdelivr.net` (air-gapped or restricted networks).

Its patch is an argument of the image's `CMD`, so a `command:` of your own
must keep it (see [Behind a reverse proxy](install.md#behind-a-reverse-proxy)).

## dsh-github-login (on)

[@louisremi/dsh-github-login](https://github.com/louisremi/dsh-github-login).
**Recommended sign-in** for DSH Software Factory (all variants): adds a
**"Login with GitHub"** button on `/` backed by a zero-permission GitHub App
(OAuth 2.0 + PKCE `S256`) and a static allowlist of GitHub accounts (with
optional `login:id` pinning). It does nothing until `DSH_GITHUB_AUTH_CLIENT_ID`
is set, and dsh's native token, QR and pairing sign-in (`/?login=native`)
always keeps working. Setup: [github-login.md](github-login.md).

## dsh-oidc-login (on)

[@louisremi/dsh-oidc-login](https://github.com/louisremi/dsh-oidc-login).
Alternative sign-in through a self-hosted OpenID Connect provider (for example
a passkey-only Pocket ID) instead of GitHub or the launch-token link. It does
nothing until `DSH_OIDC_ISSUER` is set, and the token link always keeps
working. Setup: [pocket-id.md](pocket-id.md).

## dshmarket (off)

[dshmarket](https://github.com/dsh-market/dsh-market), the community plugin
market. It is seeded with `allowRestart: false`, because the container owns
the lifecycle: restart the container instead. (Upstream's `-market` image is
not derived by this project; this plugin replaces it.)

## dsh-plugin-subscriptions (off)

[dsh-plugin-subscriptions](https://github.com/V1ki/dsh-plugin-subscriptions).
Use ChatGPT (Codex), Claude, Grok, Copilot and Antigravity subscriptions as
model providers. Its declared peer range excludes the bundled dsh, so it is
installed with an exemption: enabling it is at your own risk (see above).

## dsh-git-panel (off)

[@xbzbing/dsh-git-panel](https://github.com/xbzbing/dsh-git-panel). An
IDE-style **Git** panel: branch and history graph, commit / amend / stage /
discard, stash, tags and syntax-highlighted diffs, plus a branch marker in the
input bar. It reads **and writes** the workspace repository, and its "AI
suggest" button sends the diff to your configured model provider.

It is the one bundled plugin with a **Web client half**: its bundle manifest is
fixed when `dsh web` starts, so if the Git tab does not appear after you enable
it, restart the container (`docker compose restart`) and refresh the page.

## dsh-plugin-chrome-controller (off)

[dsh-plugin-chrome-controller](https://github.com/cyberofficial/dsh-plugin-chrome-controller).
`dsh_browser_*` tools that drive **your own Chrome** (tabs, clicks, typing,
downloads) through a companion Chrome extension that pairs with DSH Web.

The extension is not in the image. Load the plugin's `extension` folder in
Chrome, then pair it from **Settings → Chrome browser**. Pairing over a remote
DSH Web needs HTTPS. Its `dsh_browser_save_file` tool saves files
fetched with a tab's signed-in session into the workspace, under
`.tmp/downloads/`.

## dsh-workspace-mcp (off)

[@momojie-s/dsh-workspace-mcp](https://github.com/Momojie-S/dsh-workspace-mcp).
Loads **MCP servers per workspace**. A project's own `.dsh/mcp.servers.yml`
(stdio or streamable-http servers, same fields as dsh's official MCP client)
applies only to sessions whose working directory is that project; the tools
are registered for the agent and removed with it, so projects never see each
other's servers. It reconnects dropped servers automatically and reloads when
the file changes. A project without the file loads nothing.

**It starts the commands that file names**, so only enable it for projects you
trust.

```yaml
# <project>/.dsh/mcp.servers.yml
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
