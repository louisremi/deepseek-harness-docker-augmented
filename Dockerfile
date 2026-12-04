# syntax=docker/dockerfile:1.7
#
# louisremi/deepseek-harness-augmented
#
# One Dockerfile, three variants, each built FROM the matching upstream
# runzhliu/deepseek-harness image (https://github.com/runzhliu/deepseek-harness-docker):
#
#   VARIANT=default    <X-rN>                -> <X-rN>-augmented.<N>               (:latest)
#   VARIANT=bwrap      <X-rN>-bwrap.<B>      -> <X-rN>-bwrap.<B>-augmented.<N>     (:bwrap)
#   VARIANT=ungoogled  <X-rN>-ungoogled.<U>  -> <X-rN>-ungoogled.<U>-augmented.<N> (:ungoogled)
#
# Upstream's -market variant is deliberately not derived: dshmarket ships here
# as a (disabled) profile plugin instead. On top of each base we add only:
#   1. two guarded patches for remote browsers: the SameSite=Lax session
#      cookie, and cross-site page loads through dsh's request-source fence;
#   2. developer tooling: apt tools, release binaries, npm CLIs and a Python
#      venv (README.md "Developer tools"; AI CLIs are out of scope), on top of
#      what upstream already ships;
#   3. dsh plugins pre-installed in a seed `web` profile (tools/dsh-plugins),
#      and upstream's bundled @louisremi/dsh-always-on switched on
#      (DSH_ALWAYS_ON=1; upstream ships it off);
#   4. a model-facing AGENTS.md describing all of the above (agents/AGENTS.md);
#   5. BASH_ENV, giving the agent's shell a persistent per-project TMPDIR
#      (scripts/augmented-bash-env).
# Everything is pinned and kept current by Renovate (renovate.json5). Read the
# repository's AGENTS.md before editing this file.

# The three bases always come from the same upstream release (<X-rN>);
# scripts/static-check.sh enforces it and Renovate bumps them as one group.
# renovate: datasource=docker depName=upstream-default packageName=runzhliu/deepseek-harness
ARG BASE_DEFAULT=docker.io/runzhliu/deepseek-harness:0.2.3-alpha.3-r2@sha256:26ba143d06778595037a21c27432d6265200f6d48581a614961c8bfde639a4c8
# renovate: datasource=docker depName=upstream-bwrap packageName=runzhliu/deepseek-harness
ARG BASE_BWRAP=docker.io/runzhliu/deepseek-harness:0.2.3-alpha.3-r2-bwrap.1@sha256:cca16cce866eeb4b9f5a27e4c07fae9a77b2ad3c7f4fee7e014406d944298361
# renovate: datasource=docker depName=upstream-ungoogled packageName=runzhliu/deepseek-harness
ARG BASE_UNGOOGLED=docker.io/runzhliu/deepseek-harness:0.2.3-alpha.3-r2-ungoogled.1@sha256:cb0f27547cedeb669d54f09b9e360b56cff2d309409a34a920f1b1cd20710aa1
ARG VARIANT=default

FROM ${BASE_DEFAULT} AS base-default
FROM ${BASE_BWRAP} AS base-bwrap
FROM ${BASE_UNGOOGLED} AS base-ungoogled

# BuildKit only builds the stage VARIANT selects.
# hadolint ignore=DL3006
FROM base-${VARIANT}

ARG VARIANT
ARG BASE_DEFAULT
ARG BASE_BWRAP
ARG BASE_UNGOOGLED
ARG TARGETARCH
ARG DSH_MODULES=/usr/local/lib/node_modules/@deepseek-ai/dsh/node_modules/@deepseek-ai

USER root
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
# Build steps never source a BASH_ENV: upstream's bwrap base sets one for agent
# shells since runzhliu/deepseek-harness-docker#49, and sourcing it at build
# time would create /workspace/.tmp in the image. Empty means bash sources
# nothing; ours is set at the end, with the rest of our ENV.
ENV BASH_ENV=

# ---------- Contract: what we rely on from the base -------------------------
# Every variant: dsh's sandbox still prefers bwrap on Linux, and dsh still
# reads a shared user-global AGENTS.md from $DSH_AGENTS_HOME (used below).
# bwrap variant: a non-setuid bwrap the runtime user can execute (the runtime
# keeps no-new-privileges; compose.bwrap.yaml has the security_opt values).
# Every variant: CHROMIUM_FLAVOR matches (catches a swapped base pin).
# Every variant: upstream bundles @louisremi/dsh-always-on (its bundle patch is
# in upstream's CMD, restated below) and it honours DSH_ALWAYS_ON, which we set
# to 1 at the end; the plugin is no longer in our seed profile.
RUN set -eux; \
    case "${VARIANT}" in default|bwrap|ungoogled) ;; \
      *) echo "unsupported VARIANT=${VARIANT} (default|bwrap|ungoogled)" >&2; exit 1 ;; esac; \
    grep -Eq 'linux: \["bwrap"' "${DSH_MODULES}/dsh-sandbox-local/lib/index.js" \
      || { echo "PATCH GUARD: dsh-sandbox-local no longer prefers bwrap on linux; re-read the sandbox plugin before shipping" >&2; exit 1; }; \
    grep -q '"DSH_AGENTS_HOME"' "${DSH_MODULES}/dsh-home-paths/lib/index.js" \
      || { echo "PATCH GUARD: dsh no longer reads DSH_AGENTS_HOME; agents/AGENTS.md would not reach the model" >&2; exit 1; }; \
    if [ "${VARIANT}" = bwrap ]; then \
      bwrap="$(command -v bwrap)" \
        || { echo "PATCH GUARD: base image has no bwrap on PATH; BASE_BWRAP must be the upstream -bwrap.N variant" >&2; exit 1; }; \
      test ! -u "${bwrap}" \
        || { echo "PATCH GUARD: base image bwrap is setuid; our invariant requires a non-setuid bwrap (the runtime keeps no-new-privileges)" >&2; exit 1; }; \
      setpriv --reuid="$(id -u node)" --regid="$(id -g node)" --clear-groups test -x "${bwrap}" \
        || { echo "PATCH GUARD: base image bwrap (${bwrap}) is not executable by the runtime user node" >&2; exit 1; }; \
    fi; \
    if [ -e /opt/deepseek-harness/bwrap-bash-env ]; then \
      echo "NOTE: the ${VARIANT} base ships /opt/deepseek-harness/bwrap-bash-env (upstream's BASH_ENV); augmented-bash-env replaces it for every variant (README: Scratch files and /tmp)."; \
    fi; \
    always_on=/opt/deepseek-harness/plugins/dsh-always-on; \
    test -f "${always_on}/package.json" && test -f "${always_on}/cordis.patch.yml" \
      || { echo "PATCH GUARD: base image no longer bundles dsh-always-on at ${always_on}; re-add it to tools/dsh-plugins (enabled) before shipping" >&2; exit 1; }; \
    grep -q "process.env.DSH_ALWAYS_ON === '0'" "${always_on}/cordis.patch.yml" \
      || { echo "PATCH GUARD: the base's dsh-always-on bundle patch no longer reads DSH_ALWAYS_ON; our DSH_ALWAYS_ON=1 would not switch it on" >&2; exit 1; }; \
    want_flavor=debian; [ "${VARIANT}" != ungoogled ] || want_flavor=ungoogled; \
    test "${CHROMIUM_FLAVOR:-}" = "${want_flavor}" \
      || { echo "PATCH GUARD: VARIANT=${VARIANT} expects CHROMIUM_FLAVOR=${want_flavor}, base has '${CHROMIUM_FLAVOR:-}'" >&2; exit 1; }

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
# other cross-site refusal stay (why and what it costs: README, item 1).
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

# ---------- Debian developer packages ---------------------------------------
# Upstream (node:24-trixie = buildpack-deps) already provides git, curl, wget,
# jq, ripgrep, unzip, zip, xz, less, rsync, openssh-client, procps, file,
# python3, gcc/make, ImageMagick, Chromium and Xvfb. Debian packages follow the
# base image's trixie snapshot and are refreshed by the weekly rebuild.
# hadolint ignore=DL3008
RUN set -eux; \
    apt-get update; \
    apt-get install --yes --no-install-recommends \
      bat \
      default-mysql-client \
      dnsutils \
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

# ---------- Release binaries (checksum-pinned, both architectures) ---------
# renovate: datasource=github-releases depName=cli/cli
ARG GH_VERSION=2.106.0
ARG GH_SHA256_AMD64=d76d387b8fe7619b9b7bfdf40883fa2b38f6e80cf773a3f4b1fcd5e8070ab346
ARG GH_SHA256_ARM64=8951c515bd53f48b5b98803441d88673651beac96cebbc07a04c3311867148e5
# renovate: datasource=github-releases depName=mikefarah/yq
ARG YQ_VERSION=4.54.3
ARG YQ_SHA256_AMD64=129534601871538efe0ba4c5e62a34fb1d5f469bcb975c4fddeb467d82974973
ARG YQ_SHA256_ARM64=89f69310b61b68d1245065a1241d1fc843f7a36cd6103ffd77ad987613bd1b67
# renovate: datasource=github-releases depName=junegunn/fzf
ARG FZF_VERSION=0.75.0
ARG FZF_SHA256_AMD64=0d6640f83582d991cf429754baad64b07e3a4e439a6019670f4b91da1314141c
ARG FZF_SHA256_ARM64=bd0717badb6a5620387e014bb94209aac4d9eab6ab77b5348eabb0833aeb4d59
# renovate: datasource=github-releases depName=atuinsh/atuin
ARG ATUIN_VERSION=18.25.1
ARG ATUIN_SHA256_AMD64=f2bc97588d5aa91f49b992298544e13776df044cb4baf606875c7cc8444e9e00
ARG ATUIN_SHA256_ARM64=a76aff915be408f15eca033dfbd555bb8d1237e83b09562f7481636f7894555f
# renovate: datasource=gitlab-releases depName=gitlab-org/cli
ARG GLAB_VERSION=1.134.0
ARG GLAB_SHA256_AMD64=cf27589ab886285a89666d7e58dbd602ece1b54a0d98d99fad1b6b080aa4fa86
ARG GLAB_SHA256_ARM64=6947614392e2046ea25578bbe1c34ed1b4bd0a63ba7ad20b9a3e5a0759b8b403
# renovate: datasource=github-releases depName=alibaba/open-code-review
ARG OCR_VERSION=1.14.8
ARG OCR_SHA256_AMD64=fd82b5ddc1599fbad0680231a74e5292d4d7158522642e06c9229ed6ef32365f
ARG OCR_SHA256_ARM64=09b9eef03fc433742ba224dfdc9036603ca4d4e5c9b58cb8716009332bded040

# hadolint ignore=DL3008
RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) arch_uc=AMD64; atuin_target=x86_64-unknown-linux-musl ;; \
      arm64) arch_uc=ARM64; atuin_target=aarch64-unknown-linux-musl ;; \
      *) echo "unsupported TARGETARCH=${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    sha() { eval "printf '%s' \"\${$1_SHA256_${arch_uc}}\""; }; \
    fetch() { curl --fail --location --silent --show-error --retry 5 --retry-all-errors --connect-timeout 20 --output "$2" "$1"; }; \
    tmp="$(mktemp -d)"; \
    \
    fetch "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_${TARGETARCH}.deb" "$tmp/gh.deb"; \
    echo "$(sha GH)  $tmp/gh.deb" | sha256sum --check --strict -; \
    apt-get update; apt-get install --yes --no-install-recommends "$tmp/gh.deb"; rm -rf /var/lib/apt/lists/*; \
    \
    fetch "https://github.com/mikefarah/yq/releases/download/v${YQ_VERSION}/yq_linux_${TARGETARCH}" "$tmp/yq"; \
    echo "$(sha YQ)  $tmp/yq" | sha256sum --check --strict -; \
    install -m 0755 "$tmp/yq" /usr/local/bin/yq; \
    \
    fetch "https://github.com/junegunn/fzf/releases/download/v${FZF_VERSION}/fzf-${FZF_VERSION}-linux_${TARGETARCH}.tar.gz" "$tmp/fzf.tgz"; \
    echo "$(sha FZF)  $tmp/fzf.tgz" | sha256sum --check --strict -; \
    tar -xzf "$tmp/fzf.tgz" -C /usr/local/bin fzf; \
    \
    fetch "https://github.com/atuinsh/atuin/releases/download/v${ATUIN_VERSION}/atuin-${atuin_target}.tar.gz" "$tmp/atuin.tgz"; \
    echo "$(sha ATUIN)  $tmp/atuin.tgz" | sha256sum --check --strict -; \
    mkdir "$tmp/atuin"; tar -xzf "$tmp/atuin.tgz" -C "$tmp/atuin"; \
    install -m 0755 "$tmp/atuin/atuin-${atuin_target}/atuin" /usr/local/bin/atuin; \
    \
    fetch "https://gitlab.com/gitlab-org/cli/-/releases/v${GLAB_VERSION}/downloads/glab_${GLAB_VERSION}_linux_${TARGETARCH}.tar.gz" "$tmp/glab.tgz"; \
    echo "$(sha GLAB)  $tmp/glab.tgz" | sha256sum --check --strict -; \
    mkdir "$tmp/glab"; tar -xzf "$tmp/glab.tgz" -C "$tmp/glab" bin/glab; \
    install -m 0755 "$tmp/glab/bin/glab" /usr/local/bin/glab; \
    \
    fetch "https://github.com/alibaba/open-code-review/releases/download/v${OCR_VERSION}/opencodereview-linux-${TARGETARCH}" "$tmp/ocr"; \
    echo "$(sha OCR)  $tmp/ocr" | sha256sum --check --strict -; \
    install -m 0755 "$tmp/ocr" /usr/local/bin/ocr; \
    \
    rm -rf "$tmp"; \
    test "$(dpkg-query -W -f='${Version}' gh)" = "${GH_VERSION}"; \
    yq --version | grep -F "${YQ_VERSION}"; \
    test "$(fzf --version | awk '{print $1}')" = "${FZF_VERSION}"; \
    atuin --version | grep -F "${ATUIN_VERSION}"; \
    test "$(XDG_CONFIG_HOME="$(mktemp -d)" glab --version | awk '{print $2}')" = "${GLAB_VERSION}"; \
    ocr --version | grep -F "v${OCR_VERSION}"

# ---------- npm developer CLIs ----------------------------------------------
# A locked project under /opt/devtools/npm instead of `npm i -g`, so Renovate
# manages exact versions and the lockfile. Install scripts are governed by the
# allowScripts policy in tools/npm/package.json. No AI CLIs, and no pnpm
# (upstream pins its own for `dsh plugin`).
COPY tools/npm/package.json tools/npm/package-lock.json /opt/devtools/npm/
WORKDIR /opt/devtools/npm
RUN set -eux; \
    PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 npm ci --omit=dev --no-audit --no-fund \
      --cache /tmp/npm-cache --strict-allow-scripts; \
    rm -rf /tmp/npm-cache; \
    for b in playwright tsc tsx vite esbuild eslint prettier serve nodemon concurrently dotenv; do \
      test -x "node_modules/.bin/$b" || { echo "missing npm bin: $b" >&2; exit 1; }; \
    done
WORKDIR /

# ---------- Python libraries (venv) -----------------------------------------
# On PATH after upstream's: `python` and `pip` are the venv, `python3` stays
# upstream's bare interpreter (agents/AGENTS.md tells the model).
COPY tools/python/requirements.txt /opt/devtools/python/requirements.txt
RUN set -eux; \
    python3 -m venv /opt/devtools/venv; \
    /opt/devtools/venv/bin/pip install --no-cache-dir --disable-pip-version-check \
      --only-binary=:all: -r /opt/devtools/python/requirements.txt; \
    /opt/devtools/venv/bin/pip check

# ---------- dsh plugins: seed `web` profile -----------------------------------
# tools/dsh-plugins/package.json lists the plugins (exact pins, Renovate-managed)
# and which start enabled. install-dsh-plugins.mjs installs them with dsh's own
# `dsh plugin --profile web add`, as node, so the profile is exactly what that
# command produces at runtime; then deselects the disabled ones and pins the
# pnpm store inside the Harness home. The result is moved out of $DSH_HOME into
# a seed, so the image's $DSH_HOME stays empty like upstream's, and
# augmented-entrypoint copies it into any Harness home without a `web` profile
# (fresh named volume *or* bind mount). Existing profiles are never modified.
ARG SEED_DIR=/opt/deepseek-harness-augmented/seed
COPY tools/dsh-plugins/package.json /opt/deepseek-harness-augmented/dsh-plugins.json
COPY scripts/install-dsh-plugins.mjs /usr/local/lib/deepseek-harness-augmented/install-dsh-plugins.mjs
RUN install -d -o node -g node "${SEED_DIR}"
USER node
RUN set -eux; \
    test -z "$(ls -A "${DSH_HOME}")"; \
    node /usr/local/lib/deepseek-harness-augmented/install-dsh-plugins.mjs \
      /opt/deepseek-harness-augmented/dsh-plugins.json; \
    mv "${DSH_HOME}/profiles" "${DSH_HOME}/pnpm-store" "${SEED_DIR}/"; \
    rm -rf "${DSH_HOME}/npm-cache" "${DSH_HOME}/logs"; \
    test -z "$(ls -A "${DSH_HOME}")" \
      || { ls -la "${DSH_HOME}" >&2; echo "PLUGIN GUARD: unexpected leftovers in ${DSH_HOME}" >&2; exit 1; }
USER root

# ---------- Entrypoint wrapper ----------------------------------------------
# Seeds the profile (above), then execs upstream's entrypoint unchanged.
# Setting ENTRYPOINT resets CMD, so CMD restates upstream's exactly
# (scripts/smoke.sh compares it with the base image's).
COPY scripts/augmented-entrypoint /usr/local/bin/augmented-entrypoint

# ---------- Model-facing instructions ---------------------------------------
# dsh loads $DSH_HOME/AGENTS.md (the user's own) and then $DSH_AGENTS_HOME/AGENTS.md
# as user-global instructions for every session. A read-only directory in the
# image keeps the file in step with the image (a copy into mutable user memory
# would go stale). Override DSH_AGENTS_HOME to use another directory.
COPY agents/ /opt/deepseek-harness-augmented/agents/

# ---------- Persistent per-project TMPDIR -----------------------------------
# bash sources $BASH_ENV before every dsh tool call; the script points TMPDIR
# at <project>/.tmp (why: README "Scratch files and /tmp").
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
# its editor off cdn.jsdelivr.net (README "dsh plugins").
ENV DSH_ALWAYS_ON=1

# ---------- Manifest (drives "publish only when something changed") --------
COPY scripts/write-manifest.sh /usr/local/lib/deepseek-harness-augmented/write-manifest.sh
RUN set -eux; \
    chmod 0755 /usr/local/bin/augmented-entrypoint /usr/local/lib/deepseek-harness-augmented/write-manifest.sh; \
    sh -n /usr/local/bin/augmented-entrypoint; \
    chmod 0644 "${BASH_ENV}"; \
    bash -n "${BASH_ENV}"; \
    case "${VARIANT}" in \
      default) base="${BASE_DEFAULT}" ;; bwrap) base="${BASE_BWRAP}" ;; ungoogled) base="${BASE_UNGOOGLED}" ;; \
    esac; \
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
      org.opencontainers.image.description="runzhliu/deepseek-harness (${VARIANT} variant) with a SameSite=Lax session cookie, cross-site page loads admitted, developer tooling, pre-installed dsh plugins and a model-facing AGENTS.md" \
      org.opencontainers.image.source="https://github.com/louisremi/deepseek-harness-docker-augmented" \
      org.opencontainers.image.url="https://github.com/louisremi/deepseek-harness-docker-augmented" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${IMAGE_VERSION}" \
      org.opencontainers.image.revision="${IMAGE_REVISION}" \
      io.github.louisremi.deepseek-harness-augmented.variant="${VARIANT}" \
      io.github.louisremi.deepseek-harness-augmented.patches="samesite-lax,cross-site-page-loads"
