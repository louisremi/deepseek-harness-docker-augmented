# Tool, library or plugin bump failed

A Renovate PR bumping something in `tools/`, a release binary or an Action
went red, or a Debian package vanished. To add something new instead, see
[add-to-image.md](add-to-image.md).

## Checksums (release binaries: yq, fzf, atuin, ocr)

Symptoms: `sha256sum: WARNING: 1 computed checksum did NOT match`, a 404 in a
`fetch`, or `static-check` "checksum drift".

```bash
python3 scripts/refresh-checksums.py --tool <depName>   # mikefarah/yq, junegunn/fzf, atuinsh/atuin, alibaba/open-code-review
```

- If it aborts with *downloaded != published*: **stop**. That is a potential
  supply-chain problem, not something to paper over: leave the PR red and
  open an issue.
- If the asset URL 404s, upstream renamed its assets. Update the URL template
  in *both* `scripts/refresh-checksums.py` (the `TOOLS` table) and the
  Dockerfile `RUN` step, then rerun the refresh. Keep arm64 and amd64.
- If only one architecture exists for the new release, pin the previous
  version and say so.

## npm (`tools/npm`)

Regenerate the lockfile after editing `package.json`:

```bash
cd tools/npm
npm install --package-lock-only --ignore-scripts --no-audit --no-fund
npm install-scripts ls        # lists packages with install scripts lacking a decision
```

- New package with install scripts: add it to `allowScripts` in
  `package.json`: `true` only if the CLI needs it to work (native addon, binary
  download of the tool itself), otherwise `false`. Explain in the commit.
- `EBADENGINE` / needs newer Node than the base image (Node 24): pin the last
  version supporting Node 24.
- A CLI renamed its bin: update the bin list in the Dockerfile's `npm ci` step,
  the version checks in `scripts/smoke.sh` and the command list in
  `agents/AGENTS.md`.
- Never add AI CLIs (Claude Code, Gemini, Codex, Cursor, Task Master, …):
  excluded on purpose, and `static-check.sh` rejects them.
- Peer conflicts (`ERESOLVE`): prefer holding back the bumped package.

## dsh plugins (`tools/dsh-plugins/package.json`)

Exact pins, installed at build time by `scripts/install-dsh-plugins.mjs`
through `dsh plugin --profile web add`. No lockfile: do not run npm there.
A plugin that is not on npm (`@momojie-s/dsh-workspace-mcp`,
`dsh-plugin-chrome-controller`) is pinned as
`github:<owner>/<repo>#<40-hex commit>`: bump it to a newer commit of the
default branch, and the guard reads that commit's `package.json`
(`engines.dsh` or DSH peers). If a disabled git-pinned plugin excludes the
base dsh, it gets an exact-version exemption keyed on its manifest's
`<name>@<version>` (the same key `dsh` checks in `compatibility.json`), just
like an npm plugin.

- `PLUGIN GUARD: … is enabled by default but incompatible with dsh …`: the new
  plugin version narrowed its DSH peer ranges. Hold it back to the last
  compatible version and say so. Never move a plugin from `enabled` to disabled
  to make CI pass: that is a human decision.
- `PLUGIN NOTICE: … ships disabled with an exact-version exemption`: expected
  for a disabled plugin; not a failure.
- The smoke test's "with every bundled plugin enabled" step logs a warning,
  not a failure, for errors from disabled plugins. Mention it in the PR.
- A plugin stops being a dsh bundle (`is not a dsh bundle`), or its install
  needs build scripts (the published tarball should be prebuilt): **stop and
  report**.

## dsh-superagent (superagent variant: `ARG SUPERAGENT_REVISION`)

Renovate follows the tip of louisremi/dsh-superagent-prototype `augmented`
and refreshes `SUPERAGENT_SHA256` with
`python3 scripts/refresh-checksums.py --tool dsh-superagent` (never by hand:
it also checks that the tarball is the pinned commit). Only the superagent
build legs are affected. Failures:

- `sha256sum: WARNING` / checksum mismatch: rerun the refresh script.
- The fork's `pnpm install --frozen-lockfile`, `tsc`, `vitest` or `build`
  fails inside `superagent-build`: the bug is in the fork. Fix it there
  (a new commit on `augmented`; Renovate picks it up), or hold the pin back.
  Never patch the fork from this repository.
- `SUPERAGENT GUARD: …` from `check-superagent-deps.mjs`: the installed
  production dependencies differ from the fork's lockfile (a dependency
  missing from it, or pnpm resolving differently). The lockfile is the source
  of truth: fix the lockfile or `package.json` in the fork. Do not add a
  dependency list here, and never relax the check.
- `SUPERAGENT GUARD: the fork's packageManager must be an exact pnpm version
  with its +sha512 hash`: in the fork, run `corepack use pnpm@<version>` and
  commit the `packageManager` it writes. Never drop the hash requirement here.
- `PLUGIN GUARD: dsh-superagent@… is enabled by default but incompatible`:
  widen `engines.dsh` in the fork, after checking the new dsh.
- Smoke `superagent API` failures: the fork's owner, same-origin or
  published-port checks changed; compare with its `tests/http.spec.ts`.

## Python (`tools/python/requirements.txt`)

The venv installs **wheels only** for CPython 3.13 on x86_64 and aarch64.
`scripts/static-check.sh --online` resolves both. Failures:

- `No matching distribution`: the new version has no cp313 manylinux wheel for
  one architecture yet. Pin the previous version. First check the wheel's
  manylinux tag on PyPI: if its glibc is at or below the base's
  (`BASE_GLIBC_MINOR` in `scripts/static-check.sh`), the image can install it
  and the check is wrong, not the bump.
- `ResolutionImpossible`: two pins conflict. Move the bumped package back, or
  bump the other side too if a compatible pair exists.
- New transitive dependency without wheels: same, hold back.

## Debian packages

Unpinned by design (they follow the base image and the weekly rebuild). If a
package disappears from trixie, find its replacement on packages.debian.org
and update the list. If it provides a command listed in `agents/AGENTS.md`,
update that file too (the smoke test checks every listed command).

## docker:dind sidecar (`compose.dind-sysbox.yaml`, `compose.dind-kata.yaml`)

Renovate bumps both overlays' `docker:29.x-dind` pin together; `static-check.sh`
keeps them equal. Besides `static-check.sh`, `validate` runs
`scripts/smoke-dind-kata.sh` under Kata on the PR (it needs `/dev/kvm`). If it
fails, read the failing check and fix the cause: a `dind-guard` failure is a
firewall regression, so keep the bump unmerged and never relax the test. The
guide's Kata version (`KATA_VER` and its sha256 in `ci.yml` and
`docs/kata-docker.md`) is not bumped by Renovate; change all three together.
