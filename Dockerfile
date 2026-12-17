# syntax=docker/dockerfile:1.7
#
# louisremi/dsh-software-factory
#
# One Dockerfile, four variants, each built FROM the matching upstream
# runzhliu/deepseek-harness image (https://github.com/runzhliu/deepseek-harness-docker):
#
#   VARIANT=default    <X-rN>                -> <X-rN>-augmented.<N>               (:latest)
#   VARIANT=bwrap      <X-rN>-bwrap.<B>      -> <X-rN>-bwrap.<B>-augmented.<N>     (:bwrap)
#   VARIANT=ungoogled  <X-rN>-ungoogled.<U>  -> <X-rN>-ungoogled.<U>-augmented.<N> (:ungoogled)
#   VARIANT=superagent <X-rN>-bwrap.<B>      -> <X-rN>-bwrap.<B>-superagent-augmented.<N> (:superagent)
#
# superagent is the bwrap variant with Chromium, chromium-docker and the desktop
# stack (Xvfb/noVNC) removed, plus our fork of the DSH Super Agent prototype
# (louisremi/dsh-superagent-prototype, branch `augmented`), built from a pinned,
# checksummed commit and seeded enabled in the `web` profile with processing
# paused and every Source off (docs/superagent.md).
#
# Upstream's -market variant is deliberately not derived: dshmarket ships here
# as a (disabled) profile plugin instead. On top of each base we add only:
#   1. three guarded patches to dsh: the SameSite=Lax session cookie,
#      cross-site page loads through dsh's request-source fence, and
#      job_output wait-timeout visibility;
#   2. developer tooling: apt tools, release binaries, npm CLIs and a Python
#      venv (README.md "Developer tools"; AI CLIs are out of scope), on top of
#      what upstream already ships;
#   3. dsh plugins pre-installed in a seed `web` profile (tools/dsh-plugins),
#      and upstream's bundled @louisremi/dsh-always-on switched on
#      (DSH_ALWAYS_ON=1; upstream ships it off);
#   4. a model-facing AGENTS.md describing all of the above (agents/AGENTS.md);
#   5. BASH_ENV, giving the agent's shell a persistent per-project TMPDIR
#      (scripts/augmented-bash-env);
#   6. VARIANT=superagent only: our dsh-superagent fork, built in the
#      superagent-build stage below and seeded enabled and paused, plus git-lfs,
#      with Chromium, chromium-docker and the desktop stack (Xvfb/noVNC) removed.
# Everything is pinned and kept current by Renovate (renovate.json5). Read the
# repository's AGENTS.md before editing this file.

# The three bases always come from the same upstream release (<X-rN>);
# scripts/static-check.sh enforces it and Renovate bumps them as one group.
# The superagent variant is built FROM BASE_BWRAP.
# renovate: datasource=docker depName=upstream-default packageName=runzhliu/deepseek-harness
ARG BASE_DEFAULT=docker.io/runzhliu/deepseek-harness:0.3.0-rc.4-r1@sha256:7af6409f7321d8ebc688b80c7c6a282d7efe97e36a0874785d99a79a33581138
# renovate: datasource=docker depName=upstream-bwrap packageName=runzhliu/deepseek-harness
ARG BASE_BWRAP=docker.io/runzhliu/deepseek-harness:0.3.0-rc.4-r1-bwrap.1@sha256:79614d8adc97c4065d5a2a1642062f7b3a29cc6ab1a2cc88aae94d6d4a9c5241
# renovate: datasource=docker depName=upstream-ungoogled packageName=runzhliu/deepseek-harness
ARG BASE_UNGOOGLED=docker.io/runzhliu/deepseek-harness:0.3.0-rc.4-r1-ungoogled.1@sha256:ff8807d6db6a616877671d1486bfaa58f9334f610831c3a26db4c6a6e9caf3bd
ARG VARIANT=default
# The superagent variant's plugin: our fork of the DSH Super Agent prototype at
# a commit of its `augmented` branch. SUPERAGENT_SHA256 is the sha256 of the
# codeload tarball of that commit: `python3 scripts/refresh-checksums.py
# --tool dsh-superagent` recomputes it (Renovate runs it on every bump).
# renovate-git-refs: depName=dsh-superagent packageName=https://github.com/louisremi/dsh-superagent-prototype branch=augmented
ARG SUPERAGENT_REVISION=9378c08337ea9faf9e5cf08f826cf380a7e7f607
ARG SUPERAGENT_SHA256=e1db5e74323e756791daabd87212349ea9ec8bdd35b7fdf50f8e4bd7ca500221
# Where the superagent variant puts the plugin and its defaults (database,
# source.txt); scripts/augmented-entrypoint, smoke.sh and write-manifest.sh
# name the same paths.
ARG SUPERAGENT_PLUGIN_DIR=/opt/dsh-superagent
ARG SUPERAGENT_DEFAULTS_DIR=/opt/deepseek-harness-augmented/superagent

# Each base stage labels the upstream image the variant is built FROM (the
# final stage inherits exactly one; LABEL cannot branch on VARIANT).
FROM ${BASE_DEFAULT} AS base-default
ARG BASE_DEFAULT
LABEL io.github.louisremi.deepseek-harness-augmented.base="${BASE_DEFAULT}"
FROM ${BASE_BWRAP} AS base-bwrap
ARG BASE_BWRAP
LABEL io.github.louisremi.deepseek-harness-augmented.base="${BASE_BWRAP}"
FROM ${BASE_UNGOOGLED} AS base-ungoogled
ARG BASE_UNGOOGLED
LABEL io.github.louisremi.deepseek-harness-augmented.base="${BASE_UNGOOGLED}"
FROM base-bwrap AS base-superagent

# ---------- Superagent build (VARIANT=superagent only) -----------------------
# The checksum-verified source tarball, then the fork's own lockfile,
# type-check, tests and build, on the runtime's node. pnpm (the fork's
# packageManager, through corepack) only exists in this stage: the image never
# bundles pnpm. Production dependencies come from the same frozen lockfile,
# laid out flat, and must match it exactly (check-superagent-deps.mjs): the
# fork's lockfile is their only source, bumps are reviewed in the fork. The
# @deepseek-ai/* peers resolve to the dsh runtime through a symlink, like any
# profile plugin's. The defaults DB starts paused, with every Source
# and evaluation off (the plugin's own defaults would start processing as soon
# as setup succeeds). /out mirrors the final paths:
#   /opt/dsh-superagent                          the packed plugin + production deps
#   /opt/deepseek-harness-augmented/superagent/  orchestrator.sqlite (defaults), defaults.json (what it was created from), source.txt
FROM base-superagent AS superagent-build
ARG SUPERAGENT_REVISION
ARG SUPERAGENT_SHA256
ARG SUPERAGENT_PLUGIN_DIR
ARG SUPERAGENT_DEFAULTS_DIR
USER root
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ENV BASH_ENV=
RUN install -d -o node -g node /build /out /tmp/superagent-build-home
USER node
WORKDIR /build
COPY scripts/check-superagent-deps.mjs /tmp/superagent-build-home/
ENV HOME=/tmp/superagent-build-home \
    COREPACK_HOME=/tmp/superagent-build-home/corepack \
    COREPACK_ENABLE_DOWNLOAD_PROMPT=0 \
    npm_config_cache=/tmp/superagent-build-home/npm-cache
RUN set -eux; \
    curl --fail --location --silent --show-error --retry 5 --retry-all-errors --connect-timeout 20 \
      --output /tmp/superagent.tar.gz \
      "https://codeload.github.com/louisremi/dsh-superagent-prototype/tar.gz/${SUPERAGENT_REVISION}"; \
    echo "${SUPERAGENT_SHA256}  /tmp/superagent.tar.gz" | sha256sum --check --strict -; \
    tar -xzf /tmp/superagent.tar.gz --strip-components=1 -C /build; \
    rm /tmp/superagent.tar.gz; \
    test "$(node -p "require('./package.json').name")" = dsh-superagent; \
    node -p "require('./package.json').packageManager" | grep -Eq '^pnpm@[0-9]+\.[0-9]+\.[0-9]+\+sha(256|512)\.[0-9a-f]+$' \
      || { echo "SUPERAGENT GUARD: the fork's packageManager must be an exact pnpm version with its +sha512 hash, so corepack verifies the download (run corepack use pnpm@<version> in the fork)" >&2; exit 1; }; \
    corepack pnpm install --frozen-lockfile --ignore-scripts; \
    corepack pnpm exec tsc --noEmit; \
    corepack pnpm exec vitest run --maxWorkers=2 --testTimeout=15000; \
    corepack pnpm run build; \
    pkg="/out${SUPERAGENT_PLUGIN_DIR}"; meta="/out${SUPERAGENT_DEFAULTS_DIR}"; \
    mkdir -p "${pkg}" "${meta}"; \
    npm pack --silent --pack-destination /tmp >/dev/null; \
    tar -xzf /tmp/dsh-superagent-*.tgz --strip-components=1 -C "${pkg}"; \
    rm /tmp/dsh-superagent-*.tgz; \
    cp pnpm-lock.yaml "${pkg}/"; \
    corepack pnpm --dir "${pkg}" install --prod --frozen-lockfile --ignore-scripts --config.node-linker=hoisted; \
    corepack pnpm --dir "${pkg}" list --prod --json --depth Infinity --lockfile-only > /tmp/superagent-locked.json; \
    rm -rf "${pkg}/pnpm-lock.yaml" "${pkg}/node_modules/.modules.yaml" "${pkg}/node_modules/.pnpm" "${pkg}"/node_modules/.pnpm-workspace-state*; \
    node /tmp/superagent-build-home/check-superagent-deps.mjs "${pkg}" /tmp/superagent-locked.json; \
    rm /tmp/superagent-locked.json; \
    ln -s /usr/local/lib/node_modules/@deepseek-ai/dsh/node_modules/@deepseek-ai "${pkg}/node_modules/@deepseek-ai"; \
    env -i PATH="${PATH}" node --experimental-transform-types --no-warnings ./src/seed.ts --write "${meta}/orchestrator.sqlite"; \
    # Record the deterministic defaults settings in defaults.json:
    # write-manifest.sh hashes that file, since orchestrator.sqlite records
    # when it was saved and so differs on every build.
    node --experimental-transform-types --no-warnings --input-type=module -e " \
      import { writeFileSync } from 'node:fs'; \
      import { Store } from './src/app/store.ts'; \
      const s = new Store(process.argv[1]); const v = s.settings(); s.close(); \
      if (!v.paused || v.eval.mode !== 'off' || Object.values(v.sources).some(x => x.enabled) || v.sources.github?.config?.cli !== '/usr/local/bin/gh') throw new Error('defaults not saved'); \
      writeFileSync(process.argv[2], JSON.stringify(v) + '\n'); \
    " "${meta}/orchestrator.sqlite" "${meta}/defaults.json"; \
    test ! -e "${meta}/orchestrator.sqlite-wal" || { echo "SUPERAGENT GUARD: the defaults DB left a WAL file" >&2; exit 1; }; \
    printf 'revision=%s\nsource-sha256=%s\nversion=%s\n' "${SUPERAGENT_REVISION}" "${SUPERAGENT_SHA256}" \
      "$(node -p "require('${pkg}/package.json').version")" > "${meta}/source.txt"
# Root-owned in the final image (COPY --chown below): read-only for the runtime user.

# The other variants copy an empty /out. BuildKit only builds superagent-build
# when VARIANT=superagent selects it.
FROM scratch AS superagent-none
WORKDIR /out
FROM superagent-none AS superagent-for-default
FROM superagent-none AS superagent-for-bwrap
FROM superagent-none AS superagent-for-ungoogled
FROM superagent-build AS superagent-for-superagent
# hadolint ignore=DL3006
FROM superagent-for-${VARIANT} AS superagent

# Friction-log addendum (VARIANT=superagent only). Kept out of superagent-build
# so editing the prompt never invalidates the fork build, and empty for other
# variants so their layers never depend on it.
FROM scratch AS friction-none
WORKDIR /out
FROM friction-none AS friction-for-default
FROM friction-none AS friction-for-bwrap
FROM friction-none AS friction-for-ungoogled
FROM friction-none AS friction-for-superagent
COPY superagent/friction-log.md /out/friction-log.md
# hadolint ignore=DL3006
FROM friction-for-${VARIANT} AS friction-log

# ---------- Release binaries (checksum-pinned, parallel per-tool stages) -----
# Each tool builds in its own sibling stage FROM base-${VARIANT} (reusing the
# variant's already-pulled base image with zero extra pulls), so BuildKit
# fetches all four concurrently and bumping one tool (e.g. weekly ocr) never
# invalidates the other binaries, apt, npm, the Python venv, or the seed profile.
# gh and glab are not here: upstream ships both (since 0.2.3-alpha.3-r3,
# checksum-pinned, with GH_CONFIG_DIR / GLAB_CONFIG_DIR under the Harness
# home); the contract step below asserts they are still on PATH.

# hadolint ignore=DL3006
FROM base-${VARIANT} AS tool-yq
ARG TARGETARCH
# renovate: datasource=github-releases depName=mikefarah/yq
ARG YQ_VERSION=4.55.1
ARG YQ_SHA256_AMD64=6e92be74575f4a03255b0aff9f7fcba37071a26c955387d4f62ca21ed4e190e9
ARG YQ_SHA256_ARM64=69d0349df0e6b6bcedc7261d4672c09169505fbbbce277e4a20dcec8ee7580e9
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ENV BASH_ENV=
RUN set -eux; \
    case "${TARGETARCH}" in amd64) sha="${YQ_SHA256_AMD64}" ;; arm64) sha="${YQ_SHA256_ARM64}" ;; *) echo "unsupported TARGETARCH=${TARGETARCH}" >&2; exit 1 ;; esac; \
    mkdir -p /tmp/out; \
    curl --fail --location --silent --show-error --retry 5 --retry-all-errors --connect-timeout 20 \
      --output /tmp/out/yq "https://github.com/mikefarah/yq/releases/download/v${YQ_VERSION}/yq_linux_${TARGETARCH}"; \
    echo "${sha}  /tmp/out/yq" | sha256sum --check --strict -; \
    chmod 0755 /tmp/out/yq; \
    /tmp/out/yq --version | grep -F "${YQ_VERSION}"

# hadolint ignore=DL3006
FROM base-${VARIANT} AS tool-fzf
ARG TARGETARCH
# renovate: datasource=github-releases depName=junegunn/fzf
ARG FZF_VERSION=0.76.0
ARG FZF_SHA256_AMD64=7eb7b8db41cd3d996979cc816e79221613aa841ab895943b4156fca44177d4a5
ARG FZF_SHA256_ARM64=1c392676742a34bbadbfd8d8b5223836016a6da9afdc35e6785e32d57d5e85b4
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ENV BASH_ENV=
RUN set -eux; \
    case "${TARGETARCH}" in amd64) sha="${FZF_SHA256_AMD64}" ;; arm64) sha="${FZF_SHA256_ARM64}" ;; *) echo "unsupported TARGETARCH=${TARGETARCH}" >&2; exit 1 ;; esac; \
    tmp="$(mktemp -d)"; mkdir -p /tmp/out; \
    curl --fail --location --silent --show-error --retry 5 --retry-all-errors --connect-timeout 20 \
      --output "${tmp}/fzf.tgz" "https://github.com/junegunn/fzf/releases/download/v${FZF_VERSION}/fzf-${FZF_VERSION}-linux_${TARGETARCH}.tar.gz"; \
    echo "${sha}  ${tmp}/fzf.tgz" | sha256sum --check --strict -; \
    tar -xzf "${tmp}/fzf.tgz" -C /tmp/out fzf; \
    chmod 0755 /tmp/out/fzf; \
    rm -rf "${tmp}"; \
    test "$(/tmp/out/fzf --version | awk '{print $1}')" = "${FZF_VERSION}"

# hadolint ignore=DL3006
FROM base-${VARIANT} AS tool-atuin
ARG TARGETARCH
# renovate: datasource=github-releases depName=atuinsh/atuin
ARG ATUIN_VERSION=18.28.0
ARG ATUIN_SHA256_AMD64=f497f5c9af88c45f2015683330d292939ede572283f86b11bf97102d221e0119
ARG ATUIN_SHA256_ARM64=8848770807b2a9916d644ab84353f6f897b00ed5f9607d9c06b00d24d48621ba
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ENV BASH_ENV=
RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) sha="${ATUIN_SHA256_AMD64}"; atuin_target=x86_64-unknown-linux-musl ;; \
      arm64) sha="${ATUIN_SHA256_ARM64}"; atuin_target=aarch64-unknown-linux-musl ;; \
      *) echo "unsupported TARGETARCH=${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    tmp="$(mktemp -d)"; mkdir -p /tmp/out; \
    curl --fail --location --silent --show-error --retry 5 --retry-all-errors --connect-timeout 20 \
      --output "${tmp}/atuin.tgz" "https://github.com/atuinsh/atuin/releases/download/v${ATUIN_VERSION}/atuin-${atuin_target}.tar.gz"; \
    echo "${sha}  ${tmp}/atuin.tgz" | sha256sum --check --strict -; \
    tar -xzf "${tmp}/atuin.tgz" -C "${tmp}"; \
    install -m 0755 "${tmp}/atuin-${atuin_target}/atuin" /tmp/out/atuin; \
    rm -rf "${tmp}"; \
    /tmp/out/atuin --version | grep -F "${ATUIN_VERSION}"

# hadolint ignore=DL3006
FROM base-${VARIANT} AS tool-ocr
ARG TARGETARCH
# renovate: datasource=github-releases depName=alibaba/open-code-review
ARG OCR_VERSION=1.14.11
ARG OCR_SHA256_AMD64=e8548a703915a0cb71411984a252e500b71c4d6713899fc6356b94043f7aec0b
ARG OCR_SHA256_ARM64=b9115384b4c680759d04266202c4d4210f23c32ac420867ee03a369f89872f2a
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ENV BASH_ENV=
RUN set -eux; \
    case "${TARGETARCH}" in amd64) sha="${OCR_SHA256_AMD64}" ;; arm64) sha="${OCR_SHA256_ARM64}" ;; *) echo "unsupported TARGETARCH=${TARGETARCH}" >&2; exit 1 ;; esac; \
    mkdir -p /tmp/out; \
    curl --fail --location --silent --show-error --retry 5 --retry-all-errors --connect-timeout 20 \
      --output /tmp/out/ocr "https://github.com/alibaba/open-code-review/releases/download/v${OCR_VERSION}/opencodereview-linux-${TARGETARCH}"; \
    echo "${sha}  /tmp/out/ocr" | sha256sum --check --strict -; \
    chmod 0755 /tmp/out/ocr; \
    /tmp/out/ocr --version | grep -F "v${OCR_VERSION}"

# ---------- npm developer CLIs (parallel sibling stage) ---------------------
# A locked project under /opt/devtools/npm instead of `npm i -g`, so Renovate
# manages exact versions and the lockfile. Install scripts are governed by the
# allowScripts policy in tools/npm/package.json. No AI CLIs, and no pnpm
# (upstream pins its own for `dsh plugin`).
# hadolint ignore=DL3006
FROM base-${VARIANT} AS tools-npm
USER root
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ENV BASH_ENV=
RUN install -d -o node -g node /opt/devtools/npm
USER node
COPY --chown=node:node tools/npm/package.json tools/npm/package-lock.json /opt/devtools/npm/
WORKDIR /opt/devtools/npm
RUN set -eux; \
    PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 npm ci --omit=dev --no-audit --no-fund \
      --cache /tmp/npm-cache --strict-allow-scripts; \
    rm -rf /tmp/npm-cache; \
    for b in playwright tsc tsx vite esbuild eslint prettier serve nodemon concurrently dotenv; do \
      test -x "node_modules/.bin/$b" || { echo "missing npm bin: $b" >&2; exit 1; }; \
    done

# ---------- Base patches and Debian developer packages ----------------------
# BuildKit only builds the stage VARIANT selects. Kept free of ARG VARIANT so
# bwrap and superagent (both FROM base-bwrap) share 100% of these layers and
# tools-python below.
# hadolint ignore=DL3006
FROM base-${VARIANT} AS patched-base

ARG DSH_MODULES=/usr/local/lib/node_modules/@deepseek-ai/dsh/node_modules/@deepseek-ai

# Intermediate base stage for tools-python and augmented (which switches back to USER node).
# hadolint ignore=DL3002
USER root
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
# Build steps never source a BASH_ENV: upstream's bwrap base sets one for agent
# shells since runzhliu/deepseek-harness-docker#49, and sourcing it at build
# time would create /workspace/.tmp in the image. Empty means bash sources
# nothing; ours is set at the end, with the rest of our ENV.
ENV BASH_ENV=

# ---------- Patch: SameSite=Lax ------------------------------------------
# Upstream mints the browser-session cookie at /?token= with SameSite=Strict.
# An installed Android PWA (WebAPK) launches via an intent, and Strict blocks
# that intent-initiated top-level navigation. The value is a literal in
# compiled output that neither config nor a hook can reach, and the runtime
# rootfs is read-only, hence a guarded build-time sed: a no-op if upstream
# ships Lax, a loud failure if it rewords the string. Since dsh 0.2.3-alpha.2
# the browser login lives in dsh-host-authentication-token (it was in
# dsh-client-connection). Only that cookie is patched: the Remote connection
# credential (dsh-client-remote-connection, /api/remote.mux) is not opened by
# a PWA launch and keeps upstream's Strict.
RUN set -eux; \
    f="${DSH_MODULES}/dsh-host-authentication-token/lib/index.js"; \
    if grep -q 'HttpOnly; SameSite=Strict' "$f"; then \
      sed -i 's/HttpOnly; SameSite=Strict/HttpOnly; SameSite=Lax/' "$f"; \
    fi; \
    grep -q 'HttpOnly; SameSite=Lax' "$f" \
      || { echo "PATCH GUARD: session cookie string not found in dsh-host-authentication-token; upstream changed it" >&2; exit 1; }; \
    ! grep -q 'SameSite=Strict' "$f"

# ---------- Patch: cross-site page loads -------------------------------------
# The other half of the PWA path above. Since dsh 0.2.3 a request the browser
# marks `Sec-Fetch-Site: cross-site` gets a bare 403 on every route, the page
# itself included (0.2.2 checked only /api and /connect). Launching the
# installed PWA, following a link from another site and returning from a
# sign-in provider on another site are all such requests. The patch admits
# only a top-level GET/HEAD page load (Sec-Fetch-Mode: navigate, Sec-Fetch-Dest:
# document) outside /api and /connect; the Host and Origin checks and every
# other cross-site refusal stay (why and what it costs: docs/remote-browser.md).
# test-dsh-fence.mjs first compares dsh's own fence, unpatched and patched,
# over ~3.4M requests: the build fails if anything else changes. The patch
# fails the build if upstream changes a line it relies on.
COPY scripts/patch-dsh-fence.mjs scripts/test-dsh-fence.mjs /usr/local/lib/deepseek-harness-augmented/
RUN set -eux; \
    f="${DSH_MODULES}/dsh-client-connection/lib/index.js"; \
    node /usr/local/lib/deepseek-harness-augmented/test-dsh-fence.mjs "$f"; \
    node /usr/local/lib/deepseek-harness-augmented/patch-dsh-fence.mjs "$f"; \
    test "$(grep -c 'deepseek-harness-augmented: cross-site page loads' "$f")" = 1; \
    node --input-type=module -e "await import('$f')"

# ---------- Patch: job_output wait visibility --------------------------------
# Stock dsh-tool-jobs silently clamps `job_output(wait: true, timeout_ms)` to
# `maxWaitTimeoutMs` (5s in dsh-superagent's worker preset), omits the cap from
# the tool schema, and returns only `(no new output)\n[status: running]` when
# the wait expires (issue #365). This narrow visibility-only patch includes
# waitDefault/waitCap in the `timeout_ms` schema description and appends
# `wait timed out after <ms>ms` (plus `(capped from <requested>ms)` when
# clamped) to the status detail on timed-out waits of still-running jobs.
# test-dsh-tool-jobs.mjs runs first against the base's unpatched file; the
# patch fails the build if upstream changes any line it relies on.
COPY scripts/patch-dsh-tool-jobs.mjs scripts/test-dsh-tool-jobs.mjs /usr/local/lib/deepseek-harness-augmented/
RUN set -eux; \
    f="${DSH_MODULES}/dsh-tool-jobs/lib/index.js"; \
    node /usr/local/lib/deepseek-harness-augmented/test-dsh-tool-jobs.mjs "$f"; \
    node /usr/local/lib/deepseek-harness-augmented/patch-dsh-tool-jobs.mjs "$f"; \
    test "$(grep -c 'deepseek-harness-augmented: job_output wait visibility' "$f")" = 1; \
    node --input-type=module -e "await import('$f')"

# ---------- Debian developer packages ---------------------------------------
# Upstream (node:24-trixie = buildpack-deps) already provides git, curl, wget,
# jq, ripgrep, unzip, zip, xz, less, rsync, openssh-client, procps, file,
# python3, gcc/make, ImageMagick, Chromium and Xvfb. apt reads the live trixie
# archives (deb.debian.org, no snapshot): the packages installed here (and the
# dependencies they pull in) are refreshed by the weekly rebuild; packages
# already in the base are not upgraded and update with upstream's image.
# The build cache never expires and the bases are pinned by digest, so this
# layer would otherwise never re-run apt. CI sets APT_REFRESH to the run id on
# scheduled and dispatched runs (empty otherwise): those rebuild it and pick up
# the current Debian packages, which the weekly manifest comparison then sees.
# Both builds of a CI job (smoke test, then push) get the same value, so the
# pushed image is the tested one.
ARG APT_REFRESH=
# hadolint ignore=DL3008
RUN set -eux; \
    echo "apt refresh: ${APT_REFRESH:-none}"; \
    apt-get update; \
    apt-get install --yes --no-install-recommends \
      bat \
      default-mysql-client \
      dnsutils \
      docker-buildx \
      docker-cli \
      docker-compose \
      fd-find \
      fonts-noto-color-emoji \
      htop \
      iproute2 \
      lsof \
      nano \
      pkg-config \
      postgresql-client \
      python3-venv \
      redis-tools \
      shellcheck \
      sqlite3 \
      strace \
      tmux \
      tree; \
    rm -rf /var/lib/apt/lists/*; \
    ln -sf /usr/bin/fdfind /usr/local/bin/fd; \
    ln -sf /usr/bin/batcat /usr/local/bin/bat

# ---------- Python libraries (venv, sibling stage) --------------------------
# Built in its own stage FROM patched-base (which already has python3-venv),
# so bumping tools/python/requirements.txt never invalidates the seed profile,
# superagent, npm CLIs, or release binaries.
# On PATH after upstream's: `python` and `pip` are the venv, `python3` stays
# upstream's bare interpreter (agents/AGENTS.md tells the model).
FROM patched-base AS tools-python
COPY tools/python/requirements.txt /opt/devtools/python/requirements.txt
RUN set -eux; \
    python3 -m venv /opt/devtools/venv; \
    /opt/devtools/venv/bin/pip install --no-cache-dir --disable-pip-version-check \
      --only-binary=:all: -r /opt/devtools/python/requirements.txt; \
    /opt/devtools/venv/bin/pip check

# ---------- Final assembly stage --------------------------------------------
FROM patched-base AS augmented

ARG VARIANT
ARG BASE_DEFAULT
ARG BASE_BWRAP
ARG BASE_UNGOOGLED
ARG SUPERAGENT_PLUGIN_DIR
ARG SUPERAGENT_DEFAULTS_DIR
ARG DSH_MODULES=/usr/local/lib/node_modules/@deepseek-ai/dsh/node_modules/@deepseek-ai

# ---------- Contract: what we rely on from the base -------------------------
# Every variant: dsh's sandbox still prefers bwrap on Linux, and dsh still
# reads a shared user-global AGENTS.md from $DSH_AGENTS_HOME (used below).
# bwrap and superagent variants (both FROM the -bwrap.N base): a non-setuid
# bwrap the runtime user can execute (the runtime keeps no-new-privileges;
# compose.bwrap.yaml has the security_opt values).
# Every variant: the base's CHROMIUM_FLAVOR matches (catches a swapped base pin;
# superagent is built FROM BASE_BWRAP, which ships debian Chromium before the
# superagent step below strips Chromium and the desktop stack).
# Every variant: upstream ships gh and glab in /usr/local/bin (we no longer
# install them; README "Developer tools" lists them with a *).
# Every variant: upstream bundles @louisremi/dsh-always-on (its bundle patch is
# in upstream's CMD, restated below) and it honours DSH_ALWAYS_ON, which we set
# to 1 at the end; the plugin is no longer in our seed profile.
RUN set -eux; \
    case "${VARIANT}" in default|bwrap|ungoogled) ;; \
      superagent) ;; \
      *) echo "unsupported VARIANT=${VARIANT} (default|bwrap|ungoogled|superagent)" >&2; exit 1 ;; esac; \
    base_variant="${VARIANT}"; [ "${VARIANT}" != superagent ] || base_variant=bwrap; \
    grep -Eq 'linux: \["bwrap"' "${DSH_MODULES}/dsh-sandbox-local/lib/index.js" \
      || { echo "PATCH GUARD: dsh-sandbox-local no longer prefers bwrap on linux; re-read the sandbox plugin before shipping" >&2; exit 1; }; \
    grep -q '"DSH_AGENTS_HOME"' "${DSH_MODULES}/dsh-home-paths/lib/index.js" \
      || { echo "PATCH GUARD: dsh no longer reads DSH_AGENTS_HOME; agents/AGENTS.md would not reach the model" >&2; exit 1; }; \
    if [ "${base_variant}" = bwrap ]; then \
      bwrap="$(command -v bwrap)" \
        || { echo "PATCH GUARD: base image has no bwrap on PATH; BASE_BWRAP must be the upstream -bwrap.N variant" >&2; exit 1; }; \
      test ! -u "${bwrap}" \
        || { echo "PATCH GUARD: base image bwrap is setuid; our invariant requires a non-setuid bwrap (the runtime keeps no-new-privileges)" >&2; exit 1; }; \
      setpriv --reuid="$(id -u node)" --regid="$(id -g node)" --clear-groups test -x "${bwrap}" \
        || { echo "PATCH GUARD: base image bwrap (${bwrap}) is not executable by the runtime user node" >&2; exit 1; }; \
    fi; \
    if [ -e /opt/deepseek-harness/bwrap-bash-env ]; then \
      echo "NOTE: the ${VARIANT} base ships /opt/deepseek-harness/bwrap-bash-env (upstream's BASH_ENV); augmented-bash-env replaces it for every variant (why: header of scripts/augmented-bash-env)."; \
    fi; \
    for cli in gh glab; do \
      test -x "/usr/local/bin/${cli}" \
        || { echo "PATCH GUARD: base image no longer ships ${cli} in /usr/local/bin; reinstall it here (checksum-pinned) or drop it from the docs" >&2; exit 1; }; \
    done; \
    always_on=/opt/deepseek-harness/plugins/dsh-always-on; \
    test -f "${always_on}/package.json" && test -f "${always_on}/cordis.patch.yml" \
      || { echo "PATCH GUARD: base image no longer bundles dsh-always-on at ${always_on}; re-add it to tools/dsh-plugins (enabled) before shipping" >&2; exit 1; }; \
    grep -q "process.env.DSH_ALWAYS_ON === '0'" "${always_on}/cordis.patch.yml" \
      || { echo "PATCH GUARD: the base's dsh-always-on bundle patch no longer reads DSH_ALWAYS_ON; our DSH_ALWAYS_ON=1 would not switch it on" >&2; exit 1; }; \
    want_flavor=debian; [ "${VARIANT}" != ungoogled ] || want_flavor=ungoogled; \
    test "${CHROMIUM_FLAVOR:-}" = "${want_flavor}" \
      || { echo "PATCH GUARD: VARIANT=${VARIANT} expects base CHROMIUM_FLAVOR=${want_flavor}, base has '${CHROMIUM_FLAVOR:-}'" >&2; exit 1; }

# ---------- Superagent: strip Chromium/desktop, add the plugin & git-lfs ------
# VARIANT=superagent only (the other variants copy nothing and assert so).
# Placed before the seed profile (which links /opt/dsh-superagent) and before
# the independent tool copies below, so a fork bump never invalidates apt,
# release binaries, npm CLIs, or the Python venv.
# Chromium, chromium-docker and the Xvfb/noVNC desktop stack are removed here:
# superagent Executors read untrusted issues/PRs, so the image ships no
# --no-sandbox browser (issue #310; browsing comes from an optional isolated
# sidecar, docs/superagent.md). This is not a guarantee that no browser can run:
# an Executor can still download one into /workspace unless the egress overlay
# blocks it.
# git-lfs: the worker git configuration the plugin writes declares the LFS
# filters (required), so a repository using LFS needs the binary.
COPY --from=superagent --chown=root:root /out/ /
# The import proves the packed plugin loads on this dsh with its production
# dependencies and the runtime's SDK peers (an error would otherwise only show
# at start).
# The purge list comes from dpkg-query through awk (dpkg-query exits 1 when a
# name matches nothing, hence `|| true`; an empty list is caught by the guards) and is word-split on purpose.
# hadolint ignore=DL3008,DL4006,SC2086
RUN set -eux; \
    if [ "${VARIANT}" != superagent ]; then \
      if [ -e "${SUPERAGENT_PLUGIN_DIR}" ] || [ -e "${SUPERAGENT_DEFAULTS_DIR}" ]; then \
        echo "SUPERAGENT GUARD: VARIANT=${VARIANT} must not contain the superagent plugin" >&2; exit 1; \
      fi; \
      exit 0; \
    fi; \
    pkgs="$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 'chromium*' novnc openbox websockify x11-utils x11vnc xterm xvfb 2>/dev/null | awk '$1 == "ii" { print $2 }')" || true; \
    case " $(echo ${pkgs}) " in *" chromium "*) ;; \
      *) echo "SUPERAGENT GUARD: the base no longer has the chromium package installed; re-read how upstream ships its browser before changing this purge (docs/maintenance/bump-upstream.md)" >&2; exit 1 ;; esac; \
    apt-get purge --yes --auto-remove ${pkgs}; \
    left="$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 'chromium*' novnc openbox websockify x11vnc xvfb 2>/dev/null | awk '$1 == "ii" { print $2 }')" || true; \
    test -z "${left}" || { echo "SUPERAGENT GUARD: packages still installed after the purge: ${left}" >&2; exit 1; }; \
    rm -rf \
      /usr/local/bin/chromium-docker \
      /usr/local/bin/chrome \
      /usr/local/bin/google-chrome \
      /usr/local/bin/google-chrome-stable \
      /usr/share/novnc; \
    for b in chromium chromium-docker chrome google-chrome google-chrome-stable Xvfb x11vnc websockify openbox; do \
      ! command -v "${b}" >/dev/null || { echo "SUPERAGENT GUARD: ${b} still present in superagent image" >&2; exit 1; }; \
    done; \
    test ! -e /usr/share/novnc || { echo "SUPERAGENT GUARD: /usr/share/novnc still present in superagent image" >&2; exit 1; }; \
    apt-get update; \
    apt-get install --yes --no-install-recommends git-lfs; \
    rm -rf /var/lib/apt/lists/*; \
    git lfs version; \
    test -f "${SUPERAGENT_PLUGIN_DIR}/lib/index.js"; \
    test -f "${SUPERAGENT_PLUGIN_DIR}/lib/seed.js"; \
    test -s "${SUPERAGENT_DEFAULTS_DIR}/orchestrator.sqlite"; \
    test -s "${SUPERAGENT_DEFAULTS_DIR}/defaults.json"; \
    chmod -R go-w "${SUPERAGENT_PLUGIN_DIR}" "${SUPERAGENT_DEFAULTS_DIR}"; \
    chmod 0644 "${SUPERAGENT_DEFAULTS_DIR}/orchestrator.sqlite"; \
    node --input-type=module -e "await import('${SUPERAGENT_PLUGIN_DIR}/lib/index.js')"; \
    node --no-warnings "${SUPERAGENT_PLUGIN_DIR}/lib/seed.js" --resolve >/dev/null

# ---------- dsh plugins: seed `web` profile -----------------------------------
# tools/dsh-plugins/package.json lists the plugins (exact pins, Renovate-managed)
# and which start enabled. install-dsh-plugins.mjs installs them with dsh's own
# `dsh plugin --profile web add`, as node, so the profile is exactly what that
# command produces at runtime; then deselects the disabled ones and pins the
# pnpm store inside the Harness home. The result is moved out of $DSH_HOME into
# a seed, so the image's $DSH_HOME stays empty like upstream's, and
# augmented-entrypoint copies it into any Harness home without a `web` profile
# (fresh named volume *or* bind mount). Existing profiles are never modified.
# VARIANT=superagent also links /opt/dsh-superagent into the profile, enabled,
# with its stateDir under the Harness home (--superagent; the build fails if
# dsh would refuse the plugin as incompatible).
ARG SEED_DIR=/opt/deepseek-harness-augmented/seed
COPY tools/dsh-plugins/package.json /opt/deepseek-harness-augmented/dsh-plugins.json
COPY scripts/install-dsh-plugins.mjs /usr/local/lib/deepseek-harness-augmented/install-dsh-plugins.mjs
RUN install -d -o node -g node "${SEED_DIR}"
USER node
RUN set -eux; \
    test -z "$(ls -A "${DSH_HOME}")"; \
    set --; [ "${VARIANT}" != superagent ] || set -- --superagent "${SUPERAGENT_PLUGIN_DIR}"; \
    node /usr/local/lib/deepseek-harness-augmented/install-dsh-plugins.mjs \
      /opt/deepseek-harness-augmented/dsh-plugins.json "$@"; \
    # augmented-entrypoint moves this pin when it seeds another DSH_HOME.
    grep -qx "storeDir: /home/node/.dsh/pnpm-store" "${DSH_HOME}/profiles/web/pnpm-workspace.yaml" \
      || { echo "PLUGIN GUARD: the seed's pnpm store pin is not /home/node/.dsh/pnpm-store (DSH_HOME=${DSH_HOME}); update seed_home in augmented-entrypoint" >&2; exit 1; }; \
    mv "${DSH_HOME}/profiles" "${DSH_HOME}/pnpm-store" "${SEED_DIR}/"; \
    # Make the seed profile world-readable in this same layer (dsh plugin creates
    # some files 0600/0700 owned by node) so another UID (e.g. Unraid 99:100)
    # can copy it without an OverlayFS copy-up layer.
    chmod -R a+rX,go-w "${SEED_DIR}"; \
    rm -rf "${DSH_HOME}/npm-cache" "${DSH_HOME}/logs"; \
    test -z "$(ls -A "${DSH_HOME}")" \
      || { ls -la "${DSH_HOME}" >&2; echo "PLUGIN GUARD: unexpected leftovers in ${DSH_HOME}" >&2; exit 1; }; \
    # pnpm writes its update-check state under $HOME, which upstream sets to
    # /workspace. Keep /workspace empty like upstream's: Docker copies it into
    # every fresh volume mounted there, and the superagent's auto-clone needs
    # an empty DSH_SUPERAGENT_REPO_DIR=/workspace.
    rm -rf /workspace/.local; \
    test -z "$(ls -A /workspace)" \
      || { ls -la /workspace >&2; echo "PLUGIN GUARD: unexpected leftovers in /workspace" >&2; exit 1; }
USER root

# ---------- Independent tool layers (copied after seed profile) --------------
# Nothing above uses these, so a bump to npm, Python, or any single release
# binary only copies its layer and regenerates MANIFEST.txt.
COPY --from=tools-python --chown=root:root /opt/devtools/venv /opt/devtools/venv
COPY --from=tools-python --chown=root:root /opt/devtools/python /opt/devtools/python
COPY --from=tools-npm --chown=root:root /opt/devtools/npm /opt/devtools/npm
COPY --from=tool-yq --chown=root:root /tmp/out/yq /usr/local/bin/yq
COPY --from=tool-fzf --chown=root:root /tmp/out/fzf /usr/local/bin/fzf
COPY --from=tool-atuin --chown=root:root /tmp/out/atuin /usr/local/bin/atuin
COPY --from=tool-ocr --chown=root:root /tmp/out/ocr /usr/local/bin/ocr

# ---------- Entrypoint wrapper ----------------------------------------------
# Seeds the profile (above), then execs upstream's entrypoint unchanged.
# Setting ENTRYPOINT resets CMD, so CMD restates upstream's exactly
# (scripts/smoke.sh compares it with the base image's).
COPY scripts/augmented-entrypoint /usr/local/bin/augmented-entrypoint

# ---------- Model-facing instructions ---------------------------------------
# dsh loads $DSH_HOME/AGENTS.md (the user's own) and then $DSH_AGENTS_HOME/AGENTS.md
# as user-global instructions for every session. Read-only directories in the
# image keep the file in step with the image (a copy into mutable user memory
# would go stale). Desktop variants bake both the desktop copy (default) and
# a headless copy (used when DSH_DESKTOP_ENABLED=0); superagent bakes only the
# no-browser copy (no Chromium, no noVNC). augmented-entrypoint switches to the
# headless copy when DSH_DESKTOP_ENABLED=0, and appends a sidecar Browser
# section when DSH_BROWSER_CDP_URL is set. Override DSH_AGENTS_HOME to use
# another directory. VARIANT=superagent also bakes
# /opt/deepseek-harness-augmented/agents-friction (the no-browser AGENTS.md +
# superagent/friction-log.md), opted into at runtime via
# DSH_SUPERAGENT_FRICTION_LOGS=1 in augmented-entrypoint.
COPY agents/ /tmp/agents-src/
COPY scripts/augmented-render-agents.mjs /usr/local/lib/deepseek-harness-augmented/augmented-render-agents.mjs
RUN set -eux; \
    render=/usr/local/lib/deepseek-harness-augmented/augmented-render-agents.mjs; \
    if [ "${VARIANT}" = superagent ]; then \
      node "${render}" /tmp/agents-src/AGENTS.md /opt/deepseek-harness-augmented/agents/AGENTS.md --nobrowser; \
    else \
      node "${render}" /tmp/agents-src/AGENTS.md /opt/deepseek-harness-augmented/agents/AGENTS.md --desktop; \
      node "${render}" /tmp/agents-src/AGENTS.md /opt/deepseek-harness-augmented/agents-headless/AGENTS.md --headless; \
      chmod 0644 /opt/deepseek-harness-augmented/agents-headless/AGENTS.md; \
    fi; \
    chmod 0644 /opt/deepseek-harness-augmented/agents/AGENTS.md; \
    rm -rf /tmp/agents-src
# COPY + rm instead of a bind mount: a mount target would stay behind as an
# empty directory in every variant.
COPY --from=friction-log /out/ /tmp/friction-log/
RUN set -eux; \
    if [ "${VARIANT}" != superagent ]; then \
      if [ -e /tmp/friction-log/friction-log.md ] || [ -e /opt/deepseek-harness-augmented/agents-friction ]; then \
        echo "SUPERAGENT GUARD: VARIANT=${VARIANT} must not contain friction-log instructions" >&2; exit 1; \
      fi; \
      rm -rf /tmp/friction-log; \
      exit 0; \
    fi; \
    test -s /tmp/friction-log/friction-log.md; \
    install -d -m 0755 /opt/deepseek-harness-augmented/agents-friction; \
    { cat /opt/deepseek-harness-augmented/agents/AGENTS.md; printf '\n'; cat /tmp/friction-log/friction-log.md; } \
      > /opt/deepseek-harness-augmented/agents-friction/AGENTS.md; \
    chmod 0644 /opt/deepseek-harness-augmented/agents-friction/AGENTS.md; \
    rm -rf /tmp/friction-log

# ---------- Persistent per-project TMPDIR -----------------------------------
# bash sources $BASH_ENV before every dsh tool call; the script points TMPDIR
# at <project>/.tmp (why: the script's header).
ARG BASH_ENV_SCRIPT=/opt/deepseek-harness-augmented/augmented-bash-env
COPY scripts/augmented-bash-env ${BASH_ENV_SCRIPT}

# Upstream binaries (dsh, pnpm, node, python3, chromium) keep precedence:
# devtools are appended to PATH, never prepended.
ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/opt/devtools/npm/node_modules/.bin:/opt/devtools/venv/bin \
    DSH_AGENTS_HOME=/opt/deepseek-harness-augmented/agents \
    PLAYWRIGHT_BROWSERS_PATH=0 \
    PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 \
    BASH_ENV=${BASH_ENV_SCRIPT}

# Upstream bundles @louisremi/dsh-always-on (Download / Show files / Edit,
# Files-tree management, no "Open in <app>") but ships it off (DSH_ALWAYS_ON=0).
# This image is for remote browsers, where it is the point: on by default.
# DSH_ALWAYS_ON=0 at run time restores stock dsh; DSH_ALWAYS_ON_CDN=0 keeps
# its editor off cdn.jsdelivr.net (docs/plugins.md).
ENV DSH_ALWAYS_ON=1

# ---------- Manifest (drives "publish only when something changed") --------
COPY scripts/write-manifest.sh /usr/local/lib/deepseek-harness-augmented/write-manifest.sh
RUN set -eux; \
    chmod 0755 /usr/local/bin/augmented-entrypoint /usr/local/lib/deepseek-harness-augmented/write-manifest.sh; \
    sh -n /usr/local/bin/augmented-entrypoint; \
    chmod 0644 "${BASH_ENV}"; \
    bash -n "${BASH_ENV}"; \
    base_variant="${VARIANT}"; [ "${VARIANT}" != superagent ] || base_variant=bwrap; \
    case "${base_variant}" in default) base="${BASE_DEFAULT}" ;; bwrap) base="${BASE_BWRAP}" ;; ungoogled) base="${BASE_UNGOOGLED}" ;; esac; \
    BASE_IMAGE="${base}" VARIANT="${VARIANT}" SEED_DIR="${SEED_DIR}" \
      /usr/local/lib/deepseek-harness-augmented/write-manifest.sh > /opt/devtools/MANIFEST.txt; \
    test -s /opt/devtools/MANIFEST.txt

USER node
WORKDIR /workspace

ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/augmented-entrypoint"]
CMD ["web", "--patch", "/opt/deepseek-harness/plugins/dsh-always-on/cordis.patch.yml", "--patch", "/opt/deepseek-harness/web.cordis.patch.yml", "--no-open"]

# Metadata last so a new revision only changes image config.
ARG IMAGE_VERSION=dev
ARG IMAGE_REVISION=unknown
LABEL org.opencontainers.image.title="DeepSeek Harness, augmented (${VARIANT})" \
      org.opencontainers.image.description="The ${VARIANT} variant of dsh-software-factory: the upstream runzhliu/deepseek-harness image in the ...base label, with a SameSite=Lax session cookie, cross-site page loads admitted, developer tooling, pre-installed dsh plugins and a model-facing AGENTS.md; the superagent variant adds our dsh-superagent fork (...superagent.* labels)" \
      org.opencontainers.image.source="https://github.com/louisremi/dsh-software-factory" \
      org.opencontainers.image.url="https://github.com/louisremi/dsh-software-factory" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${IMAGE_VERSION}" \
      org.opencontainers.image.revision="${IMAGE_REVISION}" \
      io.github.louisremi.deepseek-harness-augmented.variant="${VARIANT}" \
      io.github.louisremi.deepseek-harness-augmented.patches="samesite-lax,cross-site-page-loads,job-output-wait-visibility"

# The superagent variant also labels the fork commit it contains. A stage of
# its own, after everything else, so a fork bump only changes this image
# config: SUPERAGENT_* ARGs in the augmented stage would invalidate its every
# step (static-check keeps them out).
FROM augmented AS labels-default
FROM augmented AS labels-bwrap
FROM augmented AS labels-ungoogled
FROM augmented AS labels-superagent
# Chromium, chromium-docker and the desktop stack were removed above: disable
# the desktop stack by default and clear the base's dead browser env pointers.
ENV DSH_DESKTOP_ENABLED=0 \
    CHROMIUM_FLAVOR=none \
    CHROME_BIN= \
    CHROME_PATH= \
    BROWSER= \
    PUPPETEER_EXECUTABLE_PATH= \
    DISPLAY=
ARG SUPERAGENT_REVISION
ARG SUPERAGENT_SHA256
LABEL io.github.louisremi.deepseek-harness-augmented.superagent.source="https://github.com/louisremi/dsh-superagent-prototype" \
      io.github.louisremi.deepseek-harness-augmented.superagent.revision="${SUPERAGENT_REVISION}" \
      io.github.louisremi.deepseek-harness-augmented.superagent.sha256="${SUPERAGENT_SHA256}"
# hadolint ignore=DL3006
FROM labels-${VARIANT}
