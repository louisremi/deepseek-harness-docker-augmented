# Upstream DSH image bump failed

Renovate bumped the three base pins `ARG BASE_DEFAULT`, `ARG BASE_BWRAP` and
`ARG BASE_UNGOOGLED` (tag + digest, one grouped PR) and CI went red, or a
patch or contract guard fired on any build. Each section below starts from
the exact message in the log.

**Stop and report** below means: the fix is a maintainer decision, not a
workaround. Leave the PR red and open an issue (or comment on the PR) with
what changed upstream and the options you see.

## 0. Do all three pins name the same upstream release?

`static-check.sh` fails with `BASE_<V> is upstream release …, BASE_DEFAULT is …`
when the PR moved only some variants. Upstream publishes `<X-rN>`,
`<X-rN>-bwrap.<B>` and `<X-rN>-ungoogled.<U>` together, but not always at the
same moment. Check Docker Hub
(`curl -s 'https://hub.docker.com/v2/repositories/runzhliu/deepseek-harness/tags?page_size=20' | jq -r '.results[].name'`):

- The missing variant appeared since: Renovate updates the PR on its next run
  (or bump that pin by hand, tag **and** digest).
- It never appears for this release: **stop and report**. Shipping variants of
  different upstream releases, or dropping a variant, is a human decision.

## 1. Did a patch guard fire?

### `PATCH GUARD: dsh-sandbox-local no longer prefers bwrap on linux`

Upstream changed the sandbox runner chain. Find its new shape (without Docker,
read the published npm package that matches the DSH version; the tag
`0.2.1-alpha.2-r1` corresponds to `@deepseek-ai/dsh@0.2.1-alpha.2`):

```bash
v=0.2.1-alpha.2   # DSH version = upstream tag without the -rN[-variant.M] suffix
cd "$(mktemp -d)" && npm pack "@deepseek-ai/dsh-sandbox-local@${v}" >/dev/null && tar -xzf *.tgz
grep -n -A6 'PLATFORM_CHAINS' package/lib/index.js
grep -n -A20 'function bwrapProfileArgs' package/lib/index.js
```

- If `linux` still contains `"bwrap"` but formatted differently, adjust the
  guard regex so it still asserts "bwrap is the first linux rung".
- If `bwrap` was removed or demoted, **do not "fix" the guard**. Stop and
  report: bubblewrap in the base image may no longer achieve anything, which
  is a human decision.
- If the bwrap arguments changed (new flags), make `scripts/smoke.sh` exercise
  the same flags, since its bwrap check mirrors `bwrapProfileArgs`.

### `PATCH GUARD: base image has no bwrap on PATH` / `bwrap is setuid` / `not executable by the runtime user`

Bubblewrap is no longer installed by this repository: it comes from upstream's
`-bwrap.N` image variant (introduced with `0.2.1-alpha.1-r1-bwrap.1`; our
report: runzhliu/deepseek-harness-docker#35). Three distinct
assertions share this step, each with its own message: `bwrap` missing from
`PATH`, `bwrap` setuid, or `bwrap` not executable by the runtime user `node`
(e.g. a root-only mode).

These only run for `VARIANT=bwrap` and `VARIANT=superagent`.

- Check the `BASE_BWRAP` tag really ends in `-bwrap.<M>`.
- If upstream stopped publishing `-bwrap.N` tags (or folded bwrap into the
  plain image), **stop and report**. Dropping the variant, or installing
  bubblewrap ourselves, is a human decision that also touches `renovate.json5`,
  `scripts/tag-scheme.sh`, `ci.yml`, `scripts/static-check.sh` and `AGENTS.md`.
- Never add `chmod u+s` to make it pass.

### `PATCH GUARD: VARIANT=… expects base CHROMIUM_FLAVOR=…`

A base pin points at the wrong upstream variant (e.g. `BASE_UNGOOGLED` at a
plain tag). Fix the pin; never relax the guard.

### `SUPERAGENT GUARD: the base no longer has the chromium package…` or `…packages still installed after the purge`

The superagent variant removes Chromium and the Xvfb/noVNC packages from the
`-bwrap` base (`dpkg-query` finds what is installed, then `apt-get purge`).
The first message means upstream stopped shipping `chromium` in that base:
read how it ships its browser now and adapt the purge, `CHROMIUM_FLAVOR=none`,
the render modes of `scripts/augmented-render-agents.mjs` and the docs. The
second means a related package (a new `chromium-*` split, a desktop package
that now depends on another) survived: extend the list of names in the
Dockerfile. Never weaken the check; this variant must not ship a browser.

### `PATCH GUARD: dsh no longer reads DSH_AGENTS_HOME`

Upstream dsh renamed or dropped the shared user-global instructions root, so
`agents/AGENTS.md` would silently stop reaching the model. Read
`@deepseek-ai/dsh-home-paths` and `@deepseek-ai/dsh-agent-instructions` for the
new mechanism. If there is an equivalent, update the `ENV` and the guard. If there
is none, **stop and report**.

### `PLUGIN GUARD: … is enabled by default but incompatible with dsh …`

The new dsh falls outside the DSH peer ranges of a plugin that ships enabled
(`tools/dsh-plugins/package.json`). Look for a newer plugin release that
supports it (`npm view <plugin> versions peerDependencies`) and bump the pin.
If there is none, **stop and report**: shipping it disabled, or with an
exemption, is a human decision. Disabled plugins get an exemption
automatically (`PLUGIN NOTICE` in the log); that is expected, not a failure.

### `PATCH GUARD: …dsh-client-connection/lib/index.js: …` or `test-dsh-fence:` failures

The cross-site page-load patch (`scripts/patch-dsh-fence.mjs`) or its test
(`scripts/test-dsh-fence.mjs`) no longer fits the new dsh. Reproduce without
Docker on the npm package of the new version:

```bash
v=<new dsh version, e.g. 0.2.4>
curl -fsSL "https://registry.npmjs.org/@deepseek-ai/dsh-client-connection/-/dsh-client-connection-$v.tgz" | tar -xz -C "$TMPDIR"
node scripts/test-dsh-fence.mjs "$TMPDIR/package/lib/index.js"
```

- **`expected exactly one … line, found 0`:** upstream rewrote the fence. Read
  the new `isTrustedApiRequest` and its callers. If the only change is
  formatting or naming, update the anchors in `patch-dsh-fence.mjs` and keep
  the helper's conditions identical. If the fence now decides differently
  (new conditions, a different place, other paths), **stop and report**: the
  patch must be redesigned and that is a human decision.
- **`unpatched dsh no longer refuses the PWA launch`:** upstream now admits
  cross-site page loads itself. Good news: open a PR that removes everything
  carrying this patch. Do not just delete the assertion. The set is:
  - the Dockerfile step ("Patch: cross-site page loads"): its `COPY`, its
    `RUN`, and the two `#   1.` bullet lines in the header comment;
  - `scripts/patch-dsh-fence.mjs` and `scripts/test-dsh-fence.mjs`, and their
    two lines in `.dockerignore`;
  - `scripts/static-check.sh`: `fence_patch`, its `check` line, the two
    `node --check` lines, and the `--online` `fence_test` step with its
    `check` line (`fence_patch` greps the Dockerfile, so it fails otherwise);
  - `scripts/smoke.sh`: the "cross-site page-load patch present" block, the
    "cross-site fence" block, and its `pass` line;
  - `scripts/write-manifest.sh`: its `grep -o 'deepseek-harness-augmented:
    cross-site page loads'` line — the step runs under `set -euo pipefail`,
    so leaving it fails the image build with no match;
  - the `patches=` LABEL and the `description=` LABEL in the Dockerfile;
  - `docs/remote-browser.md` (the cross-site section and the probe that
    tells a 401 from a 403; keep the Lax section), the README's "Use it from
    your phone" bullet, `docs/install.md` ("Behind a reverse proxy" links to
    the probe), `AGENTS.md` (item 1, the Map rows, and the
    "stays narrow, tested and guarded" invariant), and this file's
    `PATCH GUARD: …dsh-client-connection…` section;
  - issue #238.
- **`changed a decision it must not`:** the patch now changes something it
  must not (a request it was never meant to admit). **Never** relax the test
  to make the build pass. Stop and report, quoting the first failing request.
- **`fence regions not found`:** the module was reorganised so the test cannot
  load the fence on its own; update the region markers in `loadFence()` only.

### `PATCH GUARD: …dsh-tool-jobs/lib/index.js: …` or `test-dsh-tool-jobs:` failures

The `job_output` wait-visibility patch (`scripts/patch-dsh-tool-jobs.mjs`) or
its test (`scripts/test-dsh-tool-jobs.mjs`) no longer fits the new dsh.
Reproduce without Docker on the npm package of the new version:

```bash
v=<new dsh version, e.g. 0.3.0>
curl -fsSL "https://registry.npmjs.org/@deepseek-ai/dsh-tool-jobs/-/dsh-tool-jobs-$v.tgz" | tar -xz -C "$TMPDIR"
node scripts/test-dsh-tool-jobs.mjs "$TMPDIR/package/lib/index.js"
```

- **`expected exactly one … line, found 0`:** upstream changed `dsh-tool-jobs`.
  Read the new `apply()` and `job_output` implementation. If the only change is
  formatting or local naming, update the anchors in `patch-dsh-tool-jobs.mjs`
  and keep the patch visibility-only. If upstream restructured wait handling
  significantly, **stop and report**.
- **`unpatched dsh already …: the patch may be obsolete`:** upstream now
  discloses `waitDefault`/`waitCap` or reports timed-out waits itself. Remove
  the patch in a PR rather than weakening the test: the Dockerfile `COPY`/`RUN`
  step and `patches=` label entry, `scripts/patch-dsh-tool-jobs.mjs`,
  `scripts/test-dsh-tool-jobs.mjs`, their `.dockerignore` and `ci.yml` entries,
  their `static-check.sh` / `smoke.sh` / `write-manifest.sh` checks, `AGENTS.md`
  and this section.
- **`unexpected import remained`:** upstream added a non-`@deepseek-ai/*`
  import; stub it in `loadPlugin()` of `scripts/test-dsh-tool-jobs.mjs`.

### `PATCH GUARD: session cookie string not found in dsh-host-authentication-token`

The browser login cookie (the one `/?token=` mints) is not where the step
looks. It has moved before: up to dsh 0.2.2 it lived in
`dsh-client-connection`, since 0.2.3-alpha.2 in `dsh-host-authentication-token`.
Search the whole dsh tree of the new base, since the owner may be a package
dsh only depends on indirectly (so `npm pack` of the direct dependencies can
miss it):

```bash
img=docker.io/runzhliu/deepseek-harness:<new tag>
docker run --rm --entrypoint sh "$img" -c \
  'grep -rln "SameSite=" /usr/local/lib/node_modules/@deepseek-ai/dsh/node_modules/@deepseek-ai/*/lib'
```

Without Docker, `npm pack` the candidates (`dsh-host-authentication-token`,
`dsh-client-connection`, `dsh-web-app`) at the DSH version and grep them.

- **Moved, same literal:** point `f=` in the Dockerfile step, the guard
  message, `scripts/smoke.sh` (section 3) and `scripts/write-manifest.sh` at
  the new file. The runtime check in `smoke.sh` (the `Set-Cookie` of
  `/?token=` must say `SameSite=Lax`) proves it is the right cookie.
- **Several matches:** patch only the browser login, the cookie set when
  `/?token=` is exchanged. `dsh-client-remote-connection` (`/api/remote.mux`,
  the Remote connection credential) also sets `SameSite=Strict`; it is not
  opened by a PWA launch and stays Strict on purpose.
- **Built differently** (e.g. a `sameSite: "strict"` object form): update the
  sed *and* the guard to the new literal so the result is Lax. Keep the "fail
  if Strict remains" assertion.
- **Upstream now ships Lax:** the step passes on its own. Nothing to do.
- If the move also changed the API `@louisremi/dsh-github-login` or
  `@louisremi/dsh-oidc-login` calls, the configured auth blocks of `smoke.sh`
  fail, or the logs show `github-login:` / `oidc-login:` errors or
  `did not activate`. Both plugins register `/auth/*` routes and an
  `AuthenticationProvider` through `connection.authentication` without
  colliding with dsh's exact `/` route (`dsh-github-login` uses a
  `webserver/request` hook). Both plugins ship enabled: fix them in their own
  repos (their CI runs e2e on the newest dsh), release them, then bump the pin
  here. Never disable them here (a human decision).
- A **403** there instead (e.g. `browser GET / gave 403`) is dsh's Host/Origin
  fence, not the plugin: since 0.2.3 it applies to every route. The smoke
  test declares its name with `-- --trusted-host dsh.smoke.test` on
  `start()`; keep it.

## 2. Which upstream tag lines do we follow?

Per pin, Renovate's versioning regexes enforce one line: `BASE_DEFAULT` follows
`<X.Y.Z[-pre.N]>-r<N>`, `BASE_BWRAP` follows `…-r<N>-bwrap.<M>` and
`BASE_UNGOOGLED` follows `…-r<N>-ungoogled.<M>`. Never `-market.*`, never `latest`.

The same regexes decide which tag is newer: a pre-release tag is compared as
a whole (`alpha.4-r1` > `alpha.3-r3`), a final release's `-r<N>` as a build
number. If upstream changes its tag scheme, update them and the release order
in `scripts/test-renovate-versioning.mjs`; `static-check.sh --online` runs it
on Renovate's own code. A wrong order never fails a run: Renovate just never
proposes the release.

**Upstream published a release but no PR appeared?** Run
`scripts/static-check.sh --online` first, then a lookup-only Renovate run
(Actions → Renovate → Run workflow, log level `debug`, dry run): the
`upstream-*` deps list the updates Renovate found.

## 3. Other upstream changes

- Base OS changed (not trixie / Python not 3.13): Python wheels may no longer
  match. Update `tools/python/requirements.txt` pins, the cp version and
  `BASE_GLIBC_MINOR` (the base's glibc, `ldd --version`) in
  `scripts/static-check.sh` together.
- Node major changed: check `engines` of the npm CLIs in the lockfile.
- A package we `apt-get install` is now already present: harmless.
- `dsh --version` mismatch in smoke: `smoke.sh` derives the expected version
  from the tag (strip `-rN[-variant.M]`). If upstream changed its tag scheme, adapt that
  derivation *and* the upstream versioning regexes in `renovate.json5`, and
  explain why in the commit message.
- `CMD … differs from upstream's` in smoke: upstream changed its default
  command. Our `ENTRYPOINT` resets it, so copy upstream's new `CMD` into the
  Dockerfile verbatim, and into `start()` in `scripts/smoke.sh`, the
  `--dump-config` line there and the reverse-proxy `command:` in `docs/install.md`.
- `PATCH GUARD: base image no longer bundles dsh-always-on` or `… no longer
  reads DSH_ALWAYS_ON`: upstream dropped or changed its bundled copy. This
  image ships the plugin on: re-add it to `tools/dsh-plugins/package.json`
  (enabled) or adapt to the new switch; do not ship without it.
- A command listed in `agents/AGENTS.md` disappeared from the base: install it
  (apt list in the Dockerfile) or remove it from the file. The file must stay
  true.

Never pin back to the old base as a "fix" without explaining why the new one
cannot work.
