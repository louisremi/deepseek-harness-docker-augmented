#!/usr/bin/env bash
# Smoke-test a built louisremi/dsh-software-factory image.
#
#   scripts/smoke.sh <image> [default|bwrap|ungoogled|superagent]
#
# Runs every check under the hardening of compose.yaml (read-only rootfs,
# noexec /tmp, cap_drop ALL, no-new-privileges, pids limit), plus the
# security_opt values of compose.bwrap.yaml for the bwrap and superagent
# variants (superagent is the bwrap variant plus dsh-superagent: it gets every
# bwrap check, then its own). Exits non-zero on the first failure.
set -Eeuo pipefail

image="${1:?usage: smoke.sh <image> [default|bwrap|ungoogled|superagent]}"
variant="${2:-default}"
root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/tag-scheme.sh
. "${root}/scripts/tag-scheme.sh"
[[ -n "${VARIANT_BASE[${variant}]:-}" ]] || { echo "unknown variant ${variant} (${VARIANTS[*]})" >&2; exit 2; }
# The upstream base this variant is built FROM.
base_variant="${VARIANT_BASE[${variant}]}"
# shellcheck source=scripts/base-pin.sh
. "${root}/scripts/base-pin.sh"
suffix="${RANDOM}-$$"
containers=()
volumes=()
tmpfiles=()
make_tmp() {
  local f
  f="$(mktemp "${TMPDIR:-/tmp}/${1}.XXXXXX")"
  tmpfiles+=("${f}")
  printf '%s' "${f}"
}
cookie_jar="$(make_tmp dsh-augmented-smoke-cookie)"
headers="$(make_tmp dsh-augmented-smoke-headers)"
stock_jar="$(make_tmp dsh-augmented-smoke-cookie-stock)"

# shellcheck disable=SC2317  # invoked by the trap (shellcheck < 0.10 misses it)
cleanup() {
  local c v
  for c in "${containers[@]}"; do docker container rm --force "${c}" >/dev/null 2>&1 || true; done
  # Also every container named with this run's suffix: `start` runs inside
  # $(...), so its containers+= never reaches this shell. Left running, each
  # holds dsh's inotify watchers, until a later run's dsh fails with EMFILE.
  docker container ls --all --quiet --filter "name=-${suffix}\$" \
    | xargs -r docker container rm --force >/dev/null 2>&1 || true
  for v in "${volumes[@]}"; do docker volume rm "${v}" >/dev/null 2>&1 || true; done
  rm -f "${cookie_jar}" "${headers}" "${stock_jar}"
  (( ${#tmpfiles[@]} == 0 )) || rm -f "${tmpfiles[@]}"
}
trap cleanup EXIT INT TERM

# shellcheck disable=SC2054  # commas are tmpfs mount options
hardening=(
  --read-only
  --tmpfs /tmp:rw,noexec,nosuid,nodev,size=512m
  --tmpfs /workspace:rw,nosuid,nodev,size=512m,uid=1000,gid=1000
  --cap-drop ALL
  --security-opt no-new-privileges:true
  --pids-limit 512
)
if [[ "${base_variant}" == bwrap ]]; then
  hardening+=(
    --security-opt seccomp=unconfined
    --security-opt systempaths=unconfined
    --security-opt apparmor=unconfined
  )
fi

run() { docker run --rm "${hardening[@]}" --entrypoint bash "${image}" -ec "$1"; }
pass() { printf 'ok   %s\n' "$1"; }
warn() { printf 'WARN %s\n' "$1" >&2; [[ -z "${GITHUB_ACTIONS:-}" ]] || printf '::warning::%s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1" >&2; exit 1; }
# Read logs into a string first: `docker logs | grep -q` under pipefail fails
# with SIGPIPE whenever grep matches before docker logs finishes writing.
logs() { docker logs "$@" 2>&1 || true; }
logged() { local c="$1"; shift; grep "$@" <<<"$(logs "${c}")"; }

arg() {  # read an ARG default from the Dockerfile
  sed -n "s/^ARG $1=//p" "${root}/Dockerfile" | head -n1
}
plugins="${root}/tools/dsh-plugins/package.json"
plugin_names() { jq -r '.dependencies | keys[]' "${plugins}"; }
plugin_version() { jq -r --arg n "$1" '.dependencies[$n]' "${plugins}"; }
plugin_enabled() { jq -e --arg n "$1" '.dshPlugins.enabled | index($n)' "${plugins}" >/dev/null; }

# --- 1. upstream contract still holds ---------------------------------------
base_ref="$(base_pin "${base_variant^^}")"
base_tag="$(base_tag_of "${base_ref}")"
expected_dsh="$(base_dsh_version_of "${base_tag}")"
actual_dsh="$(docker run --rm "${image}" --version 2>/dev/null | tail -n1)"
[[ "${actual_dsh}" == "${expected_dsh}" ]] || fail "dsh --version: expected ${expected_dsh}, got ${actual_dsh}"
pass "dsh ${actual_dsh} (${variant} variant, base ${base_tag})"

image_label() { docker image inspect --format "{{ index .Config.Labels \"io.github.louisremi.deepseek-harness-augmented.$1\" }}" "${image}"; }
label="$(image_label variant)"
[[ "${label}" == "${variant}" ]] || fail "image variant label is '${label}', expected ${variant}"
[[ "$(image_label base)" == "${base_ref}" ]] || fail "image base label is '$(image_label base)', expected ${base_ref}"
if [[ "${variant}" == superagent ]]; then
  [[ "$(image_label superagent.revision)" == "$(arg SUPERAGENT_REVISION)" && "$(image_label superagent.sha256)" == "$(arg SUPERAGENT_SHA256)" ]] \
    || fail "superagent labels name fork $(image_label superagent.revision), expected the pinned $(arg SUPERAGENT_REVISION)"
else
  [[ -z "$(image_label superagent.revision)" ]] || fail "the ${variant} variant carries superagent labels"
fi
# Read upstream's Config.Cmd from the local daemon or directly from the
# registry OCI config (~5 KB), avoiding a multi-GB `docker pull` on every leg.
remote_image_cmd() {  # remote_image_cmd <ref> <arch>
  local ref="$1" arch="$2" repo digest token manifest platform_digest cfg_digest cmd
  if cmd="$(docker image inspect --format '{{ json .Config.Cmd }}' "${ref}" 2>/dev/null)" && [[ -n "${cmd}" ]]; then
    printf '%s\n' "${cmd}"; return 0
  fi
  if [[ "${ref}" == docker.io/*@sha256:* ]]; then
    repo="${ref#docker.io/}"; repo="${repo%%:*}"
    digest="${ref##*@}"
    token="$(curl --silent --fail --max-time 15 \
      "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull" \
      | jq -r '.token // empty' 2>/dev/null || true)"
    if [[ -n "${token}" ]]; then
      manifest="$(curl --silent --fail --max-time 15 \
        --header "Authorization: Bearer ${token}" \
        --header 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
        "https://registry-1.docker.io/v2/${repo}/manifests/${digest}" 2>/dev/null || true)"
      platform_digest="$(jq -r --arg a "${arch}" \
        'if .manifests then (.manifests[] | select(.platform.os == "linux" and .platform.architecture == $a) | .digest) else empty end' \
        <<<"${manifest}" | head -n1)"
      if [[ -n "${platform_digest}" ]]; then
        manifest="$(curl --silent --fail --max-time 15 \
          --header "Authorization: Bearer ${token}" \
          --header 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
          "https://registry-1.docker.io/v2/${repo}/manifests/${platform_digest}" 2>/dev/null || true)"
      fi
      cfg_digest="$(jq -r '.config.digest // empty' <<<"${manifest}")"
      if [[ -n "${cfg_digest}" ]] && cmd="$(curl --silent --fail --location --max-time 15 \
          --header "Authorization: Bearer ${token}" \
          "https://registry-1.docker.io/v2/${repo}/blobs/${cfg_digest}" \
          | jq -c '.config.Cmd' 2>/dev/null)" && [[ -n "${cmd}" && "${cmd}" != null ]]; then
        printf '%s\n' "${cmd}"; return 0
      fi
    fi
  fi
  docker pull --quiet "${ref}" >/dev/null
  docker image inspect --format '{{ json .Config.Cmd }}' "${ref}"
}
image_arch="$(docker image inspect --format '{{ .Architecture }}' "${image}")"
want_cmd="$(remote_image_cmd "${base_ref}" "${image_arch}")"
got_cmd="$(docker image inspect --format '{{ json .Config.Cmd }}' "${image}")"
[[ "${got_cmd}" == "${want_cmd}" ]] || fail "CMD ${got_cmd} differs from upstream's ${want_cmd} (update the Dockerfile CMD)"
mapfile -t base_cmd < <(jq -r '.[]' <<<"${got_cmd}")
base_patches=()
for (( i = 0; i < ${#base_cmd[@]}; i++ )); do
  if [[ "${base_cmd[i]}" == --patch && $((i + 1)) -lt ${#base_cmd[@]} ]]; then
    base_patches+=(--patch "${base_cmd[i+1]}")
    i=$((i + 1))
  fi
done
pass "variant label and CMD match upstream (${got_cmd})"

run 'test "$(command -v pnpm)" = /usr/local/bin/pnpm' || fail "upstream pnpm no longer first on PATH"
run 'test "$(command -v python3)" = /usr/bin/python3 && test "$(command -v node)" = /usr/local/bin/node && test "$(command -v dsh)" = /usr/local/bin/dsh' \
  || fail "upstream dsh/node/python3 no longer first on PATH"
pass "upstream binaries keep PATH precedence"

# --- 2. variant-specific base features --------------------------------------
case "${base_variant}" in
  bwrap)
    run '
      test -x /usr/bin/bwrap
      test ! -u /usr/bin/bwrap
      bwrap --ro-bind / / --dev /dev --unshare-pid --proc /proc --die-with-parent -- true
      if bwrap --ro-bind / / --dev /dev --unshare-pid --proc /proc --die-with-parent -- touch /bwrap-escape 2>/dev/null; then
        echo "bwrap did not make / read-only" >&2; exit 1
      fi
      bwrap --ro-bind / / --dev /dev --unshare-pid --proc /proc --die-with-parent \
        --tmpfs /tmp --bind /workspace /workspace -- touch /workspace/bwrap-ok
      test -f /workspace/bwrap-ok
    ' || fail "bubblewrap cannot create the dsh-sandbox-local profile under production hardening"
    pass "bubblewrap (from upstream): read-only and workspace-write profiles work unprivileged"
    if [[ "${variant}" == superagent ]]; then
      run '
        test "${DSH_DESKTOP_ENABLED:-}" = 0
        test "${CHROMIUM_FLAVOR:-}" = none
        for v in CHROME_BIN CHROME_PATH BROWSER PUPPETEER_EXECUTABLE_PATH DISPLAY; do
          if [ -n "$(printenv "$v")" ]; then echo "browser env pointer still set: $v" >&2; exit 1; fi
        done
        for b in chromium chromium-docker chrome google-chrome google-chrome-stable Xvfb x11vnc websockify openbox; do
          if command -v "$b" >/dev/null; then echo "unexpected browser/desktop binary: $b" >&2; exit 1; fi
        done
        test ! -e /usr/share/novnc
      ' || fail "superagent image still contains Chromium/desktop binaries or env pointers"
      pass "superagent: Chromium, chromium-docker and Xvfb/noVNC removed; DSH_DESKTOP_ENABLED=0, CHROMIUM_FLAVOR=none"
    else
      run 'test "${CHROMIUM_FLAVOR}" = debian && chromium-docker --version' >/dev/null || fail "Debian Chromium missing (bwrap variant)"
      pass "Debian Chromium flavor (bwrap variant)"
    fi
    ;;
  ungoogled)
    run 'test "${CHROMIUM_FLAVOR}" = ungoogled && test -x /opt/ungoogled-chromium/chrome && chromium-docker --version' >/dev/null \
      || fail "ungoogled-chromium flavor missing"
    pass "ungoogled-chromium flavor"
    ;;
  default)
    run 'test "${CHROMIUM_FLAVOR}" = debian && chromium-docker --version' >/dev/null || fail "Debian Chromium missing"
    pass "Debian Chromium flavor"
    ;;
esac

# --- 3. patch: SameSite=Lax compiled in -----------------------------------
run '
  f=/usr/local/lib/node_modules/@deepseek-ai/dsh/node_modules/@deepseek-ai/dsh-host-authentication-token/lib/index.js
  grep -q "HttpOnly; SameSite=Lax" "$f"
  ! grep -q "SameSite=Strict" "$f"
' || fail "session cookie is not SameSite=Lax in compiled output"
pass "SameSite=Lax present in dsh-host-authentication-token"
run '
  f=/usr/local/lib/node_modules/@deepseek-ai/dsh/node_modules/@deepseek-ai/dsh-client-connection/lib/index.js
  test "$(grep -c "deepseek-harness-augmented: cross-site page loads" "$f")" = 1
' || fail "cross-site page-load patch missing from dsh-client-connection"
pass "cross-site page-load patch present in dsh-client-connection"
run '
  f=/usr/local/lib/node_modules/@deepseek-ai/dsh/node_modules/@deepseek-ai/dsh-tool-jobs/lib/index.js
  test "$(grep -c "deepseek-harness-augmented: job_output wait visibility" "$f")" = 1
  node --input-type=module -e "await import(process.argv[1])" "$f"
' || fail "job_output wait-visibility patch missing or broken in dsh-tool-jobs"
pass "job_output wait-visibility patch present in dsh-tool-jobs"

# --- 4. tools ----------------------------------------------------------------
yq_v="$(arg YQ_VERSION)"; fzf_v="$(arg FZF_VERSION)"; atuin_v="$(arg ATUIN_VERSION)"; ocr_v="$(arg OCR_VERSION)"
run "
  export HOME=/tmp
  yq --version | grep -F '${yq_v}'
  test \"\$(fzf --version | awk '{print \$1}')\" = '${fzf_v}'
  atuin --version | grep -F '${atuin_v}'
  ocr --version | grep -F 'v${ocr_v}'
" >/dev/null || fail "release binaries"
pass "yq ${yq_v}, fzf ${fzf_v}, atuin ${atuin_v}, ocr ${ocr_v}"
# gh and glab come from upstream (README "Developer tools", *): only check that
# they still run, and that their config lives in the Harness home as upstream
# set it up (so `gh auth login` survives a restart on the read-only rootfs).
run '
  test "${GH_CONFIG_DIR}" = /home/node/.dsh/gh
  test "${GLAB_CONFIG_DIR}" = /home/node/.dsh/glab-cli
  # No Harness-home volume here (read-only rootfs): point both at scratch dirs.
  export HOME=/tmp GH_CONFIG_DIR="$(mktemp -d)" GLAB_CONFIG_DIR="$(mktemp -d)"
  gh --version | grep -q "^gh version "
  glab --version | grep -q "^glab "
' >/dev/null || fail "upstream gh/glab missing, broken, or their config dirs moved out of the Harness home"
pass "gh and glab from upstream (config in the Harness home)"

# OCR's delegation mode is the supported path: it selects the files and rules,
# the agent's own model does the review. Prove it works under the production
# hardening (read-only rootfs, noexec /tmp, writable workspace only) and that
# it writes no config to $HOME (it needs none).
run '
  set -e
  export HOME=/tmp
  rm -rf /workspace/ocr-smoke
  mkdir -p /workspace/ocr-smoke && cd /workspace/ocr-smoke
  git init -q
  git config user.email smoke@example.invalid
  git config user.name smoke
  printf "package main\n" > main.go
  git add main.go && git commit -qm init
  printf "package main\n\nvar _ = 1\n" > main.go
  ocr delegate preview --format json > /tmp/ocr-preview.json
  jq -e ".mode == \"workspace\" and .reviewable_count == 1 and .reviewable_files[0].path == \"main.go\"" /tmp/ocr-preview.json >/dev/null
  ocr delegate rule --format json main.go > /tmp/ocr-rules.json
  jq -e ".groups | length > 0" /tmp/ocr-rules.json >/dev/null
  test ! -e /tmp/.opencodereview
' >/dev/null || fail "ocr delegate mode"
pass "ocr delegate preview/rule work under the hardened runtime (read-only rootfs, noexec /tmp), no config writes"

# Every command the model-facing AGENTS.md promises must resolve.
mapfile -t promised < <(sed -n '/^<!-- commands:/,/^<!-- \/commands -->/p' "${root}/agents/AGENTS.md" \
  | grep -oE '`[^` ]+`' | tr -d '`' | sort -u)
(( ${#promised[@]} > 20 )) || fail "could not parse the command list of agents/AGENTS.md"
run "
  missing=''
  for c in ${promised[*]}; do command -v \"\$c\" >/dev/null || missing=\"\$missing \$c\"; done
  [ -z \"\$missing\" ] || { echo \"missing:\$missing\" >&2; exit 1; }
" || fail "agents/AGENTS.md lists commands the image does not have"
pass "all ${#promised[@]} commands listed in agents/AGENTS.md resolve"

run '
  export HOME=/tmp
  docker --version | grep -q "^Docker version "
  docker compose version | grep -qi "compose"
  docker buildx version | grep -qi "buildx"
  docker-compose version | grep -qi "compose"
  ! command -v dockerd >/dev/null
' >/dev/null || fail "docker CLI/plugins missing or dockerd unexpectedly bundled"
pass "docker CLI + compose/buildx plugins work under hardening, no dockerd bundled"

run '
  for c in claude gemini codex task-master cursor-agent cursor agent opencode junie; do
    if command -v "$c" >/dev/null; then echo "AI CLI present: $c" >&2; exit 1; fi
  done
' || fail "an AI CLI is bundled"
pass "no AI CLIs bundled"

run '
  export HOME=/tmp
  cd /opt/devtools/npm
  node -e "
    const pkg = require(\"./package.json\");
    for (const [name, want] of Object.entries(pkg.dependencies)) {
      const got = require(\"./node_modules/\" + name + \"/package.json\").version;
      if (got !== want) { console.error(name + \": \" + got + \" != \" + want); process.exit(1); }
    }"
  for b in tsc tsx vite esbuild eslint prettier nodemon concurrently playwright serve; do "$b" --version; done
  command -v dotenv
' >/dev/null || fail "npm CLIs"
pass "npm CLIs at locked versions"

docker run --rm "${hardening[@]}" --entrypoint python "${image}" -c '
import importlib, subprocess, sys
from importlib.metadata import version
assert sys.prefix == "/opt/devtools/venv", sys.prefix
subprocess.run([sys.executable, "-m", "pip", "check", "--disable-pip-version-check"], check=True)
mods = {"beautifulsoup4": "bs4", "pillow": "PIL", "pyyaml": "yaml", "python-docx": "docx",
        "python-dotenv": "dotenv", "pytest-asyncio": "pytest_asyncio",
        "tree-sitter": "tree_sitter", "tree-sitter-language-pack": "tree_sitter_language_pack"}
for line in open("/opt/devtools/python/requirements.txt"):
    r = line.split("#")[0].strip()
    if not r:
        continue
    name, want = r.split("==")
    got = version(name)
    if got != want:
        sys.exit(f"{name}: {got} != {want}")
    importlib.import_module(mods.get(name, name.replace("-", "_")))
' || fail "python venv"
pass "python (= venv): pip check clean, all libraries import at pinned versions"

run 'test -s /opt/devtools/MANIFEST.txt && grep -qx "variant='"${variant}"'" /opt/devtools/MANIFEST.txt' || fail "MANIFEST.txt"
if [[ "${variant}" == superagent ]]; then
  run 'grep -qx "chromium-flavor=none" /opt/devtools/MANIFEST.txt' || fail "MANIFEST.txt does not record chromium-flavor=none for superagent"
fi
pass "MANIFEST.txt present"

# --- 5. model-facing instructions -------------------------------------------
run 'test "${DSH_AGENTS_HOME}" = /opt/deepseek-harness-augmented/agents && test -s "${DSH_AGENTS_HOME}/AGENTS.md" && ! test -w "${DSH_AGENTS_HOME}/AGENTS.md"' \
  || fail "DSH_AGENTS_HOME/AGENTS.md missing or writable"
# Rendered by the image's own node from the repository's script and source (the
# host needs no node).
render_expected() {  # render_expected <mode> <dst>
  docker run --rm --entrypoint node \
    --volume "${root}/scripts/augmented-render-agents.mjs:/render.mjs:ro" \
    --volume "${root}/agents/AGENTS.md:/src.md:ro" \
    "${image}" /render.mjs /src.md /dev/stdout "--$1" > "$2"
}
expected_agents_desktop="$(make_tmp dsh-augmented-smoke-agents-desktop)"
expected_agents_headless="$(make_tmp dsh-augmented-smoke-agents-headless)"
expected_agents_nobrowser="$(make_tmp dsh-augmented-smoke-agents-nobrowser)"
if [[ "${variant}" == superagent ]]; then
  render_expected nobrowser "${expected_agents_nobrowser}" || fail "could not render expected no-browser AGENTS.md"
else
  render_expected desktop "${expected_agents_desktop}" || fail "could not render expected desktop AGENTS.md"
  render_expected headless "${expected_agents_headless}" || fail "could not render expected headless AGENTS.md"
fi
if [[ "${variant}" == superagent ]]; then
  cmp -s <(docker run --rm --entrypoint cat "${image}" /opt/deepseek-harness-augmented/agents/AGENTS.md) "${expected_agents_nobrowser}" \
    || fail "superagent baked AGENTS.md differs from rendered no-browser agents/AGENTS.md"
  run '! test -e /opt/deepseek-harness-augmented/agents-headless' \
    || fail "superagent image should not carry a redundant agents-headless directory"
  run '
    f=/opt/deepseek-harness-augmented/agents-friction/AGENTS.md
    test -s "$f"
    test "$(stat -c "%U:%G %a" "$f")" = "root:root 644"
    ! test -w "$f"
    grep -qF "agents-friction/AGENTS.md" /opt/devtools/MANIFEST.txt
  ' || fail "superagent agents-friction/AGENTS.md missing, writable, or absent from MANIFEST.txt"
  cmp -s <(docker run --rm --entrypoint cat "${image}" /opt/deepseek-harness-augmented/agents-friction/AGENTS.md) \
         <(cat "${expected_agents_nobrowser}"; printf '\n'; cat "${root}/superagent/friction-log.md") \
    || fail "baked agents-friction/AGENTS.md differs from rendered no-browser agents/AGENTS.md + superagent/friction-log.md"
  pass "agents/AGENTS.md baked no-browser at \$DSH_AGENTS_HOME (no Chromium/noVNC text), read-only; superagent agents-friction/AGENTS.md baked"
else
  cmp -s <(docker run --rm --entrypoint cat "${image}" /opt/deepseek-harness-augmented/agents/AGENTS.md) "${expected_agents_desktop}" \
    || fail "baked AGENTS.md differs from rendered desktop agents/AGENTS.md"
  run '
    f=/opt/deepseek-harness-augmented/agents-headless/AGENTS.md
    test -s "$f"
    if test -w "$f"; then exit 1; fi
  ' \
    || fail "agents-headless/AGENTS.md missing or writable"
  cmp -s <(docker run --rm --entrypoint cat "${image}" /opt/deepseek-harness-augmented/agents-headless/AGENTS.md) "${expected_agents_headless}" \
    || fail "baked agents-headless/AGENTS.md differs from rendered headless agents/AGENTS.md"
  run 'test ! -e /opt/deepseek-harness-augmented/agents-friction && test ! -e /tmp/friction-log' \
    || fail "${variant} must not contain agents-friction or a stray /tmp/friction-log"
  friction_warn_c="dsh-augmented-smoke-friction-warn-${suffix}"; containers+=("${friction_warn_c}")
  docker run --name "${friction_warn_c}" "${hardening[@]}" --shm-size 1g \
    --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
    --env DSH_AUGMENTED_SEED=0 --env DSH_SUPERAGENT_FRICTION_LOGS=on \
    "${image}" true >/dev/null 2>&1 || true
  logged "${friction_warn_c}" -qF 'augmented: warning: DSH_SUPERAGENT_FRICTION_LOGS is only supported in the superagent variant; ignoring' \
    || { logs "${friction_warn_c}" >&2; fail "${variant}: no warning when DSH_SUPERAGENT_FRICTION_LOGS=on is set"; }
  pass "agents/AGENTS.md baked (desktop + headless copies), read-only; no agents-friction (warns and ignores DSH_SUPERAGENT_FRICTION_LOGS)"
fi

# --- 6. per-project TMPDIR via BASH_ENV ---------------------------------------
# dsh runs every tool call as `bash -c` (inside bwrap on the bwrap variant,
# with a fresh /tmp each time); BASH_ENV must point TMPDIR at <project>/.tmp.
bash_env=/opt/deepseek-harness-augmented/augmented-bash-env
run "
  test \"\${BASH_ENV}\" = ${bash_env}
  test \"\$(stat -c '%U:%G %a' ${bash_env})\" = 'root:root 644'
  ! test -w ${bash_env}
" || fail "BASH_ENV is not ${bash_env} (root-owned, 0644, read-only)"
# Build steps must not have sourced a base BASH_ENV (upstream's bwrap base sets
# one): the image's own /workspace stays without a baked-in .tmp.
docker run --rm --entrypoint sh "${image}" -c '! test -e /workspace/.tmp' \
  || fail "the image contains /workspace/.tmp (a BASH_ENV was sourced during the build)"
scratch="dsh-augmented-smoke-tmpdir-${suffix}"
containers+=("${scratch}")
docker run --detach --name "${scratch}" "${hardening[@]}" \
  --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=64m,uid=1000,gid=1000 \
  --entrypoint sleep "${image}" infinity >/dev/null
in_scratch() { docker exec --workdir "$1" "${scratch}" "${@:2}"; }   # as the image's runtime user
[[ "$(in_scratch / id -un)" == node ]] || fail "docker exec does not run as the runtime user node"
in_scratch / mkdir -p /workspace/smoke-proj/sub/dir
proj=/workspace/smoke-proj
got="$(in_scratch "${proj}" bash -c 'echo "$TMPDIR"')"
[[ "${got}" == "${proj}/.tmp" ]] || fail "TMPDIR in ${proj} is '${got}', expected ${proj}/.tmp"
got="$(in_scratch "${proj}/sub/dir" bash -c 'echo "$TMPDIR"')"
[[ "${got}" == "${proj}/.tmp" ]] || fail "TMPDIR in a subdirectory is '${got}', expected ${proj}/.tmp"
in_scratch "${proj}" bash -ec 'test -d "$TMPDIR"; test -w "$TMPDIR"; f="$(mktemp)"; test "${f%/*}" = "$TMPDIR"; echo kept > "$TMPDIR/persist"' \
  || fail "\$TMPDIR is not a writable directory (or mktemp ignores it)"
[[ "$(in_scratch "${proj}/sub" bash -c 'cat "$TMPDIR/persist"')" == kept ]] || fail "a file written to \$TMPDIR did not survive to the next docker exec"
got="$(in_scratch "${proj}" env TMPDIR=/tmp bash -c 'echo "$TMPDIR"')"
[[ "${got}" == /tmp ]] || fail "a pre-set writable TMPDIR was changed to '${got}'"
got="$(in_scratch /workspace env -u TMPDIR bash -c 'echo "[${TMPDIR-}]"')"
[[ "${got}" == "[]" ]] || fail "cwd /workspace (no project) set TMPDIR to '${got}'"
! in_scratch / test -e /workspace/.tmp || fail "/workspace/.tmp was created"
# The root is $HOME (upstream: /workspace), not a hard-coded path.
in_scratch / mkdir -p /workspace/alt-home/proj
got="$(in_scratch /workspace/alt-home/proj env -u TMPDIR HOME=/workspace/alt-home bash -c 'echo "$TMPDIR"')"
[[ "${got}" == /workspace/alt-home/proj/.tmp ]] || fail "with HOME=/workspace/alt-home, TMPDIR is '${got}', expected /workspace/alt-home/proj/.tmp"
got="$(in_scratch "${proj}" env -u TMPDIR -u HOME bash -c 'echo "[${TMPDIR-}]"')"
[[ "${got}" == "[]" ]] || fail "with HOME unset, TMPDIR is '${got}', expected unset"
for wd in "${proj}" "${proj}/sub/dir" /workspace / /tmp; do
  for env_args in "-u TMPDIR" "TMPDIR=/tmp" "TMPDIR=/nonexistent"; do
    # shellcheck disable=SC2086  # env_args is deliberately split
    out="$(in_scratch "${wd}" env ${env_args} bash -euo pipefail -c ':' 2>&1)" || fail "BASH_ENV script fails under set -euo pipefail (cwd ${wd}, ${env_args})"
    [[ -z "${out}" ]] || fail "BASH_ENV script printed output (cwd ${wd}, ${env_args}): ${out}"
    # Under -x only the command itself may be traced, not the script.
    # shellcheck disable=SC2086
    out="$(in_scratch "${wd}" env ${env_args} bash -x -c ':' 2>&1)" || fail "BASH_ENV script fails under bash -x (cwd ${wd}, ${env_args})"
    [[ "${out}" == "+ :" ]] || fail "BASH_ENV script is traced under bash -x (cwd ${wd}, ${env_args}): ${out}"
  done
done
pass "BASH_ENV: TMPDIR=<project>/.tmp under \$HOME (also from subdirectories, and for another HOME), persists across calls, pre-set TMPDIR kept, silent (also under -x)"

# The writability probe never opens an existing file: a named pipe left in
# .tmp (here under the old marker name) must neither block nor disable bash
# startup. Probe files are removed again, and concurrent first calls racing to
# create .tmp all get TMPDIR. The race driver is sh, not bash: a bash driver
# would source BASH_ENV itself and create .tmp before the 20 calls start.
in_scratch / sh -c "rm -rf ${proj}/.tmp/.dsh-tmpdir && mkfifo ${proj}/.tmp/.dsh-tmpdir"
got="$(in_scratch "${proj}" env -u TMPDIR timeout 10 bash -c 'echo "$TMPDIR"')" \
  || fail "bash did not start with a named pipe in \$TMPDIR (BASH_ENV probe blocked?)"
[[ "${got}" == "${proj}/.tmp" ]] || fail "with a named pipe in .tmp, TMPDIR is '${got}', expected ${proj}/.tmp"
[[ "$(in_scratch / sh -c "ls -A ${proj}/.tmp | grep -c '^\.dsh-probe\.'")" == 0 ]] || fail "BASH_ENV probe files were left in ${proj}/.tmp"
in_scratch / mkdir -p /workspace/race-proj
got="$(in_scratch /workspace/race-proj env -u TMPDIR sh -c 'test ! -e .tmp; for i in $(seq 20); do bash -c "echo \${TMPDIR:-UNSET}" & done; wait' | sort | uniq -c | awk '{ print $1, $2 }')"
[[ "${got}" == "20 /workspace/race-proj/.tmp" ]] || fail "concurrent first calls did not all get TMPDIR: ${got}"
pass "BASH_ENV probe: a named pipe in .tmp does not block startup, no probe files left, concurrent first calls all get TMPDIR"

# .tmp ignores itself, so git and dsh's change snapshots (git add --all into
# the small /tmp) skip it without editing the project's .gitignore. An
# existing .gitignore there (edited file, symlink, even a dangling one) is
# never replaced or followed, and the concurrent first calls left one, not a
# probe file.
gi_proj=/workspace/gitignore-proj
in_scratch / sh -c "mkdir -p ${gi_proj} && cd ${gi_proj} && git init -q && echo a > a && git add a"
in_scratch "${gi_proj}" env -u TMPDIR bash -c 'head -c 4096 /dev/urandom > "$TMPDIR/scratch.bin"' \
  || fail "could not write to \$TMPDIR in ${gi_proj}"
[[ "$(in_scratch "${gi_proj}" sh -c 'tail -n 1 .tmp/.gitignore')" == '*' ]] || fail "${gi_proj}/.tmp/.gitignore was not created with '*'"
[[ "$(in_scratch "${gi_proj}" git status --porcelain --untracked-files=all)" == "A  a" ]] \
  || fail "git sees files in .tmp: $(in_scratch "${gi_proj}" git status --porcelain --untracked-files=all)"
[[ "$(in_scratch / sh -c 'tail -n 1 /workspace/race-proj/.tmp/.gitignore')" == '*' ]] || fail "concurrent first calls left no .tmp/.gitignore"
in_scratch / sh -c "echo custom > ${gi_proj}/.tmp/.gitignore"
in_scratch "${gi_proj}" env -u TMPDIR bash -c ':'
[[ "$(in_scratch / cat "${gi_proj}/.tmp/.gitignore")" == custom ]] || fail "an existing .tmp/.gitignore was rewritten"
in_scratch / sh -c "rm ${gi_proj}/.tmp/.gitignore && ln -s ${gi_proj}/redirected ${gi_proj}/.tmp/.gitignore"
in_scratch "${gi_proj}" env -u TMPDIR bash -c ':'
in_scratch / sh -c "test -L ${gi_proj}/.tmp/.gitignore && test ! -e ${gi_proj}/redirected" \
  || fail "a dangling .tmp/.gitignore symlink was replaced or followed"
[[ "$(in_scratch / sh -c "ls -A ${gi_proj}/.tmp | grep -c '^\.dsh-probe\.'")" == 0 ]] || fail "BASH_ENV probe files were left in ${gi_proj}/.tmp"
pass "BASH_ENV: .tmp ignores itself (.gitignore '*', git status clean), an existing .gitignore or symlink there is kept and not followed"

# A symlinked .tmp (e.g. committed in an untrusted repository) must never be
# followed as TMPDIR or given a .gitignore. Also verify walking past a read-only
# parent directory to find the writable project directory below it.
sym_proj=/workspace/symlink-tmp-proj
sym_target=/workspace/symlink-tmp-target
in_scratch / sh -c "mkdir -p ${sym_proj} ${sym_target} && ln -s ${sym_target} ${sym_proj}/.tmp"
got="$(in_scratch "${sym_proj}" env -u TMPDIR bash -c 'echo "[${TMPDIR-}]"')"
[[ "${got}" == "[]" ]] || fail "a symlinked .tmp was followed as TMPDIR: '${got}'"
in_scratch / sh -c "test ! -e ${sym_target}/.gitignore" || fail "BASH_ENV wrote .gitignore through a symlinked .tmp"
in_scratch / sh -c "mkdir -p /workspace/ro-parent/child && chmod 0555 /workspace/ro-parent"
got="$(in_scratch /workspace/ro-parent/child env -u TMPDIR bash -c 'echo "$TMPDIR"')"
[[ "${got}" == /workspace/ro-parent/child/.tmp ]] || fail "read-only parent walk gave '${got}', expected /workspace/ro-parent/child/.tmp"
in_scratch / sh -c "chmod 0755 /workspace/ro-parent"
pass "BASH_ENV: symlinked .tmp is refused (not followed), read-only parent directory is skipped"

# Superagent Tickets each get a git worktree (.git as a file) under a ticket
# root: this image's seeded /workspace/.superagent-tickets, the plugin's default
# ${DSH_HOME}/state/superagent/work (outside HOME=/workspace), or
# DSH_SUPERAGENT_TICKET_ROOT. Each Ticket must get its own self-ignoring .tmp,
# so git status and `ocr delegate preview` skip scratch files, while the root
# (and, for the plugin's default, state/superagent) never gets one. Under HOME,
# the plain walk would stop at the writable root and share <root>/.tmp.
sa_origin=/workspace/sa-origin
in_scratch / sh -c "
  set -e
  mkdir -p ${sa_origin}
  cd ${sa_origin}
  git init -q
  git config user.email smoke@example.invalid
  git config user.name smoke
  printf 'package main\n' > main.go
  git add main.go && git commit -qm init
" || fail "could not prepare the origin repository for the Superagent BASH_ENV smoke test"
sa_n=0
check_ticket_root() {   # <ticket root> [VAR=value...]: run from a fresh Ticket worktree under it
  local ticket_root="$1" ticket got; shift
  sa_n=$((sa_n + 1))
  ticket="${ticket_root}/ticket-${sa_n}"
  in_scratch "${sa_origin}" sh -c "
    set -e
    git worktree add -q -b agent/ticket-${sa_n} ${ticket}
    mkdir -p ${ticket}/sub
    printf 'package main\n\nvar _ = 1\n' > ${ticket}/main.go
  " || fail "could not prepare a Superagent git worktree under ${ticket_root}"
  got="$(in_scratch "${ticket}" env -u TMPDIR "$@" bash -c 'echo "$TMPDIR"')"
  [[ "${got}" == "${ticket}/.tmp" ]] || fail "TMPDIR in a Ticket worktree under ${ticket_root} is '${got}', expected ${ticket}/.tmp"
  got="$(in_scratch "${ticket}/sub" env -u TMPDIR "$@" bash -c 'echo "$TMPDIR"')"
  [[ "${got}" == "${ticket}/.tmp" ]] || fail "TMPDIR in a Ticket worktree subdirectory under ${ticket_root} is '${got}', expected ${ticket}/.tmp"
  in_scratch "${ticket}" env -u TMPDIR "$@" bash -ec 'printf "{}\n" > "$TMPDIR/package.json"' \
    || fail "could not write to \$TMPDIR in a Ticket worktree under ${ticket_root}"
  [[ "$(in_scratch "${ticket}" sh -c 'tail -n 1 .tmp/.gitignore')" == '*' ]] \
    || fail "${ticket}/.tmp/.gitignore was not created with '*'"
  [[ "$(in_scratch "${ticket}" git status --porcelain --untracked-files=all)" == " M main.go" ]] \
    || fail "git sees scratch files in ${ticket}/.tmp: $(in_scratch "${ticket}" git status --porcelain --untracked-files=all)"
  in_scratch "${ticket}" env -u TMPDIR "$@" bash -ec '
    ocr delegate preview --format json | jq -e ".mode == \"workspace\" and .reviewable_count == 1 and .reviewable_files[0].path == \"main.go\"" >/dev/null
  ' || fail "ocr delegate preview picked up scratch files from ${ticket}/.tmp"
  got="$(in_scratch "${ticket_root}" env -u TMPDIR "$@" bash -c 'echo "[${TMPDIR-}]"')"
  [[ "${got}" == "[]" ]] || fail "cwd ${ticket_root} set TMPDIR to '${got}', expected unset"
  ! in_scratch / test -e "${ticket_root}/.tmp" || fail "${ticket_root}/.tmp was created"
}
in_scratch / mkdir -p /workspace/.superagent-tickets /home/node/.dsh/state/superagent/work /workspace/custom-tickets
check_ticket_root /workspace/.superagent-tickets
check_ticket_root /home/node/.dsh/state/superagent/work
got="$(in_scratch /home/node/.dsh/state/superagent env -u TMPDIR bash -c 'echo "[${TMPDIR-}]"')"
[[ "${got}" == "[]" ]] || fail "cwd /home/node/.dsh/state/superagent set TMPDIR to '${got}', expected unset"
check_ticket_root /workspace/custom-tickets DSH_SUPERAGENT_TICKET_ROOT=/workspace/custom-tickets
# Symlinked .tmp inside a Ticket directory is refused too; and a relocated
# DSH_HOME under $HOME still resolves to <ticket>/.tmp (not DSH_HOME/.tmp).
sa_sym=/workspace/.superagent-tickets/ticket-sym
sa_sym_target=/workspace/sa-sym-target
in_scratch / sh -c "mkdir -p ${sa_sym} ${sa_sym_target} && ln -s ${sa_sym_target} ${sa_sym}/.tmp"
got="$(in_scratch "${sa_sym}" env -u TMPDIR bash -c 'echo "[${TMPDIR-}]"')"
[[ "${got}" == "[]" ]] || fail "a symlinked .tmp in a Ticket directory was followed: '${got}'"
in_scratch / sh -c "test ! -e ${sa_sym_target}/.gitignore" || fail "BASH_ENV wrote .gitignore through a symlinked Ticket .tmp"
sa_reloc_dsh=/workspace/relocated-dsh
sa_reloc_ticket="${sa_reloc_dsh}/state/superagent/work/ticket-reloc"
in_scratch / mkdir -p "${sa_reloc_ticket}/sub"
got="$(in_scratch "${sa_reloc_ticket}/sub" env -u TMPDIR DSH_HOME="${sa_reloc_dsh}" bash -c 'echo "$TMPDIR"')"
[[ "${got}" == "${sa_reloc_ticket}/.tmp" ]] || fail "with relocated DSH_HOME under \$HOME, TMPDIR is '${got}', expected ${sa_reloc_ticket}/.tmp"
! in_scratch / test -e "${sa_reloc_dsh}/.tmp" || fail "relocated DSH_HOME under \$HOME got ${sa_reloc_dsh}/.tmp instead of ticket .tmp"
pass "BASH_ENV: a Ticket worktree under /workspace/.superagent-tickets, \$DSH_HOME/state/superagent/work or DSH_SUPERAGENT_TICKET_ROOT gets its own self-ignoring .tmp (git status and ocr delegate preview clean, roots untouched, symlink refused, relocated DSH_HOME works)"

# docs/install.md's recipe for users with their own BASH_ENV ("source ours from it",
# "make your file safe under set -u"), exercised as written: an own file that
# reads an unset variable with ${VAR:-} and then sources ours must still give
# TMPDIR=<project>/.tmp under `bash -euo pipefail`, with that variable unset.
# The bare-expansion control proves the check can tell the two apart.
own_env="/workspace/own-bash-env"
in_scratch / sh -c "cat > ${own_env}-safe <<'EOF'
case \":\${SMOKE_OWN_UNSET:-}:\" in *:/opt/own/lib:*) ;; *) SMOKE_OWN_UNSET=/opt/own/lib\${SMOKE_OWN_UNSET:+:\$SMOKE_OWN_UNSET} ;; esac
export SMOKE_OWN_UNSET
. ${bash_env}
EOF
sed 's/\${SMOKE_OWN_UNSET:-}/\$SMOKE_OWN_UNSET/' ${own_env}-safe > ${own_env}-bare"
for own in safe bare; do
  got="$(in_scratch "${proj}" env -u TMPDIR -u SMOKE_OWN_UNSET BASH_ENV="${own_env}-${own}" \
    bash -euo pipefail -c 'echo "${TMPDIR:-}"' 2>/dev/null)" || true
  case "${own}" in
    safe) [[ "${got}" == "${proj}/.tmp" ]] || fail "own BASH_ENV sourcing ${bash_env}: TMPDIR is '${got}' under bash -euo pipefail, expected ${proj}/.tmp" ;;
    bare) [[ "${got}" != "${proj}/.tmp" ]] || fail "the bare-expansion control got TMPDIR, so the set -u check above proves nothing" ;;
  esac
done
pass "own BASH_ENV that sources ours: TMPDIR=<project>/.tmp under bash -euo pipefail with an unset variable in play (docs/install.md recipe)"

if [[ "${base_variant}" == bwrap ]]; then
  # The cage dsh-sandbox-local builds in workspace-write mode: read-only /,
  # fresh /tmp, only the session workspace bound writable.
  cage() {
    docker exec --workdir / "${scratch}" env -u TMPDIR bwrap --ro-bind / / --dev /dev --unshare-pid --proc /proc --die-with-parent \
      --tmpfs /tmp --bind "${proj}" "${proj}" --chdir "$1" -- bash -c "$2"
  }
  got="$(cage "${proj}/sub" 'if touch /workspace/escape 2>/dev/null; then exit 9; fi; echo "$TMPDIR"; echo caged > "$TMPDIR/caged"; touch /tmp/gone')"
  [[ "${got}" == "${proj}/.tmp" ]] || fail "inside a bwrap cage TMPDIR is '${got}', expected ${proj}/.tmp"
  [[ "$(cage "${proj}" 'cat "$TMPDIR/caged"; test ! -e /tmp/gone && echo fresh-tmp')" == $'caged\nfresh-tmp' ]] \
    || fail "a file written to \$TMPDIR in one bwrap cage is not visible in the next"
  pass "bwrap cage: TMPDIR=<project>/.tmp is writable and survives the next cage (its /tmp does not)"

  # OCR delegate mode inside the agent's cage: read-only / (HOME=/workspace is
  # therefore read-only), a fresh /tmp, only the project writable. It writes
  # no config and needs no key, so it works exactly as an agent would run it.
  in_scratch / sh -c "mkdir -p ${proj}/ocr && cd ${proj}/ocr && git init -q \
    && git config user.email smoke@example.invalid && git config user.name smoke \
    && printf 'package main\n' > main.go && git add main.go && git commit -qm init \
    && printf 'package main\n\nvar _ = 1\n' > main.go"
  got="$(cage "${proj}/ocr" '
    set -e
    ocr delegate preview --format json | jq -e ".mode == \"workspace\" and .reviewable_count == 1" >/dev/null
    ocr delegate rule --format json main.go | jq -e ".groups | length > 0" >/dev/null
    test ! -e /workspace/.opencodereview
    echo delegate-ok
  ')" || fail "ocr delegate mode failed inside the bwrap cage"
  [[ "${got}" == delegate-ok ]] || fail "ocr delegate mode in the bwrap cage printed '${got}'"
  pass "ocr delegate mode works in the bwrap cage (read-only HOME/root, fresh /tmp, no config writes)"
fi

# --- 7. seed profile ----------------------------------------------------------
run 'test -z "$(ls -A "${DSH_HOME}")"' || fail "the image's own \$DSH_HOME is not empty (the profile must live in the seed)"
seed_manifest="$(docker run --rm --entrypoint cat "${image}" /opt/deepseek-harness-augmented/seed/profiles/web/package.json)"
while read -r name; do
  want="$(plugin_version "${name}")"
  [[ "$(jq -r --arg n "${name}" '.dependencies[$n]' <<<"${seed_manifest}")" == "${want}" ]] || fail "seed profile does not pin ${name}@${want}"
  selected="$(jq --arg n "${name}" '.dsh.profile.bundles | index($n) != null' <<<"${seed_manifest}")"
  if plugin_enabled "${name}"; then [[ "${selected}" == true ]] || fail "${name} should be enabled in the seed profile"
  else [[ "${selected}" == false ]] || fail "${name} should be disabled in the seed profile"; fi
done < <(plugin_names)
[[ "$(jq '.dependencies["@louisremi/dsh-always-on"] // empty' <<<"${seed_manifest}")" == "" ]] \
  || fail "seed profile has its own @louisremi/dsh-always-on (the image must run upstream's bundled copy only)"
superagent_dir="$(arg SUPERAGENT_PLUGIN_DIR)"; superagent_defaults_dir="$(arg SUPERAGENT_DEFAULTS_DIR)"
superagent_selected="$(jq '.dsh.profile.bundles | index("dsh-superagent") != null' <<<"${seed_manifest}")"
if [[ "${variant}" == superagent ]]; then
  [[ "$(jq -r '.dependencies["dsh-superagent"] // empty' <<<"${seed_manifest}")" == "link:${superagent_dir}" && "${superagent_selected}" == true ]] \
    || fail "superagent seed profile does not enable dsh-superagent linked from ${superagent_dir}"
  superagent_rev="$(arg SUPERAGENT_REVISION)"
  run "grep -qx 'revision=${superagent_rev}' '${superagent_defaults_dir}/source.txt'" \
    || fail "the image's dsh-superagent is not the pinned fork commit ${superagent_rev}"
  run 'git lfs version' >/dev/null || fail "git-lfs missing (the plugin's worker git configuration requires its filters)"
  run "! test -w '${superagent_dir}/package.json' && ! test -w '${superagent_defaults_dir}/orchestrator.sqlite'" \
    || fail "the superagent plugin or its defaults are writable by the runtime user"
  pass "dsh-superagent (fork ${superagent_rev:0:7}) enabled in the seed profile, git-lfs present, read-only in /opt"
else
  [[ "${superagent_selected}" == false ]] || fail "the ${variant} seed profile enables dsh-superagent"
  run "! test -e '${superagent_dir}' && ! test -e '${superagent_defaults_dir}'" \
    || fail "the ${variant} variant contains dsh-superagent"
  pass "no dsh-superagent in the ${variant} variant"
fi
pass "seed web profile: $(plugin_names | while read -r n; do printf '%s@%s(%s) ' "${n}" "$(plugin_version "${n}")" "$(plugin_enabled "${n}" && echo on || echo off)"; done)"

# --- 8. runtime: dsh web on a fresh named volume -----------------------------
start() {  # start <name> <docker run args...> [-- <extra dsh web args>]; prints the host port
  local name="$1"; shift
  local run_args=() dsh_args=()
  while (( $# )); do
    if [[ "$1" == -- ]]; then shift; dsh_args=("$@"); break; fi
    run_args+=("$1"); shift
  done
  containers+=("${name}")
  if (( ${#dsh_args[@]} )); then
    # Our ENTRYPOINT runs the image CMD; restate it from the image's own CMD to append dsh web arguments.
    docker run --detach --name "${name}" --publish 127.0.0.1::3080 "${hardening[@]}" --shm-size 1g "${run_args[@]}" "${image}" \
      "${base_cmd[@]}" "${dsh_args[@]}" >/dev/null
  else
    docker run --detach --name "${name}" --publish 127.0.0.1::3080 "${hardening[@]}" --shm-size 1g "${run_args[@]}" "${image}" >/dev/null
  fi
  docker port "${name}" 3080/tcp | awk -F: 'NR == 1 { print $NF }'
}
free_port() {  # a loopback port nothing listens on, in bash alone (no node or python on the host)
  local p
  for _ in $(seq 1 100); do
    p=$(( 20000 + RANDOM % 40000 ))
    (exec 3<>"/dev/tcp/127.0.0.1/${p}") 2>/dev/null || { printf '%s\n' "${p}"; return 0; }
  done
  fail "no free loopback port found"
}
wait_ready() {  # wait_ready <name> <port>; sets token
  local status started
  # Only this start's logs: after `docker restart` the previous token is still
  # in them, and dsh can answer 401 before it prints the new one.
  started="$(docker container inspect --format '{{.State.StartedAt}}' "$1")"
  for _ in $(seq 1 90); do
    status="$(curl --silent --max-time 15 --output /dev/null --write-out '%{http_code}' "http://127.0.0.1:$2/" || true)"
    token="$(docker logs --since "${started}" "$1" 2>&1 | sed -n 's#^dsh web: http://127\.0\.0\.1:[0-9][0-9]*/?token=\([^ ]*\).*#\1#p' | tail -n1)"
    [[ "${status}" == 401 && -n "${token}" ]] && return 0
    [[ "$(docker container inspect --format '{{.State.Running}}' "$1" 2>/dev/null || true)" == true ]] || { docker logs "$1" >&2 || true; fail "container $1 exited"; }
    sleep 1
  done
  docker logs "$1" >&2
  fail "dsh web ($1) did not become ready within 90s"
}
in_container() { docker exec "$1" sh -ec "$2"; }
superagent_ready() {  # superagent_ready <name> <port>: dsh-superagent registered /orchestrator
  # dsh answers an unregistered path 404 before authentication and a
  # registered one 401, so a signed-out 404 means the plugin is not serving
  # (yet: it registers after dsh web answers, hence up to 30 s).
  local code i
  if logged "$1" -q 'did not activate'; then docker logs "$1" >&2; fail "superagent ($1): an entry did not activate"; fi
  for i in $(seq 1 30); do
    code="$(curl --silent --max-time 15 --output /dev/null --write-out '%{http_code}' --header 'x-orchestrator-request: 1' "http://127.0.0.1:$2/orchestrator/api/state")"
    [[ "${code}" == 404 ]] || break
    sleep 1
  done
  [[ "${code}" != 404 ]] || { docker logs "$1" >&2; fail "superagent ($1): /orchestrator is not registered (404 after ${i} s): the plugin did not activate"; }
  code="$(curl --silent --max-time 15 --output /dev/null --write-out '%{http_code}' "http://127.0.0.1:$2/augmented-smoke-unregistered")"
  [[ "${code}" == 404 ]] || fail "superagent ($1): an unregistered path answered ${code}, not 404; the activation check proves nothing"
}

volume="dsh-augmented-smoke-home-${suffix}"; volumes+=("${volume}")
docker volume create "${volume}" >/dev/null
main="dsh-augmented-smoke-${suffix}"
port="$(start "${main}" --volume "${volume}:/home/node/.dsh")"
wait_ready "${main}" "${port}"

curl --silent --max-time 15 --output /dev/null --dump-header "${headers}" --cookie-jar "${cookie_jar}" "http://127.0.0.1:${port}/?token=${token}"
set_cookie="$(grep -i '^set-cookie:' "${headers}" | sed -E 's/=[^;]*;/=<redacted>;/' || true)"
[[ -n "${set_cookie}" ]] || fail "no Set-Cookie on /?token="
[[ "${set_cookie}" == *"SameSite=Lax"* ]] || fail "Set-Cookie is not SameSite=Lax: ${set_cookie}"
pass "dsh web: unauthenticated 401, token exchange sets ${set_cookie#*: }"
code="$(curl --silent --max-time 15 --output /dev/null --write-out '%{http_code}' --cookie "${cookie_jar}" "http://127.0.0.1:${port}/")"
[[ "${code}" == 200 ]] || fail "authenticated GET / returned ${code}"
pass "dsh web: authenticated GET / returns 200"

# Desktop stack (compose.yaml healthcheck: noVNC :6080 and Chromium CDP :9222)
# and Playwright connectOverCDP under production hardening (read-only rootfs,
# noexec /tmp). The superagent variant strips Chromium and desktop completely,
# so neither port may listen and DSH_DESKTOP_ENABLED=1 must refuse to start.
if [[ "${variant}" == superagent ]]; then
  in_container "${main}" 'node -e "
    Promise.all([
      fetch(\"http://127.0.0.1:6080/\").then(() => true, () => false),
      fetch(\"http://127.0.0.1:9222/json/version\").then(() => true, () => false),
    ]).then(([d, c]) => process.exit(d || c ? 1 : 0))
  "' || fail "superagent: unexpected listener on :6080 or :9222"
  sa_desktop_fail="dsh-augmented-smoke-sa-desktop-${suffix}"; containers+=("${sa_desktop_fail}")
  docker run --name "${sa_desktop_fail}" "${hardening[@]}" --shm-size 1g \
    --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
    --env DSH_DESKTOP_ENABLED=1 "${image}" true >/dev/null 2>&1 \
    && fail "superagent: container started despite DSH_DESKTOP_ENABLED=1"
  logged "${sa_desktop_fail}" -qF 'DSH_DESKTOP_ENABLED=1 is not supported on the superagent image' \
    || { logs "${sa_desktop_fail}" >&2; fail "superagent: no refusal message for DSH_DESKTOP_ENABLED=1"; }
  pass "superagent: no noVNC (:6080) or CDP (:9222) listeners; DSH_DESKTOP_ENABLED=1 refuses to start"
else
  desktop_ok=0
  for _ in $(seq 1 30); do
    if in_container "${main}" 'node -e "Promise.all([fetch(\"http://127.0.0.1:6080/vnc.html\"), fetch(\"http://127.0.0.1:9222/json/version\")]).then(([d, c]) => process.exit(d.ok && c.ok ? 0 : 1)).catch(() => process.exit(1))"' 2>/dev/null; then
      desktop_ok=1; break
    fi
    sleep 1
  done
  (( desktop_ok == 1 )) || fail "desktop stack (noVNC :6080 / Chromium CDP :9222) did not become ready within 30s"
  in_container "${main}" 'NODE_PATH=/opt/devtools/npm/node_modules node -e "
    (async () => {
      const { chromium } = require(\"playwright\");
      const browser = await chromium.connectOverCDP(\"http://127.0.0.1:9222\");
      if (!browser.version()) process.exit(1);
      await browser.close();
    })().catch((e) => { console.error(e); process.exit(1); });
  "' || fail "Playwright connectOverCDP to http://127.0.0.1:9222 failed under production hardening"
  pass "desktop stack (noVNC :6080, Chromium CDP :9222) ready and Playwright connectOverCDP works"
fi

# The cross-site page-load patch (Dockerfile; docs/remote-browser.md). A top-level page
# load from another site (PWA launch, link from another site) reaches the app;
# every other cross-site request keeps dsh's 403.
fence() {  # fence <path> [curl args...]; prints the status code
  local path="$1"; shift
  curl --silent --max-time 15 --output /dev/null --write-out '%{http_code}' "$@" "http://127.0.0.1:${port}${path}"
}
page_load=(--header 'Sec-Fetch-Site: cross-site' --header 'Sec-Fetch-Mode: navigate' --header 'Sec-Fetch-Dest: document')
fence_expect() {  # fence_expect <want> <label> <path> [curl args...]
  local want="$1" label="$2" path="$3" got; shift 3
  got="$(fence "${path}" "$@")"
  [[ "${got}" == "${want}" ]] || fail "cross-site fence: ${label} returned ${got}, expected ${want}"
}
fence_expect 200 "signed-in page load of /" / --cookie "${cookie_jar}" "${page_load[@]}"
fence_expect 401 "signed-out page load of /" / "${page_load[@]}"
fence_expect 403 "page load of /api/download.file" /api/download.file --cookie "${cookie_jar}" "${page_load[@]}"
fence_expect 403 "page load of /connect" /connect "${page_load[@]}"
fence_expect 403 "form POST to /" / --request POST --cookie "${cookie_jar}" "${page_load[@]}"
fence_expect 403 "fetch() of /" / --cookie "${cookie_jar}" --header 'Sec-Fetch-Site: cross-site' --header 'Sec-Fetch-Mode: cors' --header 'Sec-Fetch-Dest: empty'
fence_expect 403 "iframe of /" / --cookie "${cookie_jar}" --header 'Sec-Fetch-Site: cross-site' --header 'Sec-Fetch-Mode: navigate' --header 'Sec-Fetch-Dest: iframe'
fence_expect 403 "page load with a foreign Origin" / --cookie "${cookie_jar}" --header 'Origin: https://evil.example' "${page_load[@]}"
fence_expect 403 "page load with an undeclared Host" / --cookie "${cookie_jar}" --header 'Host: evil.example' "${page_load[@]}"
fence_expect 403 "WebSocket to /api/remote.mux" /api/remote.mux --cookie "${cookie_jar}" "${page_load[@]}" \
  --header 'Connection: Upgrade' --header 'Upgrade: websocket' --header 'Sec-WebSocket-Version: 13' --header 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=='
pass "cross-site fence: a page load of / reaches the app (200 signed in, 401 signed out); /api, /connect, POST, fetch, iframe, foreign Origin/Host and WebSocket keep 403"

logged "${main}" -q 'augmented: seeded' || fail "entrypoint did not seed the fresh volume"

# The superagent variant: its panel API answers only a signed-in owner, through
# the same-origin and published-port checks of our fork (louisremi/
# dsh-superagent-prototype `augmented`), and a fresh volume starts paused with
# every Source and evaluation off. Restarting keeps what was saved.
if [[ "${variant}" == superagent ]]; then
  logged "${main}" -q "augmented: seeded /home/node/.dsh/state/superagent" || fail "superagent defaults were not seeded"
  in_container "${main}" 'test "$(stat -c %a "$DSH_HOME/state/superagent")" = 700 && test "$(stat -c %a "$DSH_HOME/state/superagent/orchestrator.sqlite")" = 600' \
    || fail "superagent state directory/DB permissions are not 0700/0600"
  panel_status() {  # panel_status <path> [curl args...]; prints the HTTP status of a Superagent panel API call
    local path="$1"; shift
    curl --silent --max-time 15 --output /dev/null --write-out '%{http_code}' "$@" "http://127.0.0.1:${port}/orchestrator/api/${path}"
  }
  panel_json() {  # panel_json [curl args...] <url>: a signed-in panel API call, its JSON body
    curl --silent --fail --max-time 15 --cookie "${cookie_jar}" --header 'x-orchestrator-request: 1' "$@"; }
  superagent_ready "${main}" "${port}"
  code="$(panel_status state --header 'x-orchestrator-request: 1')"
  [[ "${code}" == 401 ]] || fail "superagent: unauthenticated GET state returned ${code}, expected 401"
  code="$(panel_status executor/pause --request POST --header 'x-orchestrator-request: 1' --header 'content-type: application/json' --data '{"paused":false}')"
  [[ "${code}" == 401 ]] || fail "superagent: unauthenticated POST executor/pause returned ${code}, expected 401"
  # The published port (here a random one) is not the server's own 3080, and
  # DSH_SUPERAGENT_PUBLIC_PORT is not set: the panel's same-origin check refuses.
  code="$(panel_status state --cookie "${cookie_jar}" --header 'x-orchestrator-request: 1')"
  [[ "${code}" == 403 ]] || fail "superagent: GET state on an undeclared published port returned ${code}, expected 403"
  pass "superagent API: 401 without sign-in, 403 on a published port that DSH_SUPERAGENT_PUBLIC_PORT does not declare, state perms 0700/0600"
  # Stop gracefully: the plugin holds a lock on its state directory, which a
  # killed container leaves behind (stale only after 30 s), so the next start
  # on the same volume would not activate the plugin.
  docker stop --time 60 "${main}" >/dev/null
  docker rm "${main}" >/dev/null
  # Again with the published port declared, as compose.superagent.yaml does.
  panel_host_port="$(free_port)"
  docker run --detach --name "${main}" --publish "127.0.0.1:${panel_host_port}:3080" "${hardening[@]}" --shm-size 1g \
    --volume "${volume}:/home/node/.dsh" --env DSH_SUPERAGENT_PUBLIC_PORT="${panel_host_port}" "${image}" >/dev/null
  port="${panel_host_port}"
  wait_ready "${main}" "${port}"
  curl --silent --max-time 15 --output /dev/null --cookie-jar "${cookie_jar}" "http://127.0.0.1:${port}/?token=${token}"
  ! logged "${main}" -q "augmented: seeded /home/node/.dsh/state/superagent" || fail "superagent defaults were seeded over existing state"
  superagent_ready "${main}" "${port}"
  api_base="http://127.0.0.1:${port}/orchestrator/api"
  code="$(panel_status state --cookie "${cookie_jar}" --header 'x-orchestrator-request: 1' --header 'Origin: http://evil.example')"
  [[ "${code}" == 403 ]] || fail "superagent: GET state with a foreign Origin returned ${code}, expected 403"
  code="$(panel_status state --cookie "${cookie_jar}")"
  [[ "${code}" == 403 ]] || fail "superagent: GET state without x-orchestrator-request returned ${code}, expected 403"
  # A cross-site top-level navigation to /orchestrator/api/state passes dsh's
  # page-load fence (outside /api and /connect) and must still be refused (403)
  # by the panel's x-orchestrator-request / same-origin guard.
  code="$(panel_status state --cookie "${cookie_jar}" "${page_load[@]}")"
  [[ "${code}" == 403 ]] || fail "superagent: cross-site top-level navigation to /orchestrator/api/state returned ${code}, expected 403"
  state="$(panel_json --header "Origin: http://127.0.0.1:${port}" "${api_base}/state")" || fail "superagent: signed-in GET state failed"
  [[ "$(jq -r '.paused' <<<"${state}")" == true ]] || fail "superagent: a fresh volume is not paused"
  [[ "$(jq -r '.setup.machine.stateDir' <<<"${state}")" == /home/node/.dsh/state/superagent ]] || fail "superagent: stateDir is not in the Harness home"
  settings="$(panel_json "${api_base}/settings")" || fail "superagent: signed-in GET settings failed"
  jq -e '.blocks.eval.value.mode == "off" and ([.sources[] | .value.enabled] | any | not) and (.sources[] | select(.id == "github") | .value.config.cli == "/usr/local/bin/gh")' <<<"${settings}" >/dev/null \
    || fail "superagent: a fresh volume has evaluation/Source on or GitHub CLI != /usr/local/bin/gh"
  # Ticket directories under /workspace, the only path a dind daemon mounts (#341).
  jq -e '.blocks.executor.value.directory == "/workspace/.superagent-tickets" and .environment.root == "/workspace/.superagent-tickets"' <<<"${settings}" >/dev/null \
    || fail "superagent: a fresh volume's ticket directory root is not /workspace/.superagent-tickets: $(jq -c '[.blocks.executor.value.directory, .environment.root]' <<<"${settings}")"
  models_resp="$(panel_json "${api_base}/models")" || fail "superagent: GET models failed (modelCatalog incompatibility?)"
  jq -e '(.groups | type == "array") and (.default.provider | length > 0)' <<<"${models_resp}" >/dev/null \
    || fail "superagent: GET models returned unexpected payload: ${models_resp}"
  rev="$(jq '.blocks.eval.revision' <<<"${settings}")"
  panel_json --request PUT --header 'content-type: application/json' --data "{\"value\":{\"mode\":\"observe\",\"timeoutSeconds\":120,\"model\":null},\"revision\":${rev}}" \
    "${api_base}/settings/eval" >/dev/null || fail "superagent: saving the eval block failed"
  pass "superagent API: owner-only, same-origin on the declared published port, cross-site nav 403; fresh volume paused, Sources and evaluation off, GitHub CLI defaulted, tickets under /workspace, GET models works"
  docker restart --time 60 "${main}" >/dev/null
  wait_ready "${main}" "${port}"
  curl --silent --max-time 15 --output /dev/null --cookie-jar "${cookie_jar}" "http://127.0.0.1:${port}/?token=${token}"
  superagent_ready "${main}" "${port}"
  settings="$(panel_json "${api_base}/settings")" || fail "superagent: GET settings after restart failed"
  [[ "$(jq -r '.blocks.eval.value.mode' <<<"${settings}")" == observe ]] || fail "superagent: saved settings were reset by a restart"
  [[ "$(panel_json "${api_base}/state" | jq -r '.paused')" == true ]] || fail "superagent: no longer paused after a restart"
  pass "superagent: saved settings survive a restart"

  # Behind a reverse proxy: the panel answers a name listed in
  # DSH_SUPERAGENT_TRUSTED_HOSTS (dsh's own --trusted-host admits both names
  # below; only one is trusted by the panel), never a bad Host or Origin.
  proxied="dsh-augmented-smoke-sa-proxy-${suffix}"
  proxy_port="$(start "${proxied}" --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
    --env DSH_DESKTOP_ENABLED=0 \
    --env DSH_SUPERAGENT_TRUSTED_HOSTS=superagent.smoke.test \
    -- --trusted-host superagent.smoke.test --trusted-host other.smoke.test)"
  wait_ready "${proxied}" "${proxy_port}"
  superagent_ready "${proxied}" "${proxy_port}"
  # One session per name: dsh binds its cookie to the authority, and curl's
  # jar keys cookies by the URL (127.0.0.1 here), not the Host header.
  proxy_trusted="$(make_tmp dsh-augmented-smoke-cookie-proxy)"
  proxy_other="$(make_tmp dsh-augmented-smoke-cookie-proxy)"
  proxied_status() {  # proxied_status <Host> [curl args...]: GET state through that Host
    local host="$1"; shift
    curl --silent --max-time 15 --output /dev/null --write-out '%{http_code}' --header "Host: ${host}" --header 'x-orchestrator-request: 1' \
      "$@" "http://127.0.0.1:${proxy_port}/orchestrator/api/state"
  }
  curl --silent --max-time 15 --output /dev/null --cookie-jar "${proxy_trusted}" --header 'Host: superagent.smoke.test' "http://127.0.0.1:${proxy_port}/?token=${token}"
  curl --silent --max-time 15 --output /dev/null --cookie-jar "${proxy_other}" --header 'Host: other.smoke.test' "http://127.0.0.1:${proxy_port}/?token=${token}"
  code="$(proxied_status superagent.smoke.test --cookie "${proxy_trusted}" --header 'Origin: https://superagent.smoke.test')"
  [[ "${code}" == 200 ]] || fail "superagent: signed-in GET state through a DSH_SUPERAGENT_TRUSTED_HOSTS name returned ${code}, expected 200"
  code="$(proxied_status superagent.smoke.test)"
  [[ "${code}" == 401 ]] || fail "superagent: GET state through a trusted name without a session returned ${code}, expected 401"
  code="$(proxied_status superagent.smoke.test --cookie "${proxy_trusted}" --header 'Origin: http://superagent.smoke.test')"
  [[ "${code}" == 403 ]] || fail "superagent: GET state through a bare trusted name with an http:// Origin returned ${code}, expected 403 (a bare name is HTTPS-only)"
  code="$(proxied_status superagent.smoke.test --cookie "${proxy_trusted}" --header 'Origin: https://evil.example')"
  [[ "${code}" == 403 ]] || fail "superagent: GET state through a trusted name with a foreign Origin returned ${code}, expected 403"
  code="$(proxied_status other.smoke.test --cookie "${proxy_other}" --header 'Origin: https://other.smoke.test')"
  [[ "${code}" == 403 ]] || fail "superagent: GET state through a name dsh admits but the panel does not trust returned ${code}, expected 403"
  code="$(proxied_status evil.example --cookie "${proxy_trusted}")"
  [[ "${code}" == 403 ]] || fail "superagent: GET state with an undeclared Host returned ${code}, expected 403"
  docker stop --time 60 "${proxied}" >/dev/null
  pass "superagent API behind a proxy: 200 on a DSH_SUPERAGENT_TRUSTED_HOSTS name, 401 without a session; 403 for an http:// Origin on a bare name, a foreign Origin, an untrusted or an undeclared Host"

  # Fail closed: a home where the defaults cannot be written (here state/ is
  # read-only) must stop the container, not start the plugin unpaused. Uses a
  # non-info command (`true`), since `--version` skips Superagent seeding.
  readonly_state="dsh-augmented-smoke-sa-readonly-${suffix}"; containers+=("${readonly_state}")
  docker run --name "${readonly_state}" "${hardening[@]}" --shm-size 1g \
    --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 --entrypoint sh "${image}" \
    -c 'mkdir -m 0555 "$DSH_HOME/state" && exec /usr/local/bin/augmented-entrypoint true' >/dev/null 2>&1 \
    && fail "superagent: the container started although its defaults could not be seeded"
  logged "${readonly_state}" -q 'augmented: could not seed /home/node/.dsh/state/superagent' \
    || { logs "${readonly_state}" >&2; fail "superagent: no 'could not seed' message when the defaults cannot be written"; }
  pass "superagent: a home where the defaults cannot be written stops the container (fail closed)"

  # Fail closed: a foreign home with credentials (even without profiles/web/package.json)
  # must also be refused and left untouched.
  foreign_vol="dsh-augmented-smoke-sa-foreign-${suffix}"; volumes+=("${foreign_vol}")
  docker volume create "${foreign_vol}" >/dev/null
  docker run --rm --volume "${foreign_vol}:/home/node/.dsh" --entrypoint sh "${image}" -ec \
    'printf "secret: true\n" > /home/node/.dsh/.credentials.yaml'
  foreign_c="dsh-augmented-smoke-sa-foreign-c-${suffix}"; containers+=("${foreign_c}")
  # `dsh --version` instead of dsh web (upstream's entrypoint hands its
  # arguments to dsh): were the refusal to regress, the container would exit 0
  # here and fail the test, instead of serving until the job times out.
  docker run --name "${foreign_c}" "${hardening[@]}" --shm-size 1g --volume "${foreign_vol}:/home/node/.dsh" \
    --entrypoint sh "${image}" -c 'exec /usr/local/bin/augmented-entrypoint --version' >/dev/null 2>&1 \
    && fail "superagent: started on a foreign home containing .credentials.yaml without profiles/web"
  logged "${foreign_c}" -q 'augmented: refusing to start: this is the superagent image' \
    || { logs "${foreign_c}" >&2; fail "superagent: no refusal message for a foreign home without profiles/web"; }
  docker run --rm --volume "${foreign_vol}:/home/node/.dsh" --entrypoint sh "${image}" -ec \
    '! test -e "$DSH_HOME/profiles" && ! test -e "$DSH_HOME/state" && ! test -e "$DSH_HOME/pnpm-store"' \
    || fail "superagent: the refused foreign home was modified"
  pass "superagent: refuses a foreign home with .credentials.yaml (no profiles/web) and leaves it untouched"

  # DSH_AUGMENTED_SEED=0 on the superagent's own volume: the data the Harness
  # writes there (credentials, sessions) must not lock it out on restart, and
  # nothing gets seeded.
  noseed_restart_vol="dsh-augmented-smoke-sa-noseed-${suffix}"; volumes+=("${noseed_restart_vol}")
  docker volume create "${noseed_restart_vol}" >/dev/null
  for start in first restart; do
    noseed_c="dsh-augmented-smoke-sa-noseed-${start}-${suffix}"; containers+=("${noseed_c}")
    docker run --name "${noseed_c}" "${hardening[@]}" --shm-size 1g --volume "${noseed_restart_vol}:/home/node/.dsh" \
      --env DSH_AUGMENTED_SEED=0 --entrypoint sh "${image}" \
      -c '/usr/local/bin/augmented-entrypoint --version && mkdir -p "$DSH_HOME/sessions" && printf "secret: true\n" > "$DSH_HOME/.credentials.yaml"' >/dev/null 2>&1 \
      || { logs "${noseed_c}" >&2; fail "superagent: DSH_AUGMENTED_SEED=0 refused its own volume (${start} start)"; }
  done
  docker run --rm --volume "${noseed_restart_vol}:/home/node/.dsh" --entrypoint sh "${image}" -ec \
    '! test -e "$DSH_HOME/profiles/web/package.json" && ! test -e "$DSH_HOME/state" && ! test -e "$DSH_HOME/pnpm-store"' \
    || fail "superagent: DSH_AUGMENTED_SEED=0 seeded the home"
  pass "superagent: DSH_AUGMENTED_SEED=0 restarts on its own volume (credentials, sessions) and seeds nothing"

  # What a seed killed half-way leaves (*.augmented-seed.<pid>) is ours, not
  # another Harness's: the next start seeds the profile and the defaults. Uses
  # `true` (not `--version`, which skips Superagent state seeding).
  leftover_vol="dsh-augmented-smoke-sa-leftover-${suffix}"; volumes+=("${leftover_vol}")
  docker volume create "${leftover_vol}" >/dev/null
  docker run --rm --volume "${leftover_vol}:/home/node/.dsh" --entrypoint sh "${image}" -ec \
    'mkdir -p "$DSH_HOME/profiles/web.augmented-seed.42/node_modules" "$DSH_HOME/pnpm-store.augmented-seed.42/v10"'
  leftover_c="dsh-augmented-smoke-sa-leftover-c-${suffix}"; containers+=("${leftover_c}")
  docker run --name "${leftover_c}" "${hardening[@]}" --shm-size 1g --volume "${leftover_vol}:/home/node/.dsh" \
    --entrypoint sh "${image}" -c 'exec /usr/local/bin/augmented-entrypoint true' >/dev/null 2>&1 || true
  ! logged "${leftover_c}" -q 'augmented: refusing to start' \
    || { logs "${leftover_c}" >&2; fail "superagent: refused a home holding only an interrupted seed's leftovers"; }
  for seeded in profiles/web state/superagent; do
    logged "${leftover_c}" -q "augmented: seeded /home/node/.dsh/${seeded}" \
      || { logs "${leftover_c}" >&2; fail "superagent: did not seed ${seeded} after an interrupted seed"; }
  done
  pass "superagent: an interrupted seed's leftovers (*.augmented-seed.<pid>) block nothing; the next start seeds"

  # Declarative setup via env vars + default workspace. The repository
  # directory has a trailing slash and the disclosure line replacement
  # patterns: the seeded settings must hold the normalized path and the line
  # as written.
  # + restart persistence (existing state is never overwritten).
  hardening_no_ws=()
  for ((i = 0; i < ${#hardening[@]}; i++)); do
    if [[ "${hardening[i]}" == --tmpfs && "${hardening[i+1]:-}" == /workspace:* ]]; then
      ((i++))
      continue
    fi
    hardening_no_ws+=("${hardening[i]}")
  done
  decl_vol="dsh-augmented-smoke-sa-decl-home-${suffix}"; volumes+=("${decl_vol}")
  decl_ws_vol="dsh-augmented-smoke-sa-decl-ws-${suffix}"; volumes+=("${decl_ws_vol}")
  docker volume create "${decl_vol}" >/dev/null
  docker volume create "${decl_ws_vol}" >/dev/null
  docker run --rm --volume "${decl_ws_vol}:/workspace" --entrypoint sh "${image}" -c 'mkdir -p /workspace/smoke-repo'
  decl="dsh-augmented-smoke-sa-decl-${suffix}"; containers+=("${decl}")
  decl_port="$(free_port)"
  decl_jar="$(mktemp "${TMPDIR:-/tmp}/dsh-augmented-smoke-cookie-decl.XXXXXX")"; tmpfiles+=("${decl_jar}")
  docker run --detach --name "${decl}" --publish "127.0.0.1:${decl_port}:3080" "${hardening_no_ws[@]}" --shm-size 1g \
    --volume "${decl_vol}:/home/node/.dsh" \
    --volume "${decl_ws_vol}:/workspace" \
    --env DSH_DESKTOP_ENABLED=0 \
    --env DSH_SUPERAGENT_PUBLIC_PORT="${decl_port}" \
    --env DSH_SUPERAGENT_GITHUB_REPOSITORY=smoke/smoke-repo \
    --env DSH_SUPERAGENT_GITHUB_ALLOWED=alice,bob \
    --env DSH_SUPERAGENT_GITHUB_BOTS='dependabot[bot]' \
    --env DSH_SUPERAGENT_AUTO_CLONE=0 \
    --env DSH_SUPERAGENT_REPO_DIR=/workspace/smoke-repo/ \
    --env DSH_SUPERAGENT_COMMIT_AUTHOR='Smoke Bot <bot@example.invalid>' \
    --env DSH_SUPERAGENT_DISCLOSURE_LINE='Automated smoke message ($$ and $&).' \
    "${image}" >/dev/null
  wait_ready "${decl}" "${decl_port}"
  curl --silent --max-time 15 --output /dev/null --cookie-jar "${decl_jar}" "http://127.0.0.1:${decl_port}/?token=${token}"
  superagent_ready "${decl}" "${decl_port}"
  decl_api="http://127.0.0.1:${decl_port}/orchestrator/api"
  decl_json() { curl --silent --fail --max-time 15 --cookie "${decl_jar}" --header 'x-orchestrator-request: 1' "$@"; }
  [[ "$(decl_json "${decl_api}/state" | jq -r '.paused')" == false ]] \
    || fail "superagent declarative: expected paused=false when repository and allowed accounts are set"
  decl_settings="$(decl_json "${decl_api}/settings")" || fail "superagent declarative: GET settings failed"
  jq -e '
    .blocks.eval.value.mode == "off"
    and (.sources[] | select(.id == "github") | .value.enabled == true and .value.config.repository == "smoke/smoke-repo" and .value.config.cli == "/usr/local/bin/gh")
    and (.blocks.policy.value.sources.github.allowed | map(.id) == ["alice", "bob"])
    and (.blocks.policy.value.sources.github.bots | map(.id) == ["dependabot[bot]"])
    and (.blocks.executor.value.prepare | contains("git -C '\''/workspace/smoke-repo'\''"))
    and (.blocks.executor.value.prepare | contains("/workspace/smoke-repo/") | not)
    and .blocks.executor.value.directory == "/workspace/.superagent-tickets"
  ' <<<"${decl_settings}" >/dev/null || fail "superagent declarative: unexpected settings: ${decl_settings}"
  decl_prompts="$(decl_json "${decl_api}/prompts")" || fail "superagent declarative: GET prompts failed"
  jq -e '
    .current.revision == 1
    and (.current.config.delivery | contains("Commit as author: Smoke Bot <bot@example.invalid>."))
    and (.current.config.communication | contains("Automated smoke message ($$ and $&)."))
  ' <<<"${decl_prompts}" >/dev/null || fail "superagent declarative: unexpected prompts: ${decl_prompts}"
  in_container "${decl}" 'grep -rq "/workspace/smoke-repo" "$DSH_HOME/storages"' \
    || fail "superagent declarative: default workspace /workspace/smoke-repo was not registered"
  # Pause via UI API and restart: declarative env vars must NOT overwrite existing state.
  decl_json --request POST --header 'content-type: application/json' --data '{"paused":true}' "${decl_api}/executor/pause" >/dev/null \
    || fail "superagent declarative: pausing via API failed"
  docker restart --time 60 "${decl}" >/dev/null
  wait_ready "${decl}" "${decl_port}"
  curl --silent --max-time 15 --output /dev/null --cookie-jar "${decl_jar}" "http://127.0.0.1:${decl_port}/?token=${token}"
  superagent_ready "${decl}" "${decl_port}"
  [[ "$(decl_json "${decl_api}/state" | jq -r '.paused')" == true ]] \
    || fail "superagent declarative: restart overwrote saved pause state"
  docker stop --time 60 "${decl}" >/dev/null
  pass "superagent declarative: env vars seed settings, prepare, prompts and default workspace; restarts preserve UI edits"

  # YAML seed file + env override (env wins over seed file).
  yaml_seed="$(mktemp "${TMPDIR:-/tmp}/dsh-augmented-smoke-seed.XXXXXX.yaml")"; tmpfiles+=("${yaml_seed}")
  cat > "${yaml_seed}" <<'YAML'
eval:
  mode: observe
sources:
  github:
    config:
      repository: smoke/from-yaml
policy:
  sources:
    github:
      allowed:
        - alice
YAML
  chmod 0644 "${yaml_seed}"
  yaml_c="dsh-augmented-smoke-sa-yaml-${suffix}"; containers+=("${yaml_c}")
  yaml_port="$(free_port)"
  yaml_jar="$(mktemp "${TMPDIR:-/tmp}/dsh-augmented-smoke-cookie-yaml.XXXXXX")"; tmpfiles+=("${yaml_jar}")
  docker run --detach --name "${yaml_c}" --publish "127.0.0.1:${yaml_port}:3080" "${hardening[@]}" --shm-size 1g \
    --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
    --volume "${yaml_seed}:/run/smoke-seed.yaml:ro" \
    --env DSH_DESKTOP_ENABLED=0 \
    --env DSH_SUPERAGENT_PUBLIC_PORT="${yaml_port}" \
    --env DSH_SUPERAGENT_SEED_FILE=/run/smoke-seed.yaml \
    --env DSH_SUPERAGENT_GITHUB_REPOSITORY=smoke/from-env \
    --env DSH_SUPERAGENT_AUTO_CLONE=0 \
    "${image}" >/dev/null
  wait_ready "${yaml_c}" "${yaml_port}"
  curl --silent --max-time 15 --output /dev/null --cookie-jar "${yaml_jar}" "http://127.0.0.1:${yaml_port}/?token=${token}"
  superagent_ready "${yaml_c}" "${yaml_port}"
  yaml_settings="$(curl --silent --fail --max-time 15 --cookie "${yaml_jar}" --header 'x-orchestrator-request: 1' "http://127.0.0.1:${yaml_port}/orchestrator/api/settings")" \
    || fail "superagent YAML seed: GET settings failed"
  jq -e '
    .blocks.eval.value.mode == "observe"
    and (.sources[] | select(.id == "github") | .value.enabled == true and .value.config.repository == "smoke/from-env")
  ' <<<"${yaml_settings}" >/dev/null || fail "superagent YAML seed: unexpected merged settings: ${yaml_settings}"
  docker stop --time 60 "${yaml_c}" >/dev/null
  pass "superagent YAML seed file: parsed via yq and overridden by env vars"

  # Auto-clone into a repository directory that is itself a mount point
  # (DSH_SUPERAGENT_REPO_DIR=/workspace on an empty volume, under a read-only
  # root): the temporary clone must stay inside it. Hermetic: git's
  # url.<base>.insteadOf sends https://github.com/ to a local bare repository.
  clone_src_vol="dsh-augmented-smoke-sa-clone-src-${suffix}"; volumes+=("${clone_src_vol}")
  clone_ws_vol="dsh-augmented-smoke-sa-clone-ws-${suffix}"; volumes+=("${clone_ws_vol}")
  docker volume create "${clone_src_vol}" >/dev/null
  docker volume create "${clone_ws_vol}" >/dev/null
  # Prepared under /workspace, so the new volume is owned by node, as git's
  # ownership check on a local clone source requires.
  docker run --rm --volume "${clone_src_vol}:/workspace" --entrypoint sh "${image}" -ec '
    git init -q /tmp/w
    echo smoke > /tmp/w/README
    git -C /tmp/w add README
    git -C /tmp/w -c user.name=smoke -c user.email=smoke@example.invalid commit -qm init
    mkdir -p /workspace/smoke
    git clone -q --bare /tmp/w /workspace/smoke/clone-me.git
  '
  clone_c="dsh-augmented-smoke-sa-clone-${suffix}"; containers+=("${clone_c}")
  clone_port="$(free_port)"
  docker run --detach --name "${clone_c}" --publish "127.0.0.1:${clone_port}:3080" "${hardening_no_ws[@]}" --shm-size 1g \
    --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
    --volume "${clone_ws_vol}:/workspace" \
    --volume "${clone_src_vol}:/srv/smoke-src:ro" \
    --env DSH_DESKTOP_ENABLED=0 \
    --env DSH_SUPERAGENT_PUBLIC_PORT="${clone_port}" \
    --env DSH_SUPERAGENT_GITHUB_REPOSITORY=smoke/clone-me \
    --env DSH_SUPERAGENT_GITHUB_ALLOWED=alice \
    --env DSH_SUPERAGENT_PAUSED=true \
    --env DSH_SUPERAGENT_REPO_DIR=/workspace \
    --env GIT_CONFIG_COUNT=1 \
    --env GIT_CONFIG_KEY_0=url./srv/smoke-src/.insteadOf \
    --env GIT_CONFIG_VALUE_0=https://github.com/ \
    "${image}" >/dev/null
  wait_ready "${clone_c}" "${clone_port}"
  logged "${clone_c}" -qF 'augmented: cloned smoke/clone-me into /workspace' \
    || { logs "${clone_c}" >&2; fail "superagent: no 'cloned' message for a clone into the /workspace mount point"; }
  in_container "${clone_c}" '
    test -d /workspace/.git
    test "$(cat /workspace/README)" = smoke
    if ls -A /workspace | grep -q augmented-clone; then exit 1; fi
  ' || fail "superagent: the clone into the /workspace mount point is incomplete or left its temporary directory behind"
  docker stop --time 60 "${clone_c}" >/dev/null
  pass "superagent: auto-clone into a repository directory that is a mount point (/workspace)"

  # A fresh home whose clone fails (no network here) must stop before seeding,
  # not start unpaused on a Source whose checkout does not exist.
  clone_fail="dsh-augmented-smoke-sa-clonefail-${suffix}"; containers+=("${clone_fail}")
  docker run --name "${clone_fail}" --network none "${hardening[@]}" --shm-size 1g \
    --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
    --env DSH_SUPERAGENT_GITHUB_REPOSITORY=smoke/unreachable \
    --env DSH_SUPERAGENT_GITHUB_ALLOWED=alice \
    "${image}" true >/dev/null 2>&1 \
    && fail "superagent: the container started although the repository could not be cloned"
  logged "${clone_fail}" -qF 'augmented: could not clone smoke/unreachable into /workspace/unreachable' \
    || { logs "${clone_fail}" >&2; fail "superagent: no 'could not clone' message when the clone fails"; }
  logged "${clone_fail}" -qF 'not starting (nothing was seeded' \
    || { logs "${clone_fail}" >&2; fail "superagent: a failed clone on a fresh home did not stop before seeding"; }
  ! logged "${clone_fail}" -qF "augmented: seeded /home/node/.dsh/state/superagent" \
    || fail "superagent: a failed clone still seeded the Superagent state"
  pass "superagent: a clone that fails on a fresh home stops the container before seeding (fail closed)"

  # A fresh state takes the GitHub sign-in allowlist as the allowed senders
  # (pinned `login:id` entries kept) unless DSH_SUPERAGENT_GITHUB_ALLOWED
  # is set; without a client ID nothing is derived. `"${image}" true` runs
  # `dsh true`, which fails after the entrypoint: only the logs count.
  derive_log() {  # derive_log <name> <env args...>
    local name="$1"; shift; containers+=("${name}")
    docker run --name "${name}" "${hardening[@]}" --shm-size 1g \
      --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
      --env DSH_SUPERAGENT_AUTO_CLONE=0 --env DSH_SUPERAGENT_GITHUB_REPOSITORY=smoke/smoke-repo \
      "$@" "${image}" true >/dev/null 2>&1 || true
  }
  derive_log "dsh-augmented-smoke-sa-derive-${suffix}" \
    --env DSH_GITHUB_AUTH_CLIENT_ID=Iv23liSmoke --env DSH_GITHUB_AUTH_ALLOWED_USERS='Alice:123, bob carol:7'
  logged "dsh-augmented-smoke-sa-derive-${suffix}" -qF 'DSH_SUPERAGENT_GITHUB_ALLOWED defaults to the GitHub sign-in allowlist (Alice:123,bob,carol:7)' \
    || { logs "dsh-augmented-smoke-sa-derive-${suffix}" >&2; fail "superagent: the sign-in allowlist did not seed the allowed senders"; }
  derive_log "dsh-augmented-smoke-sa-derive-set-${suffix}" \
    --env DSH_GITHUB_AUTH_CLIENT_ID=Iv23liSmoke --env DSH_GITHUB_AUTH_ALLOWED_USERS=alice:1 --env DSH_SUPERAGENT_GITHUB_ALLOWED=dave
  derive_log "dsh-augmented-smoke-sa-derive-off-${suffix}" --env DSH_GITHUB_AUTH_ALLOWED_USERS=alice:1
  for n in derive-set derive-off; do
    if logged "dsh-augmented-smoke-sa-${n}-${suffix}" -qF 'defaults to the GitHub sign-in allowlist'; then
      fail "superagent: the sign-in allowlist overrode an explicit DSH_SUPERAGENT_GITHUB_ALLOWED, or seeded without a client ID (${n})"
    fi
  done
  pass "superagent: sign-in allowlist seeds the allowed senders only when DSH_SUPERAGENT_GITHUB_ALLOWED is unset and sign-in is configured"

  # A repository directory with a trailing slash, next to leftovers of an
  # interrupted clone (the entrypoint runs as PID 7 under tini on every start,
  # so a leftover of that PID would make `git clone` refuse): the directory is
  # normalized, the clone lands, and the leftovers are gone. `"${image}" true`
  # runs `dsh true`, which fails after the clone: only the logs and the
  # volume count.
  slash_ws_vol="dsh-augmented-smoke-sa-slash-ws-${suffix}"; volumes+=("${slash_ws_vol}")
  docker volume create "${slash_ws_vol}" >/dev/null
  docker run --rm --volume "${slash_ws_vol}:/workspace" --entrypoint sh "${image}" -ec '
    for pid in 7 8; do mkdir -p "/workspace/r.augmented-clone.${pid}"; touch "/workspace/r.augmented-clone.${pid}/x"; done
  '
  slash_c="dsh-augmented-smoke-sa-slash-${suffix}"; containers+=("${slash_c}")
  docker run --name "${slash_c}" "${hardening_no_ws[@]}" --shm-size 1g \
    --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
    --volume "${slash_ws_vol}:/workspace" \
    --volume "${clone_src_vol}:/srv/smoke-src:ro" \
    --env DSH_SUPERAGENT_GITHUB_REPOSITORY=smoke/clone-me \
    --env DSH_SUPERAGENT_GITHUB_ALLOWED=alice \
    --env DSH_SUPERAGENT_PAUSED=true \
    --env DSH_SUPERAGENT_REPO_DIR=/workspace/r/ \
    --env GIT_CONFIG_COUNT=1 \
    --env GIT_CONFIG_KEY_0=url./srv/smoke-src/.insteadOf \
    --env GIT_CONFIG_VALUE_0=https://github.com/ \
    "${image}" true >/dev/null 2>&1 || true
  logged "${slash_c}" -qx 'augmented: cloned smoke/clone-me into /workspace/r' \
    || { logs "${slash_c}" >&2; fail "superagent: no clone into /workspace/r for DSH_SUPERAGENT_REPO_DIR=/workspace/r/"; }
  docker run --rm --volume "${slash_ws_vol}:/workspace" --entrypoint sh "${image}" -ec '
    test "$(cat /workspace/r/README)" = smoke
    test -d /workspace/r/.git
    if ls -A /workspace /workspace/r | grep -q augmented-clone; then exit 1; fi
  ' || fail "superagent: the clone into a trailing-slash directory is incomplete, or leftovers of an interrupted clone remain"
  pass "superagent: a trailing slash in DSH_SUPERAGENT_REPO_DIR is normalized, and leftovers of an interrupted clone are removed"

  # DSH_AUGMENTED_SEED=0 seeds nothing, as docs/install.md says to use it: after a
  # first start that stopped on an invalid setting (and seeded the profile),
  # it skips the declarative settings instead of stopping again.
  noseed_vol="dsh-augmented-smoke-sa-noseed-home-${suffix}"; volumes+=("${noseed_vol}")
  docker volume create "${noseed_vol}" >/dev/null
  noseed_bad="dsh-augmented-smoke-sa-noseed-bad-${suffix}"; containers+=("${noseed_bad}")
  docker run --name "${noseed_bad}" "${hardening[@]}" --shm-size 1g --volume "${noseed_vol}:/home/node/.dsh" \
    --env DSH_SUPERAGENT_GITHUB_REPOSITORY=not-a-repo "${image}" true >/dev/null 2>&1 \
    && fail "superagent: container started despite invalid DSH_SUPERAGENT_GITHUB_REPOSITORY"
  logged "${noseed_bad}" -qF 'augmented: invalid declarative Superagent configuration' \
    || { logs "${noseed_bad}" >&2; fail "superagent: no 'invalid declarative Superagent configuration' message (DSH_AUGMENTED_SEED test setup)"; }
  noseed="dsh-augmented-smoke-sa-noseed-${suffix}"; containers+=("${noseed}")
  docker run --name "${noseed}" "${hardening[@]}" --shm-size 1g --volume "${noseed_vol}:/home/node/.dsh" \
    --env DSH_AUGMENTED_SEED=0 --env DSH_SUPERAGENT_GITHUB_REPOSITORY=not-a-repo "${image}" true >/dev/null 2>&1 || true
  logged "${noseed}" -qF 'augmented: DSH_AUGMENTED_SEED=0: not seeding /home/node/.dsh/state/superagent' \
    || { logs "${noseed}" >&2; fail "superagent: DSH_AUGMENTED_SEED=0 did not skip the declarative settings"; }
  ! logged "${noseed}" -qF 'augmented: invalid declarative Superagent configuration' \
    || fail "superagent: DSH_AUGMENTED_SEED=0 still validated the declarative settings"
  pass "superagent: DSH_AUGMENTED_SEED=0 skips the declarative settings and the clone"

  # The agent's gh token, without network: removed plain-text token, missing
  # or empty file refuse to start with their own message; a manual login is
  # left alone, the token never reaches dsh, and GH_CONFIG_DIR follows a relocated DSH_HOME.
  gh_token_file="$(mktemp "${TMPDIR:-/tmp}/dsh-augmented-smoke-ghtoken.XXXXXX")"; tmpfiles+=("${gh_token_file}")
  printf 'ghp_smoke_not_a_token\n' > "${gh_token_file}"
  gh_empty_file="$(mktemp "${TMPDIR:-/tmp}/dsh-augmented-smoke-ghempty.XXXXXX")"; tmpfiles+=("${gh_empty_file}")
  chmod 0644 "${gh_token_file}" "${gh_empty_file}"
  gh_case() {  # gh_case <name> <expected log text> <docker run args...>
    local c="dsh-augmented-smoke-sa-gh-$1-${suffix}" expected="$2"; shift 2
    containers+=("${c}")
    docker run --name "${c}" "${hardening[@]}" --shm-size 1g \
      --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 "$@" "${image}" true >/dev/null 2>&1 \
      && fail "superagent: container started despite ${expected}"
    logged "${c}" -qF "${expected}" || { logs "${c}" >&2; fail "superagent: no '${expected}' message"; }
  }
  gh_case removed 'DSH_SUPERAGENT_GH_TOKEN has been removed; move the token to a file and set DSH_SUPERAGENT_GH_TOKEN_FILE' \
    --env DSH_SUPERAGENT_GH_TOKEN=ghp_smoke
  gh_case missing 'DSH_SUPERAGENT_GH_TOKEN_FILE (/run/smoke-gh-missing) is missing or unreadable' \
    --env DSH_SUPERAGENT_GH_TOKEN_FILE=/run/smoke-gh-missing
  gh_case empty 'DSH_SUPERAGENT_GH_TOKEN_FILE (/run/smoke-gh-empty) is empty' \
    --volume "${gh_empty_file}:/run/smoke-gh-empty:ro" --env DSH_SUPERAGENT_GH_TOKEN_FILE=/run/smoke-gh-empty
  # A manual login on an already-seeded Superagent home in a relocated DSH_HOME
  # (a volume on a path the image lacks is root-owned: chowned to node, seeded
  # with the Superagent profile so it is not mistaken for another Harness's
  # home, then given a manual gh login).
  gh_vol="dsh-augmented-smoke-sa-gh-home-${suffix}"; volumes+=("${gh_vol}")
  docker volume create "${gh_vol}" >/dev/null
  docker run --rm --user 0 --volume "${gh_vol}:/dsh" --entrypoint sh "${image}" -ec 'chown 1000:1000 /dsh'
  docker run --rm --volume "${gh_vol}:/dsh" --env DSH_HOME=/dsh --entrypoint sh "${image}" -ec '
    /usr/local/bin/augmented-entrypoint --version >/dev/null
    mkdir -p /dsh/gh
    printf "github.com:\n    user: smoke-manual\n" > /dsh/gh/hosts.yml
  '
  gh_c="dsh-augmented-smoke-sa-gh-manual-${suffix}"
  gh_port="$(start "${gh_c}" --volume "${gh_vol}:/dsh" --env DSH_DESKTOP_ENABLED=0 --env DSH_HOME=/dsh \
    --volume "${gh_token_file}:/run/smoke-gh-token:ro" --env DSH_SUPERAGENT_GH_TOKEN_FILE=/run/smoke-gh-token)"
  wait_ready "${gh_c}" "${gh_port}"
  logged "${gh_c}" -qF 'augmented: /dsh/gh/hosts.yml already exists from a manual login; leaving it unchanged' \
    || { logs "${gh_c}" >&2; fail "superagent: a manual gh login in a relocated DSH_HOME was not recognized"; }
  in_container "${gh_c}" '
    grep -qx "    user: smoke-manual" /dsh/gh/hosts.yml
    test ! -e /dsh/gh/.augmented-token-sha256
    found=0
    for f in /proc/[0-9]*/environ; do
      [ -r "$f" ] || continue
      # Only what the entrypoint started: the container environment itself
      # (tini, this shell) still has the token variable and the upstream value.
      tr "\0" "\n" < "$f" | grep -qx "GH_CONFIG_DIR=/dsh/gh" || continue
      found=1
      if tr "\0" "\n" < "$f" | grep -q "^DSH_SUPERAGENT_GH_TOKEN"; then exit 1; fi
    done
    test "$found" = 1
  ' || fail "superagent: the manual gh login was changed, GH_CONFIG_DIR did not follow DSH_HOME, or the token reached dsh"
  docker stop --time 60 "${gh_c}" >/dev/null
  # An empty GH_CONFIG_DIR counts as unset: the login stays in the Harness home
  # (profile seeded first so the manual gh dir is not treated as a foreign home).
  gh_empty_c="dsh-augmented-smoke-sa-gh-emptydir-${suffix}"; containers+=("${gh_empty_c}")
  docker run --name "${gh_empty_c}" "${hardening[@]}" --shm-size 1g \
    --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
    --volume "${gh_token_file}:/run/smoke-gh-token:ro" \
    --env GH_CONFIG_DIR= --env DSH_SUPERAGENT_GH_TOKEN_FILE=/run/smoke-gh-token --entrypoint sh "${image}" \
    -c '/usr/local/bin/augmented-entrypoint --version >/dev/null && mkdir -p "$DSH_HOME/gh" && echo "github.com: {}" > "$DSH_HOME/gh/hosts.yml" && exec /usr/local/bin/augmented-entrypoint true' >/dev/null 2>&1 || true
  logged "${gh_empty_c}" -qF 'augmented: /home/node/.dsh/gh/hosts.yml already exists from a manual login' \
    || { logs "${gh_empty_c}" >&2; fail "superagent: an empty GH_CONFIG_DIR did not resolve to the Harness home"; }
  pass "superagent gh token: removed plain-text token, missing or empty file refuse to start; a manual login is kept, the token never reaches dsh, GH_CONFIG_DIR follows DSH_HOME (and an empty one)"

  # Fail closed on invalid declarative config. Each case here and below checks
  # its own message: `"${image}" true` runs `dsh true`, so
  # a bare non-zero exit would also pass for an unrelated failure.
  bad_cfg="dsh-augmented-smoke-sa-badcfg-${suffix}"; containers+=("${bad_cfg}")
  docker run --name "${bad_cfg}" "${hardening[@]}" --shm-size 1g \
    --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
    --env DSH_SUPERAGENT_GITHUB_REPOSITORY=not-a-repo \
    "${image}" true >/dev/null 2>&1 \
    && fail "superagent: container started despite invalid DSH_SUPERAGENT_GITHUB_REPOSITORY"
  logged "${bad_cfg}" -qF 'augmented: invalid declarative Superagent configuration' \
    || { logs "${bad_cfg}" >&2; fail "superagent: no 'invalid declarative Superagent configuration' message for an invalid DSH_SUPERAGENT_GITHUB_REPOSITORY"; }
  pass "superagent: invalid declarative config fails closed"

  # Opt-in friction-log mode: switches DSH_AGENTS_HOME for dsh when enabled,
  # and fails closed on invalid values or a custom DSH_AGENTS_HOME conflict.
  friction_c="dsh-augmented-smoke-sa-friction-${suffix}"
  friction_port="$(start "${friction_c}" --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
    --env DSH_DESKTOP_ENABLED=0 --env DSH_SUPERAGENT_FRICTION_LOGS=1)"
  wait_ready "${friction_c}" "${friction_port}"
  logged "${friction_c}" -qF 'augmented: friction-log mode enabled (DSH_AGENTS_HOME=/opt/deepseek-harness-augmented/agents-friction)' \
    || { logs "${friction_c}" >&2; fail "superagent: no startup notice when DSH_SUPERAGENT_FRICTION_LOGS=1"; }
  in_container "${friction_c}" '
    found=0
    for f in /proc/[0-9]*/environ; do
      [ -r "$f" ] || continue
      if tr "\0" "\n" < "$f" | grep -qx "DSH_AGENTS_HOME=/opt/deepseek-harness-augmented/agents-friction"; then
        found=1
        break
      fi
    done
    test "$found" = 1
  ' || fail "superagent: DSH_AGENTS_HOME=/opt/deepseek-harness-augmented/agents-friction did not reach dsh"
  docker stop --time 60 "${friction_c}" >/dev/null
  friction_bad_c="dsh-augmented-smoke-sa-friction-bad-${suffix}"; containers+=("${friction_bad_c}")
  docker run --name "${friction_bad_c}" "${hardening[@]}" --shm-size 1g \
    --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
    --env DSH_SUPERAGENT_FRICTION_LOGS=maybe \
    "${image}" true >/dev/null 2>&1 \
    && fail "superagent: container started despite invalid DSH_SUPERAGENT_FRICTION_LOGS"
  logged "${friction_bad_c}" -qF "augmented: DSH_SUPERAGENT_FRICTION_LOGS must be a boolean" \
    || { logs "${friction_bad_c}" >&2; fail "superagent: no boolean error message for invalid DSH_SUPERAGENT_FRICTION_LOGS"; }
  friction_conflict_c="dsh-augmented-smoke-sa-friction-conflict-${suffix}"; containers+=("${friction_conflict_c}")
  docker run --name "${friction_conflict_c}" "${hardening[@]}" --shm-size 1g \
    --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
    --env DSH_AGENTS_HOME=/tmp/custom-agents --env DSH_SUPERAGENT_FRICTION_LOGS=1 \
    "${image}" true >/dev/null 2>&1 \
    && fail "superagent: container started despite DSH_SUPERAGENT_FRICTION_LOGS + custom DSH_AGENTS_HOME conflict"
  logged "${friction_conflict_c}" -qF 'augmented: DSH_SUPERAGENT_FRICTION_LOGS cannot be combined with a custom DSH_AGENTS_HOME (/tmp/custom-agents)' \
    || { logs "${friction_conflict_c}" >&2; fail "superagent: no conflict error message for custom DSH_AGENTS_HOME"; }
  pass "superagent: DSH_SUPERAGENT_FRICTION_LOGS switches DSH_AGENTS_HOME when enabled and fails closed on invalid values or custom DSH_AGENTS_HOME"
fi

# DEEPSEEK_API_KEY_FILE and generic DSH_SECRET_<NAME>_FILE (all variants): the
# entrypoint exports each file's contents to dsh and drops the _FILE variable;
# conflicting, missing, empty, invalid or reserved settings refuse to start.
key_file="$(make_tmp dsh-augmented-smoke-key)"
printf 'sk-smoke-deepseek-key\n' > "${key_file}"
provider_key_file="$(make_tmp dsh-augmented-smoke-provider-key)"
printf 'sk-smoke-provider-key\r\n' > "${provider_key_file}"
empty_key_file="$(make_tmp dsh-augmented-smoke-empty-key)"
chmod 0644 "${key_file}" "${provider_key_file}" "${empty_key_file}"
key_c="dsh-augmented-smoke-keyfile-${suffix}"
key_port="$(start "${key_c}" --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
  --env DSH_DESKTOP_ENABLED=0 \
  --volume "${key_file}:/run/smoke-deepseek-key:ro" --env DEEPSEEK_API_KEY_FILE=/run/smoke-deepseek-key \
  --volume "${provider_key_file}:/run/smoke-provider-key:ro" --env DSH_SECRET_MYPROVIDER_API_KEY_FILE=/run/smoke-provider-key)"
wait_ready "${key_c}" "${key_port}"
in_container "${key_c}" '
  found=0
  for f in /proc/[0-9]*/environ; do
    [ -r "$f" ] || continue
    if tr "\0" "\n" < "$f" | grep -qx "DEEPSEEK_API_KEY=sk-smoke-deepseek-key"; then
      found=1
      # Not `! pipeline`: sh -e ignores the status of a negated pipeline.
      if tr "\0" "\n" < "$f" | grep -q "^DEEPSEEK_API_KEY_FILE="; then exit 1; fi
      if ! tr "\0" "\n" < "$f" | grep -qx "MYPROVIDER_API_KEY=sk-smoke-provider-key"; then exit 1; fi
      if tr "\0" "\n" < "$f" | grep -q "^DSH_SECRET_MYPROVIDER_API_KEY_FILE="; then exit 1; fi
    fi
  done
  test "$found" = 1
' || fail "DEEPSEEK_API_KEY_FILE / DSH_SECRET_MYPROVIDER_API_KEY_FILE was not exported (or _FILE lingered)"
docker stop --time 60 "${key_c}" >/dev/null
# A readable key file, so only the expected check can refuse each case.
# `"${image}" true` runs `dsh true`: check the message, not just the exit.
secret_fail_case() {  # secret_fail_case <name> <expected log text> <docker run args...>
  local c="dsh-augmented-smoke-badkey-$1-${suffix}" expected="$2"; shift 2
  containers+=("${c}")
  docker run --name "${c}" "${hardening[@]}" --shm-size 1g \
    --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 "$@" \
    "${image}" true >/dev/null 2>&1 \
    && fail "container started despite ${expected}"
  logged "${c}" -qF "${expected}" || { logs "${c}" >&2; fail "no '${expected}' message"; }
}
secret_fail_case deepseek-both 'both DEEPSEEK_API_KEY and DEEPSEEK_API_KEY_FILE are set; set only one' \
  --volume "${key_file}:/run/smoke-deepseek-key:ro" \
  --env DEEPSEEK_API_KEY=sk-1 --env DEEPSEEK_API_KEY_FILE=/run/smoke-deepseek-key
secret_fail_case generic-both 'both MYPROVIDER_API_KEY and DSH_SECRET_MYPROVIDER_API_KEY_FILE are set; set only one' \
  --volume "${provider_key_file}:/run/smoke-provider-key:ro" \
  --env MYPROVIDER_API_KEY=sk-1 --env DSH_SECRET_MYPROVIDER_API_KEY_FILE=/run/smoke-provider-key
secret_fail_case generic-missing 'DSH_SECRET_MYPROVIDER_API_KEY_FILE (/run/smoke-missing-key) is missing or unreadable' \
  --env DSH_SECRET_MYPROVIDER_API_KEY_FILE=/run/smoke-missing-key
secret_fail_case generic-empty 'DSH_SECRET_MYPROVIDER_API_KEY_FILE (/run/smoke-empty-key) is empty' \
  --volume "${empty_key_file}:/run/smoke-empty-key:ro" \
  --env DSH_SECRET_MYPROVIDER_API_KEY_FILE=/run/smoke-empty-key
secret_fail_case generic-invalid 'DSH_SECRET_123_FILE does not name a valid environment variable' \
  --volume "${provider_key_file}:/run/smoke-provider-key:ro" \
  --env DSH_SECRET_123_FILE=/run/smoke-provider-key
secret_fail_case generic-reserved 'DSH_SECRET_LD_PRELOAD_FILE cannot set reserved variable LD_PRELOAD' \
  --volume "${provider_key_file}:/run/smoke-provider-key:ro" \
  --env DSH_SECRET_LD_PRELOAD_FILE=/run/smoke-provider-key
pass "DEEPSEEK_API_KEY_FILE and DSH_SECRET_<NAME>_FILE: exported to dsh without _FILE variables; conflicting, missing, empty, invalid or reserved settings refuse to start"

# dsh-always-on is upstream's bundled copy (/opt/deepseek-harness/plugins),
# which upstream ships off and we switch on with ENV DSH_ALWAYS_ON=1: on with
# no configuration, linked into the profile by upstream's entrypoint, without
# the "path already exists" warning a profile copy would cause.
always_on_dir=/opt/deepseek-harness/plugins/dsh-always-on
[[ "$(docker image inspect --format '{{ json .Config.Env }}' "${image}" | jq -r '.[] | select(startswith("DSH_ALWAYS_ON="))')" == DSH_ALWAYS_ON=1 ]] \
  || fail "image ENV does not set DSH_ALWAYS_ON=1 (upstream's default is 0: the plugin would be off)"
in_container "${main}" "test \"\$(readlink -f \"\$DSH_HOME/profiles/web/node_modules/@louisremi/dsh-always-on\")\" = ${always_on_dir}" \
  || fail "the web profile's @louisremi/dsh-always-on does not resolve to upstream's bundled copy ${always_on_dir}"
! logged "${main}" -q 'dsh-always-on file plugin path already exists' \
  || fail "upstream's entrypoint found a dsh-always-on already in the seeded profile"
# Runtime proof that dsh-always-on loaded: its route answers 400 (missing
# path) once authenticated; without the plugin dsh answers 404.
code="$(curl --silent --max-time 15 --output /dev/null --write-out '%{http_code}' --cookie "${cookie_jar}" "http://127.0.0.1:${port}/api/download.file")"
[[ "${code}" == 400 ]] || fail "GET /api/download.file returned ${code}, expected 400 (dsh-always-on not loaded?)"
code="$(curl --silent --max-time 15 --output /dev/null --write-out '%{http_code}' "http://127.0.0.1:${port}/api/download.file")"
[[ "${code}" == 401 ]] || fail "unauthenticated GET /api/download.file returned ${code}, expected 401"
pass "fresh volume seeded; upstream's dsh-always-on on by default (DSH_ALWAYS_ON=1, linked from ${always_on_dir}; /api/download.file: 401 unauthenticated, 400 authenticated)"

# dsh-always-on's trust boundary over HTTP. Every route it serves is on the
# authenticated /api connection: no cookie -> 401, a cross-site or
# foreign-Origin request -> 403 even with the cookie, and the owner's own
# request reaches the handler (400 for an empty body). A route this plugin
# version does not have answers 401 unauthenticated too, so only the
# authenticated probe proves the route exists. upload.file streams a raw body,
# so it is probed with octet-stream. The base guard (Dockerfile) requires a
# copy that reads DSH_ALWAYS_ON, i.e. >= 0.8.0, which ships every route below.
always_on_version="$(docker run --rm --entrypoint node "${image}" -p "require('${always_on_dir}/package.json').version")"
always_on_routes=(save.file create.file create.folder rename.file delete.file rename.folder delete.folder restore.entry)
always_on_reads=(download.file folder.summary download.folder)
always_on_uploads=(upload.file)
api() {  # api <path> [curl args...]; prints the status code
  local path="$1"; shift
  curl --silent --max-time 15 --output /dev/null --write-out '%{http_code}' "$@" "http://127.0.0.1:${port}/api/${path}"
}
for route in "${always_on_routes[@]}"; do
  post=(--request POST --header 'content-type: application/json' --data '{}')
  code="$(api "${route}" "${post[@]}")"
  [[ "${code}" == 401 ]] || fail "unauthenticated POST /api/${route} returned ${code}, expected 401"
  code="$(api "${route}" "${post[@]}" --cookie "${cookie_jar}" --header 'Sec-Fetch-Site: cross-site')"
  [[ "${code}" == 403 ]] || fail "cross-site POST /api/${route} returned ${code}, expected 403"
  code="$(api "${route}" "${post[@]}" --cookie "${cookie_jar}" --header 'Origin: https://evil.example')"
  [[ "${code}" == 403 ]] || fail "foreign-Origin POST /api/${route} returned ${code}, expected 403"
  code="$(api "${route}" "${post[@]}" --cookie "${cookie_jar}")"
  [[ "${code}" == 400 ]] || fail "authenticated POST /api/${route} {} returned ${code}, expected 400 (route missing?)"
done
# GET routes: same boundary; the owner's request without ?path= is a 400.
for route in "${always_on_reads[@]}"; do
  code="$(api "${route}")"
  [[ "${code}" == 401 ]] || fail "unauthenticated GET /api/${route} returned ${code}, expected 401"
  code="$(api "${route}" --cookie "${cookie_jar}" --header 'Sec-Fetch-Site: cross-site')"
  [[ "${code}" == 403 ]] || fail "cross-site GET /api/${route} returned ${code}, expected 403"
  code="$(api "${route}" --cookie "${cookie_jar}")"
  [[ "${code}" == 400 ]] || fail "authenticated GET /api/${route} without a path returned ${code}, expected 400 (route missing?)"
done
# upload.file takes a raw body, so it is probed with octet-stream rather than JSON.
for route in "${always_on_uploads[@]}"; do
  upload=(--request POST --header 'content-type: application/octet-stream' --data '')
  code="$(api "${route}" "${upload[@]}")"
  [[ "${code}" == 401 ]] || fail "unauthenticated POST /api/${route} returned ${code}, expected 401"
  code="$(api "${route}" "${upload[@]}" --cookie "${cookie_jar}" --header 'Sec-Fetch-Site: cross-site')"
  [[ "${code}" == 403 ]] || fail "cross-site POST /api/${route} returned ${code}, expected 403"
  code="$(api "${route}" "${upload[@]}" --cookie "${cookie_jar}" --header 'Origin: https://evil.example')"
  [[ "${code}" == 403 ]] || fail "foreign-Origin POST /api/${route} returned ${code}, expected 403"
  code="$(api "${route}" "${upload[@]}" --cookie "${cookie_jar}")"
  [[ "${code}" == 400 ]] || fail "authenticated POST /api/${route} returned ${code}, expected 400 (route missing?)"
done
pass "dsh-always-on@${always_on_version} routes: 401 unauthenticated, 403 cross-site/foreign Origin (POST ${always_on_routes[*]}${always_on_uploads[*]:+; upload ${always_on_uploads[*]}}; GET ${always_on_reads[*]})"

# Its file operations, run on the image's own Harness filesystem stack, GNU mv
# and unzip: save, create, rename and delete (to the trash, then restore) for
# files and folders, and a folder .zip that unzip accepts. Each one also
# follows the session's sandbox mode: read-only, out-of-workspace and
# symlink-escape writes are refused. Checks newer than the pin are skipped.
docker exec -i --env ALWAYS_ON_DIR="${always_on_dir}" "${main}" node --input-type=module - <"${root}/scripts/smoke-always-on.mjs" \
  || fail "dsh-always-on's file operations failed on the image's own stack, or wrote where the session's sandbox mode forbids it"
pass "dsh-always-on file operations work on the image's stack and follow the session sandbox (see the ok lines above)"

dump="$(docker exec "${main}" dsh --profile web --dump-config "${base_patches[@]}")"
while read -r name; do
  if plugin_enabled "${name}"; then
    grep -qE "^# == ${name//./\\.}(,|\$)" <<<"${dump}" || fail "enabled plugin ${name} contributes no rows"
  elif grep -qE "^# == ${name//./\\.}(,|\$)" <<<"${dump}"; then
    fail "disabled plugin ${name} is composed"
  fi
done < <(plugin_names)
# dsh-always-on comes once, from upstream's --patch layer: a second row from a
# profile bundle would load it twice.
[[ "$(grep -cE '^- id: dsh-always-on$' <<<"${dump}")" == 1 ]] || fail "dsh-always-on is inserted $(grep -cE '^- id: dsh-always-on$' <<<"${dump}") times, expected once"
grep -qxF "# == ${always_on_dir}/cordis.patch.yml" <<<"${dump}" || fail "dsh-always-on's row does not come from upstream's --patch ${always_on_dir}/cordis.patch.yml"
pass "composition: enabled plugins composed, disabled plugins not; dsh-always-on once, from upstream's --patch"
# dsh-always-on's patch tells the Harness it has no desktop: the session
# controller's nativeOpen is off and the Host's open-in-app catalog is
# disabled, so menus stop offering "Show in folder" / "Open in <app>" that
# would open nothing a browser user can see. Checked on the running Harness,
# not in --dump-config: the patch writes these values as `!!js` expressions of
# DSH_ALWAYS_ON, which the dump does not evaluate. DSH_ALWAYS_ON=0 must leave
# DSH stock: the plugin does not load and the open-in-app catalog is served
# again.
remote() {  # remote <port> <method> <JSON args>; prints the Remote call's value
  local response
  response="$(curl --fail --silent --max-time 15 --cookie "${cookie_jar}" --header 'Content-Type: application/json' \
    --header "Origin: http://127.0.0.1:$1" \
    --data "{\"type\":\"client-request\",\"rpcId\":\"smoke\",\"method\":\"$2\",\"payload\":{\"args\":$3}}" \
    "http://127.0.0.1:$1/api/$2")" || return 1
  jq -c 'if .result.ok then .result.value else error("\(.result)") end' <<<"${response}"
}
open_in_app() {  # open_in_app <port> [cookie jar]; prints the status code of the open-in-app catalog
  curl --silent --max-time 15 --output /dev/null --write-out '%{http_code}' --cookie "${2:-${cookie_jar}}" "http://127.0.0.1:$1/open-in-app/apps"
}
got="$(remote "${port}" desktopFiles/canOpen '{}')" || got="(call failed)"
[[ "${got}" == false ]] || fail "dsh-always-on: desktopFiles/canOpen returned ${got}, expected false (nativeOpen not off?)"
got="$(open_in_app "${port}")"
[[ "${got}" == 404 ]] || fail "dsh-always-on: GET /open-in-app/apps returned ${got}, expected 404 (open-in-app not disabled?)"
pass "dsh-always-on turns desktop opening off (desktopFiles/canOpen false, /open-in-app/apps 404)"
stock="dsh-augmented-smoke-stock-${suffix}"
stock_port="$(start "${stock}" --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 --env DSH_DESKTOP_ENABLED=0 --env DSH_ALWAYS_ON=0)"
wait_ready "${stock}" "${stock_port}"
# Its own cookie jar: cookies ignore the port, so this sign-in must not
# replace the main container's session.
curl --silent --max-time 15 --output /dev/null --cookie-jar "${stock_jar}" "http://127.0.0.1:${stock_port}/?token=${token}"
got="$(curl --silent --max-time 15 --output /dev/null --write-out '%{http_code}' --cookie "${stock_jar}" "http://127.0.0.1:${stock_port}/api/download.file")"
[[ "${got}" == 404 ]] || fail "DSH_ALWAYS_ON=0: GET /api/download.file returned ${got}, expected 404 (plugin still loaded?)"
got="$(open_in_app "${stock_port}" "${stock_jar}")"
[[ "${got}" == 200 ]] || fail "DSH_ALWAYS_ON=0: GET /open-in-app/apps returned ${got}, expected 200 (stock catalog not restored?)"
docker rm -f "${stock}" >/dev/null
pass "DSH_ALWAYS_ON=0 leaves DSH stock (dsh-always-on not loaded: /api/download.file 404; /open-in-app/apps 200)"

# Later `dsh plugin` operations must work against the seeded store (no
# ERR_PNPM_UNEXPECTED_STORE) - offline, so reinstall from the lockfile.
in_container "${main}" 'cd "$DSH_HOME/profiles/web" && dsh plugin --profile web install --offline --frozen-lockfile' >/dev/null 2>&1 \
  || fail "dsh plugin install --offline fails on the seeded profile"
pass "dsh plugin works against the seeded pnpm store"

if logged "${main}" -Eqi 'SANDBOX_UNAVAILABLE|failed to load plugin|plugin tree failed|incompatible'; then
  docker logs "${main}" >&2
  fail "dsh logged sandbox, plugin load or compatibility errors"
fi
pass "no sandbox / plugin errors in dsh logs"

# Enabling the disabled plugins (what the Plugins page does) must not break
# the host. Their failures are warnings (they ship off on purpose), the host
# staying up is not.
docker stop --time 60 "${main}" >/dev/null
docker run --rm --volume "${volume}:/home/node/.dsh" --entrypoint node "${image}" -e '
  const fs = require("node:fs"), f = "/home/node/.dsh/profiles/web/package.json"
  const m = JSON.parse(fs.readFileSync(f, "utf8"))
  for (const n of Object.keys(m.dependencies)) if (!m.dsh.profile.bundles.includes(n)) m.dsh.profile.bundles.push(n)
  fs.writeFileSync(f, JSON.stringify(m, null, 2) + "\n")'
restart_since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
docker start "${main}" >/dev/null
port="$(docker port "${main}" 3080/tcp | awk -F: 'NR == 1 { print $NF }')"
wait_ready "${main}" "${port}"
recent="$(logs --since "${restart_since}" "${main}")"
if grep -Eqi 'failed to load plugin|plugin tree failed|incompatible|error' <<<"${recent}"; then
  warn "with all plugins enabled, dsh logged errors (disabled-by-default plugins may be incompatible with dsh ${actual_dsh}):"
  grep -Ei 'failed|incompatible|error' <<<"${recent}" | head -n 20 >&2 || true
fi
pass "dsh web still boots with every bundled plugin enabled"

# dsh-oidc-login and dsh-github-login ship enabled but are inert until
# configured: no sign-in routes, and / keeps dsh's own 401 sign-in page.
code="$(curl --silent --max-time 15 --output /dev/null --write-out '%{http_code}' "http://127.0.0.1:${port}/auth/login")"
[[ "${code}" == 404 ]] || fail "unconfigured dsh-oidc-login: GET /auth/login returned ${code}, expected 404"
code="$(curl --silent --max-time 15 --output /dev/null --write-out '%{http_code}' "http://127.0.0.1:${port}/auth/github/login")"
[[ "${code}" == 404 ]] || fail "unconfigured dsh-github-login: GET /auth/github/login returned ${code}, expected 404"
gh_status="$(curl --silent --max-time 15 --write-out '\n%{http_code}' "http://127.0.0.1:${port}/auth/github/status")"
[[ "${gh_status##*$'\n'}" == 200 && "$(jq -r '.enabled' <<<"${gh_status%$'\n'*}")" == false ]] \
  || fail "unconfigured dsh-github-login: GET /auth/github/status returned '${gh_status}', expected 200 {\"enabled\":false}"
code="$(curl --silent --max-time 15 --output /dev/null --write-out '%{http_code}' --header 'Accept: text/html' --header 'Sec-Fetch-Mode: navigate' "http://127.0.0.1:${port}/")"
[[ "${code}" == 401 ]] || fail "unconfigured auth plugins: browser GET / returned ${code}, expected 401"
pass "dsh-github-login and dsh-oidc-login without configuration: inert, dsh's own sign-in only"

# Configured with an issuer that is down. The plugin must leave "/" to dsh:
# a route collision there stops dsh's remote login (QR, device pairing) from
# loading, so no entry may fail to activate, and a browser navigation gets
# dsh's own sign-in page (401). /auth/login answers 503 (issuer down), a forged
# callback 403, and the launch-token link still works. The public name is
# declared with --trusted-host: since dsh 0.2.3 the Host/Origin fence answers
# 403 to an undeclared authority on every route, anonymous ones included, so a
# deployment behind a name needs it (compose.yaml documents it).
oidc="dsh-augmented-smoke-oidc-${suffix}"
port="$(start "${oidc}" --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
  --env DSH_DESKTOP_ENABLED=0 \
  --env DSH_OIDC_ISSUER=https://127.0.0.1:9 --env DSH_OIDC_CLIENT_ID=dsh \
  --env DSH_OIDC_CLIENT_SECRET=smoke-secret --env DSH_OIDC_PUBLIC_URL=http://dsh.smoke.test \
  --env DSH_OIDC_ALLOWED_EMAILS=owner@example.com -- --trusted-host dsh.smoke.test)"
wait_ready "${oidc}" "${port}"
oidc_logs="$(docker logs "${oidc}" 2>&1)"
if grep -Eq 'did not activate|duplicate exact route' <<<"${oidc_logs}"; then
  grep -E -A2 'did not activate|duplicate exact route' <<<"${oidc_logs}" | head -n 10 >&2
  fail "dsh-oidc-login configured: an entry did not activate (route collision with dsh?)"
fi
oidc_get() { curl --silent --max-time 15 --output /dev/null --write-out '%{http_code}' --header 'Host: dsh.smoke.test' "$@"; }
page="$(curl --silent --max-time 15 --header 'Host: dsh.smoke.test' --header 'Accept: text/html' --header 'Sec-Fetch-Mode: navigate' --write-out '\n%{http_code}' "http://127.0.0.1:${port}/")"
code="${page##*$'\n'}"
[[ "${code}" == 401 && "${page}" == *dsh-device-pairing* ]] || fail "dsh-oidc-login: browser GET / gave ${code}, expected 401 with dsh's own sign-in page"
code="$(oidc_get "http://127.0.0.1:${port}/")"
[[ "${code}" == 401 ]] || fail "dsh-oidc-login: API-style GET / gave '${code}', expected 401"
code="$(oidc_get "http://127.0.0.1:${port}/pairing/client.js")"
[[ "${code}" == 200 ]] || fail "dsh-oidc-login: dsh's /pairing/client.js gave '${code}', expected 200 (remote login loaded)"
code="$(oidc_get "http://127.0.0.1:${port}/auth/login")"
[[ "${code}" == 503 ]] || fail "dsh-oidc-login: /auth/login with the issuer down gave '${code}', expected 503"
code="$(oidc_get "http://127.0.0.1:${port}/auth/callback?state=forged&code=x")"
[[ "${code}" == 403 ]] || fail "dsh-oidc-login: forged callback gave '${code}', expected 403"
token="$(sed -n 's#^dsh web: http://[^/]*/?token=\([^ ]*\).*#\1#p' <<<"${oidc_logs}" | tail -n1)"
code="$(oidc_get "http://127.0.0.1:${port}/?token=${token}")"
[[ "${code}" == 303 ]] || fail "dsh-oidc-login: token link gave '${code}', expected 303"
pass "dsh-oidc-login configured: all entries active, / is dsh's sign-in (401), pairing 200, provider-down 503, forged callback 403, token link 303"

# A real OIDC sign-in, end to end: scripts/smoke-oidc.mjs runs a mock OpenID
# Provider on the container's loopback (dsh-oidc-login accepts an http: issuer
# only there) and walks the browser flow against dsh under its public name,
# reading the client secret from a Docker-secret-style file
# (DSH_OIDC_CLIENT_SECRET_FILE, as compose.pocket-id.yaml does).
# Superagent variant: the OIDC session must also be an owner for the panel API
# on a reverse-proxy name (DSH_SUPERAGENT_TRUSTED_HOSTS), with a bad Origin or
# Host refused. This public URL is plain HTTP, so the panel host is listed with
# http:// (a bare host matches only an https:// Origin). Pocket ID itself is
# passkey-only (WebAuthn) and is not driven.
oidc_live="dsh-augmented-smoke-oidc-live-${suffix}"
oidc_provider_port=39999
oidc_secret_file="$(make_tmp dsh-augmented-smoke-oidc-secret)"
printf '%s\n' 'smoke-secret' > "${oidc_secret_file}"
chmod 0644 "${oidc_secret_file}"
port="$(start "${oidc_live}" --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
  --env DSH_DESKTOP_ENABLED=0 \
  --volume "${oidc_secret_file}:/run/secrets/dsh_oidc_client_secret:ro" \
  --env DSH_OIDC_ISSUER="http://127.0.0.1:${oidc_provider_port}" --env DSH_OIDC_CLIENT_ID=dsh \
  --env DSH_OIDC_CLIENT_SECRET_FILE=/run/secrets/dsh_oidc_client_secret --env DSH_OIDC_PUBLIC_URL=http://dsh.smoke.test \
  --env DSH_OIDC_ALLOWED_EMAILS=owner@example.com --env DSH_SUPERAGENT_TRUSTED_HOSTS=http://dsh.smoke.test \
  -- --trusted-host dsh.smoke.test)"
wait_ready "${oidc_live}" "${port}"
[[ "${variant}" != superagent ]] || superagent_ready "${oidc_live}" "${port}"
docker exec -i --env OIDC_PROVIDER_PORT="${oidc_provider_port}" --env OIDC_PUBLIC_HOST=dsh.smoke.test \
  --env OIDC_CLIENT_SECRET=smoke-secret --env OIDC_ALLOWED_EMAIL=owner@example.com \
  --env SUPERAGENT="$([[ "${variant}" == superagent ]] && echo 1 || echo 0)" \
  "${oidc_live}" node --input-type=module - <"${root}/scripts/smoke-oidc.mjs" \
  || { logs "${oidc_live}" | grep -E 'oidc-login|superagent|orchestrator' | tail -n 20 >&2; fail "OIDC sign-in end to end failed (see the ok lines above)"; }
pass "dsh-oidc-login: real OIDC sign-in via CLIENT_SECRET_FILE, cross-site callback, unverified refusal, logout$([[ "${variant}" != superagent ]] || echo ", Superagent owner")"

# A real "Login with GitHub" sign-in, end to end: scripts/smoke-github-login.mjs
# runs a mock GitHub OAuth + REST API server on the container's loopback
# (dsh-github-login accepts http: web/api URLs only on loopback) and walks the
# PKCE flow under an https: publicUrl (exercising __Host- + Secure cookies),
# reading the client secret from DSH_GITHUB_AUTH_CLIENT_SECRET_FILE.
# Superagent variant: the GitHub session must also be an owner for the panel API
# on DSH_SUPERAGENT_TRUSTED_HOSTS.
gh_live="dsh-augmented-smoke-github-live-${suffix}"
gh_mock_port=39998
gh_secret_file="$(make_tmp dsh-augmented-smoke-github-secret)"
printf '%s\n' 'smoke-github-secret' > "${gh_secret_file}"
chmod 0644 "${gh_secret_file}"
port="$(start "${gh_live}" --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
  --env DSH_DESKTOP_ENABLED=0 \
  --volume "${gh_secret_file}:/run/secrets/dsh_github_client_secret:ro" \
  --env DSH_GITHUB_AUTH_CLIENT_ID=Iv1.smoke \
  --env DSH_GITHUB_AUTH_CLIENT_SECRET_FILE=/run/secrets/dsh_github_client_secret \
  --env DSH_GITHUB_AUTH_PUBLIC_URL=https://dsh.smoke.test \
  --env DSH_GITHUB_AUTH_ALLOWED_USERS=OctoCat:1 \
  --env DSH_GITHUB_AUTH_WEB_URL="http://127.0.0.1:${gh_mock_port}" \
  --env DSH_GITHUB_AUTH_API_URL="http://127.0.0.1:${gh_mock_port}" \
  --env DSH_SUPERAGENT_TRUSTED_HOSTS=dsh.smoke.test \
  -- --trusted-host dsh.smoke.test)"
wait_ready "${gh_live}" "${port}"
[[ "${variant}" != superagent ]] || superagent_ready "${gh_live}" "${port}"
gh_logs="$(docker logs "${gh_live}" 2>&1)"
if grep -Eq 'did not activate|duplicate exact route' <<<"${gh_logs}"; then
  grep -E -A2 'did not activate|duplicate exact route' <<<"${gh_logs}" | head -n 10 >&2
  fail "dsh-github-login configured: an entry did not activate (route collision with dsh?)"
fi
gh_token="$(sed -n 's#^dsh web: http://[^/]*/?token=\([^ ]*\).*#\1#p' <<<"${gh_logs}" | tail -n1)"
code="$(curl --silent --max-time 15 --output /dev/null --write-out '%{http_code}' --header 'Host: dsh.smoke.test' "http://127.0.0.1:${port}/?token=${gh_token}")"
[[ "${code}" == 303 ]] || fail "dsh-github-login: native token link gave '${code}', expected 303"
docker exec -i --env GITHUB_MOCK_PORT="${gh_mock_port}" --env GITHUB_PUBLIC_HOST=dsh.smoke.test \
  --env GITHUB_CLIENT_ID=Iv1.smoke --env GITHUB_CLIENT_SECRET=smoke-github-secret \
  --env GITHUB_ALLOWED_LOGIN=octocat --env GITHUB_ALLOWED_ID=1 \
  --env SUPERAGENT="$([[ "${variant}" == superagent ]] && echo 1 || echo 0)" \
  "${gh_live}" node --input-type=module - <"${root}/scripts/smoke-github-login.mjs" \
  || { logs "${gh_live}" | grep -E 'github-login|superagent|orchestrator' | tail -n 20 >&2; fail "GitHub login end to end failed (see the ok lines above)"; }
pass "dsh-github-login: real GitHub OAuth+PKCE via CLIENT_SECRET_FILE, __Host- cookies, id pinning, POST logout, native token 303$([[ "${variant}" != superagent ]] || echo ", Superagent owner")"

# --- 9. runtime: bind-mount-like empty home, and an existing profile --------
empty="dsh-augmented-smoke-empty-${suffix}"
port="$(start "${empty}" --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 --env DSH_DESKTOP_ENABLED=0)"
wait_ready "${empty}" "${port}"
logged "${empty}" -q 'augmented: seeded' || fail "entrypoint did not seed an empty (non-volume) Harness home"
want_headless_agents="$([[ "${variant}" == superagent ]] && echo /opt/deepseek-harness-augmented/agents || echo /opt/deepseek-harness-augmented/agents-headless)"
in_container "${empty}" "
  found=0
  for f in /proc/[0-9]*/environ; do
    [ -r \"\$f\" ] || continue
    if tr '\\0' '\\n' < \"\$f\" | grep -qx 'DSH_AGENTS_HOME=${want_headless_agents}'; then
      found=1
      break
    fi
  done
  test \"\$found\" = 1
" || fail "DSH_DESKTOP_ENABLED=0 did not point DSH_AGENTS_HOME at ${want_headless_agents}"
docker stop --time 60 "${empty}" >/dev/null
pass "empty bind-mount-like Harness home gets seeded; DSH_DESKTOP_ENABLED=0 serves headless AGENTS.md"

# Browser sidecar CDP URL: when DSH_DESKTOP_ENABLED=0 and DSH_BROWSER_CDP_URL
# is set, augmented-entrypoint generates a read-only AGENTS.md advertising that
# CDP URL (and no local browser/noVNC). Malformed URLs fail closed, and an
# explicit user DSH_AGENTS_HOME override is never replaced.
cdp_c="dsh-augmented-smoke-cdp-${suffix}"
cdp_url="ws://browser:8787/devtools/browser"
cdp_port="$(start "${cdp_c}" --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
  --env DSH_DESKTOP_ENABLED=0 --env DSH_BROWSER_CDP_URL="${cdp_url}")"
wait_ready "${cdp_c}" "${cdp_port}"
if [[ "${variant}" == superagent ]]; then cdp_has_chromium=0; else cdp_has_chromium=1; fi
# Each assertion is its own `if`: under errexit a failing `! cmd`, or a non-final
# member of an `&&` list, would not stop the script.
in_container "${cdp_c}" '
  agents_dir=/tmp/dsh-augmented-agents
  # Some processes (this shell) carry the original image environment: look
  # for the one dsh runs with.
  found=0
  for f in /proc/[0-9]*/environ; do
    [ -r "$f" ] || continue
    if tr "\0" "\n" < "$f" | grep -qx "DSH_AGENTS_HOME=${agents_dir}"; then found=1; break; fi
  done
  if [ "${found}" != 1 ]; then echo "no process runs with DSH_AGENTS_HOME=${agents_dir}" >&2; exit 1; fi
  test -f "${agents_dir}/AGENTS.md"
  test "$(stat -c %a "${agents_dir}/AGENTS.md")" = 444
  grep -qF "## Browser sidecar" "${agents_dir}/AGENTS.md"
  grep -qF "connectOverCDP(\"'"${cdp_url}"'\")" "${agents_dir}/AGENTS.md"
  grep -qF "connect_over_cdp(\"'"${cdp_url}"'\")" "${agents_dir}/AGENTS.md"
  grep -qF "0.0.0.0" "${agents_dir}/AGENTS.md"
  grep -qF "allowedDevOrigins" "${agents_dir}/AGENTS.md"
  if grep -qF "127.0.0.1:9222" "${agents_dir}/AGENTS.md"; then echo "local CDP endpoint advertised" >&2; exit 1; fi
  if grep -qF "noVNC" "${agents_dir}/AGENTS.md"; then echo "noVNC advertised" >&2; exit 1; fi
  if grep -qF "Host\` header" "${agents_dir}/AGENTS.md"; then echo "Host-header hint on a ws:// URL" >&2; exit 1; fi
  if [ "'"${cdp_has_chromium}"'" = 1 ]; then
    grep -qF "chromium-docker" "${agents_dir}/AGENTS.md"
  elif grep -qF "chromium-docker" "${agents_dir}/AGENTS.md"; then
    echo "chromium-docker advertised on an image without Chromium" >&2; exit 1
  fi
' || fail "DSH_BROWSER_CDP_URL did not generate the read-only sidecar AGENTS.md for dsh"
docker stop --time 60 "${cdp_c}" >/dev/null
cdp_bad="dsh-augmented-smoke-cdp-bad-${suffix}"; containers+=("${cdp_bad}")
docker run --name "${cdp_bad}" "${hardening[@]}" --shm-size 1g \
  --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
  --env DSH_DESKTOP_ENABLED=0 --env DSH_BROWSER_CDP_URL='ftp://bad.example' \
  "${image}" true >/dev/null 2>&1 \
  && fail "container started despite invalid DSH_BROWSER_CDP_URL"
logged "${cdp_bad}" -qF 'augmented: invalid DSH_BROWSER_CDP_URL' \
  || { logs "${cdp_bad}" >&2; fail "no 'invalid DSH_BROWSER_CDP_URL' message"; }
cdp_custom="dsh-augmented-smoke-cdp-custom-${suffix}"
cdp_custom_port="$(start "${cdp_custom}" --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
  --env DSH_DESKTOP_ENABLED=0 --env DSH_BROWSER_CDP_URL="${cdp_url}" \
  --env DSH_AGENTS_HOME=/workspace/custom-agents)"
wait_ready "${cdp_custom}" "${cdp_custom_port}"
in_container "${cdp_custom}" '
  found=0
  for f in /proc/[0-9]*/environ; do
    [ -r "$f" ] || continue
    if tr "\0" "\n" < "$f" | grep -qx "DSH_AGENTS_HOME=/workspace/custom-agents"; then
      found=1
      break
    fi
  done
  test "$found" = 1
' || fail "custom DSH_AGENTS_HOME was overwritten by DSH_BROWSER_CDP_URL"
docker stop --time 60 "${cdp_custom}" >/dev/null
if [[ "${variant}" == superagent ]]; then
  cdp_fr="dsh-augmented-smoke-cdp-friction-${suffix}"
  cdp_fr_port="$(start "${cdp_fr}" --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 \
    --env DSH_DESKTOP_ENABLED=0 --env DSH_BROWSER_CDP_URL="http://browser:9222" \
    --env DSH_SUPERAGENT_FRICTION_LOGS=1)"
  wait_ready "${cdp_fr}" "${cdp_fr_port}"
  in_container "${cdp_fr}" '
    f=/tmp/dsh-augmented-agents/AGENTS.md
    grep -qF "## Friction logs" "$f"
    grep -qF "## Browser sidecar" "$f"
    grep -qF "resolve the host name to an IP address" "$f"
    if grep -qF "chromium-docker" "$f"; then echo "chromium-docker advertised" >&2; exit 1; fi
  ' || fail "friction-log mode and DSH_BROWSER_CDP_URL do not compose into one AGENTS.md"
  docker stop --time 60 "${cdp_fr}" >/dev/null
fi
pass "DSH_BROWSER_CDP_URL: generates read-only sidecar AGENTS.md, rejects invalid URLs, respects custom DSH_AGENTS_HOME"

# A relocated Harness home (docs/install.md: DSH_HOME on a volume of your own, e.g.
# for another uid): the seed still boots there, and later `dsh plugin`
# operations work. That needs the seeded store pin moved to the new home,
# and, superagent variant, the dsh-superagent link that holds at any depth.
relocated="dsh-augmented-smoke-relocated-${suffix}"
port="$(start "${relocated}" --tmpfs /data/a/dsh:rw,nosuid,nodev,size=256m,uid=1000,gid=1000 --env DSH_DESKTOP_ENABLED=0 --env DSH_HOME=/data/a/dsh)"
wait_ready "${relocated}" "${port}"
logged "${relocated}" -q 'augmented: seeded /data/a/dsh/profiles/web' || fail "a relocated DSH_HOME was not seeded"
if logged "${relocated}" -Eq 'did not activate|cannot resolve profile bundle'; then
  logs "${relocated}" | grep -E 'did not activate|cannot resolve profile bundle' >&2; fail "a relocated DSH_HOME does not load the seeded plugins"
fi
in_container "${relocated}" 'grep -qx "storeDir: /data/a/dsh/pnpm-store" "$DSH_HOME/profiles/web/pnpm-workspace.yaml"' \
  || fail "the relocated seed still pins the pnpm store of /home/node/.dsh"
in_container "${relocated}" 'cd "$DSH_HOME/profiles/web" && dsh plugin --profile web install --offline --frozen-lockfile' >/dev/null 2>&1 \
  || fail "dsh plugin install --offline fails on a relocated DSH_HOME"
# A later add (what the Plugins page does) of a package already in the seeded
# store: pnpm re-resolves the whole profile, links included. Prefer-offline:
# the image has the tarball in its store but no registry metadata cache.
in_container "${relocated}" 'cd "$DSH_HOME/profiles/web" && dsh plugin --profile web add --prefer-offline --ignore-scripts @louisremi/dsh-oidc-login@'"$(plugin_version @louisremi/dsh-oidc-login)" >/dev/null 2>&1 \
  || fail "dsh plugin add fails on a relocated DSH_HOME"
in_container "${relocated}" 'cd "$DSH_HOME/profiles/web" && dsh plugin --profile web add --prefer-offline --ignore-scripts @louisremi/dsh-github-login@'"$(plugin_version @louisremi/dsh-github-login)" >/dev/null 2>&1 \
  || fail "dsh plugin add of dsh-github-login fails on a relocated DSH_HOME"
if [[ "${variant}" == superagent ]]; then
  in_container "${relocated}" "test \"\$(readlink -f \"\$DSH_HOME/profiles/web/node_modules/dsh-superagent\")\" = '${superagent_dir}'" \
    || fail "superagent: after dsh plugin install/add in a relocated DSH_HOME, dsh-superagent no longer links to ${superagent_dir}"
  superagent_ready "${relocated}" "${port}"
fi
docker stop --time 60 "${relocated}" >/dev/null
pass "relocated DSH_HOME: seeded, plugins load, dsh plugin install and add work$([[ "${variant}" != superagent ]] || echo ", dsh-superagent stays linked and served")"

# Running as an unmapped UID (docs/install.md: Unraid `user: "99:100"`): no /etc/passwd
# entry, relocated DSH_HOME, SHELL=/bin/bash. Both entrypoint seeding and
# BASH_ENV must work cleanly.
unmapped="dsh-augmented-smoke-uid99-${suffix}"
port="$(start "${unmapped}" --user 99:100 \
  --tmpfs /data/u99/dsh:rw,nosuid,nodev,size=256m,uid=99,gid=100 \
  --tmpfs /data/u99/ws:rw,nosuid,nodev,size=256m,uid=99,gid=100 \
  --env DSH_DESKTOP_ENABLED=0 --env HOME=/data/u99/ws --env DSH_HOME=/data/u99/dsh \
  --env SHELL=/bin/bash)"
wait_ready "${unmapped}" "${port}"
logged "${unmapped}" -q 'augmented: seeded /data/u99/dsh/profiles/web' || fail "unmapped UID 99:100 did not seed relocated DSH_HOME"
in_container "${unmapped}" 'mkdir -p /data/u99/ws/u99-proj && cd /data/u99/ws/u99-proj && test "$(bash -c "echo \$TMPDIR")" = /data/u99/ws/u99-proj/.tmp' \
  || fail "BASH_ENV failed under unmapped UID 99:100"
docker stop --time 60 "${unmapped}" >/dev/null
pass "unmapped UID 99:100 (Unraid recipe): relocated DSH_HOME seeded, dsh web boots, BASH_ENV sets TMPDIR"

oldvol="dsh-augmented-smoke-old-${suffix}"; volumes+=("${oldvol}")
docker volume create "${oldvol}" >/dev/null
docker run --rm --volume "${oldvol}:/home/node/.dsh" --entrypoint sh "${image}" -ec '
  mkdir -p /home/node/.dsh/profiles/web
  printf "%s\n" "{\"name\":\"dsh-profile-web\",\"private\":true,\"dependencies\":{\"@louisremi/dsh-always-on\":\"0.7.0\"},\"dsh\":{\"profile\":{\"bundles\":[\"@deepseek-ai/dsh-base\",\"@deepseek-ai/dsh-web-app\"]}}}" \
    > /home/node/.dsh/profiles/web/package.json
  printf "[]\n" > /home/node/.dsh/profiles/web/cordis.patch.yml'
old="dsh-augmented-smoke-oldprofile-${suffix}"
if [[ "${variant}" == superagent ]]; then
  # That profile does not enable dsh-superagent: another Harness's home. The
  # superagent image refuses to start on it (even with seeding switched off)
  # and leaves it untouched.
  for seed_setting in 1 0; do
    refused="${old}-seed${seed_setting}"; containers+=("${refused}")
    docker run --name "${refused}" "${hardening[@]}" --shm-size 1g --volume "${oldvol}:/home/node/.dsh" \
      --env DSH_AUGMENTED_SEED="${seed_setting}" "${image}" >/dev/null 2>&1 \
      && fail "superagent: started on an existing profile that does not enable dsh-superagent (DSH_AUGMENTED_SEED=${seed_setting})"
    logged "${refused}" -q 'augmented: refusing to start: this is the superagent image' \
      || { logs "${refused}" >&2; fail "superagent: no refusal message for a profile that does not enable it (DSH_AUGMENTED_SEED=${seed_setting})"; }
  done
  docker run --rm --volume "${oldvol}:/home/node/.dsh" --entrypoint sh "${image}" -ec \
    '! test -e "$DSH_HOME/state/superagent" && ! grep -q dsh-superagent "$DSH_HOME/profiles/web/package.json" && ! test -e "$DSH_HOME/pnpm-store"' \
    || fail "superagent: the refused home was modified"
  pass "superagent: refuses to start on another Harness's home (a profile without the plugin), with or without seeding, and leaves it untouched"
else
  port="$(start "${old}" --volume "${oldvol}:/home/node/.dsh" --env DSH_DESKTOP_ENABLED=0)"
  wait_ready "${old}" "${port}"
  logged "${old}" -q 'augmented: this image bundles @louisremi/dsh-github-login' || fail "no hint for an existing profile without dsh-github-login"
  logged "${old}" -q 'augmented: this image bundles @louisremi/dsh-oidc-login' || fail "no hint for an existing profile without the plugins"
  logged "${old}" -q 'augmented: this image runs the @louisremi/dsh-always-on bundled by upstream' \
    || fail "no hint for an existing profile that still has its own dsh-always-on (seeded by an older image)"
  ! logged "${old}" -q 'augmented: seeded' || fail "entrypoint overwrote an existing profile"
  in_container "${old}" '! grep -q dsh-oidc-login "$DSH_HOME/profiles/web/package.json" && ! grep -q dsh-github-login "$DSH_HOME/profiles/web/package.json" && grep -q "\"@louisremi/dsh-always-on\":\"0.7.0\"" "$DSH_HOME/profiles/web/package.json" && ! test -e "$DSH_HOME/pnpm-store"' || fail "existing profile was modified"
  pass "existing profile left untouched, missing plugins and its stale dsh-always-on reported"
fi

echo "smoke test passed for ${image} (${variant})"
