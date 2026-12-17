#!/usr/bin/env bash
# Fast checks that need no Docker daemon. Run by CI (validate job); run it
# yourself before every push. Missing optional linters are reported, not
# fatal, so the script also works on a bare workstation.
#
#   scripts/static-check.sh [--online] [--strict]
#
# --online additionally resolves the npm lockfile and Python wheels against
# the registries for both target architectures (slower, needs network).
# --strict treats missing linters / yq as failures rather than skips (used by CI).
set -uo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "${root}" || exit 2
# shellcheck source=scripts/base-pin.sh
. "${root}/scripts/base-pin.sh"
online=0
strict=0
for arg in "$@"; do
  case "${arg}" in
    --online) online=1 ;;
    --strict) strict=1 ;;
    *) echo "usage: static-check.sh [--online] [--strict]" >&2; exit 2 ;;
  esac
done
failures=0

step() { printf '\n== %s\n' "$1"; }
ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1" >&2; failures=$((failures + 1)); }
skip() { printf 'skip %s\n' "$1"; }
skip_or_strict() { if (( strict )); then bad "$1 (required under --strict)"; else skip "$1"; fi; }
# check "<description>" cmd args...  -> ok/FAIL depending on the command's status
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }

step "patch guards in Dockerfile"
# bubblewrap comes from upstream's -bwrap.N base variant; the Dockerfile must
# only assert it (never install it) and keep the sandbox-chain guard.
bwrap_contract() {
  # Join backslash continuations (and drop comments) so a multi-line
  # `apt-get install \ bubblewrap \ ...` cannot slip past the negative check.
  local joined
  joined="$(awk '{ sub(/#.*/, "") } /\\$/ { printf "%s ", substr($0, 1, length($0)-1); next } { print }' Dockerfile)"
  grep -qF "grep -Eq 'linux: \\[\"bwrap\"'" Dockerfile \
    && grep -qF 'if [ "${base_variant}" = bwrap ]; then' Dockerfile \
    && grep -qF 'base_variant="${VARIANT}"; [ "${VARIANT}" != superagent ] || base_variant=bwrap' Dockerfile \
    && grep -qF 'command -v bwrap' Dockerfile \
    && grep -qF 'test ! -u "${bwrap}"' Dockerfile \
    && grep -qF 'PATCH GUARD: base image bwrap is setuid' Dockerfile \
    && grep -qF 'test -x "${bwrap}"' Dockerfile \
    && ! grep -Eq 'apt-get install[^;&|]*bubblewrap' <<<"${joined}" \
    && ! grep -Eq 'chmod [^;&|]*u\+s' <<<"${joined}"
}
lax_patch() {
  grep -qF 's/HttpOnly; SameSite=Strict/HttpOnly; SameSite=Lax/' Dockerfile \
    && grep -qF "grep -q 'HttpOnly; SameSite=Lax'" Dockerfile
}
fence_patch() {
  grep -qxF 'COPY scripts/patch-dsh-fence.mjs scripts/test-dsh-fence.mjs /usr/local/lib/deepseek-harness-augmented/' Dockerfile \
    && grep -qF 'f="${DSH_MODULES}/dsh-client-connection/lib/index.js"' Dockerfile \
    && grep -qF 'node /usr/local/lib/deepseek-harness-augmented/test-dsh-fence.mjs "$f"' Dockerfile \
    && grep -qF 'node /usr/local/lib/deepseek-harness-augmented/patch-dsh-fence.mjs "$f"' Dockerfile \
    && grep -qF "grep -c 'deepseek-harness-augmented: cross-site page loads'" Dockerfile \
    && grep -qF 'PATCH GUARD:' scripts/patch-dsh-fence.mjs
}
tool_jobs_patch() {
  grep -qxF 'COPY scripts/patch-dsh-tool-jobs.mjs scripts/test-dsh-tool-jobs.mjs /usr/local/lib/deepseek-harness-augmented/' Dockerfile \
    && grep -qF 'f="${DSH_MODULES}/dsh-tool-jobs/lib/index.js"' Dockerfile \
    && grep -qF 'node /usr/local/lib/deepseek-harness-augmented/test-dsh-tool-jobs.mjs "$f"' Dockerfile \
    && grep -qF 'node /usr/local/lib/deepseek-harness-augmented/patch-dsh-tool-jobs.mjs "$f"' Dockerfile \
    && grep -qF "grep -c 'deepseek-harness-augmented: job_output wait visibility'" Dockerfile \
    && grep -qF 'PATCH GUARD:' scripts/patch-dsh-tool-jobs.mjs
}
agents_home() {
  local tmp rc=0
  grep -qF "grep -q '\"DSH_AGENTS_HOME\"'" Dockerfile \
    && grep -qE '^    DSH_AGENTS_HOME=/opt/deepseek-harness-augmented/agents \\$' Dockerfile \
    && grep -qxF 'COPY scripts/augmented-render-agents.mjs /usr/local/lib/deepseek-harness-augmented/augmented-render-agents.mjs' Dockerfile \
    && test -s agents/AGENTS.md || return 1
  tmp="$(mktemp -d)"
  node scripts/augmented-render-agents.mjs agents/AGENTS.md "${tmp}/desktop.md" --desktop \
    && node scripts/augmented-render-agents.mjs agents/AGENTS.md "${tmp}/headless.md" --headless \
    && node scripts/augmented-render-agents.mjs agents/AGENTS.md "${tmp}/nobrowser.md" --nobrowser \
    || rc=1
  rm -rf "${tmp}"
  return "${rc}"
}
bash_env() {
  grep -qxF 'ARG BASH_ENV_SCRIPT=/opt/deepseek-harness-augmented/augmented-bash-env' Dockerfile \
    && grep -qxF 'COPY scripts/augmented-bash-env ${BASH_ENV_SCRIPT}' Dockerfile \
    && grep -qxF '    BASH_ENV=${BASH_ENV_SCRIPT}' Dockerfile \
    && grep -qF 'bash -n "${BASH_ENV}"' Dockerfile \
    && ! grep -Eq '^[^#]*TMPDIR' compose.yaml compose.bwrap.yaml
}
copy_sources_in_context() {
  # .dockerignore is an allow-list: a COPY source missing from it fails every build.
  local src rc=0
  while read -r src; do
    grep -qxF "!${src}" .dockerignore || { echo "  COPY source ${src} is not allowed in .dockerignore" >&2; rc=1; }
  done < <(awk '/^COPY / && !/ --from=/ { for (i = 2; i < NF; i++) if ($i !~ /^--/) print $i }' Dockerfile)
  return "${rc}"
}
check "bubblewrap contract assertion (bwrap variant) + sandbox-chain guard present, no local install, no setuid" bwrap_contract
check "SameSite=Lax patch + guard present" lax_patch
check "cross-site page-load patch: test, then guarded patch, of dsh-client-connection" fence_patch
check "job_output wait-visibility patch: test, then guarded patch, of dsh-tool-jobs" tool_jobs_patch
if command -v node >/dev/null; then
  check "model-facing AGENTS.md wired through DSH_AGENTS_HOME (with guard) and rendered in all three modes" agents_home
else
  skip_or_strict "node not installed (model-facing AGENTS.md wiring and render check)"
fi
check "BASH_ENV script baked, wired and syntax-checked in the build; compose sets no TMPDIR" bash_env
check "every COPY source is allowed by the .dockerignore allow-list" copy_sources_in_context
superagent_build() {
  # The superagent variant builds our fork from a checksummed commit with its
  # own lockfile and tests, ships it enabled through the seed profile, and
  # every other variant asserts it does not contain it.
  local rev sha
  rev="$(sed -n 's/^ARG SUPERAGENT_REVISION=//p' Dockerfile)"
  sha="$(sed -n 's/^ARG SUPERAGENT_SHA256=//p' Dockerfile)"
  [[ "${rev}" =~ ^[0-9a-f]{40}$ ]] || { echo "  SUPERAGENT_REVISION must be a 40-hex commit, got '${rev}'" >&2; return 1; }
  [[ "${sha}" =~ ^[0-9a-f]{64}$ ]] || { echo "  SUPERAGENT_SHA256 must be a sha256, got '${sha}'" >&2; return 1; }
  grep -B1 -E '^ARG SUPERAGENT_REVISION=' Dockerfile \
    | grep -qxF '# renovate-git-refs: depName=dsh-superagent packageName=https://github.com/louisremi/dsh-superagent-prototype branch=augmented' \
    || { echo "  SUPERAGENT_REVISION lacks its renovate annotation (git-refs, branch augmented)" >&2; return 1; }
  if ! { grep -qF 'https://codeload.github.com/louisremi/dsh-superagent-prototype/tar.gz/${SUPERAGENT_REVISION}' Dockerfile \
    && grep -qF 'echo "${SUPERAGENT_SHA256}  /tmp/superagent.tar.gz" | sha256sum --check --strict -' Dockerfile \
    && grep -qF 'corepack pnpm install --frozen-lockfile --ignore-scripts;' Dockerfile \
    && grep -qF 'corepack pnpm exec vitest run' Dockerfile \
    && grep -qxF 'FROM base-bwrap AS base-superagent' Dockerfile \
    && grep -qxF 'FROM superagent-build AS superagent-for-superagent' Dockerfile \
    && grep -qF 'SUPERAGENT GUARD: VARIANT=${VARIANT} must not contain the superagent plugin' Dockerfile \
    && grep -qF 'SUPERAGENT GUARD: ${b} still present in superagent image' Dockerfile \
    && grep -qF 'ENV DSH_DESKTOP_ENABLED=0' Dockerfile \
    && grep -qF 'CHROMIUM_FLAVOR=none' Dockerfile \
    && grep -qF '[ "${VARIANT}" != superagent ] || set -- --superagent "${SUPERAGENT_PLUGIN_DIR}";' Dockerfile \
    && grep -qxF 'ARG SUPERAGENT_PLUGIN_DIR=/opt/dsh-superagent' Dockerfile \
    && grep -qxF 'ARG SUPERAGENT_DEFAULTS_DIR=/opt/deepseek-harness-augmented/superagent' Dockerfile \
    && grep -qF '/opt/deepseek-harness-augmented/dsh-plugins.json "$@";' Dockerfile \
    && ! grep -q 'dsh-superagent' tools/dsh-plugins/package.json; }; then
    echo "  superagent build steps changed (checksummed source, frozen lockfile, tests, bwrap base, guard, seed profile)" >&2; return 1
  fi
  local v
  for v in default bwrap ungoogled; do
    grep -qxF "FROM superagent-none AS superagent-for-${v}" Dockerfile || { echo "  ${v} must take the empty superagent stage" >&2; return 1; }
  done
  # A stage that declares an ARG makes all its later RUN steps depend on it:
  # declared in the shared final stage, a fork bump would invalidate the
  # apt/tools/seed cache of every variant. Only the builder stage and the
  # label-only last stage of the superagent variant may use them.
  local misplaced
  misplaced="$(awk '
    toupper($1) == "FROM" { stage = (toupper($(NF-1)) == "AS") ? $NF : "(unnamed: " $2 ")"; next }
    toupper($1) == "ARG" && $2 ~ /^SUPERAGENT_(REVISION|SHA256)(=|$)/ && stage != "" && stage != "superagent-build" && stage != "labels-superagent" {
      print "    line " NR ": " $0 " (stage " stage ")"
    }' Dockerfile)"
  if [[ -n "${misplaced}" ]]; then
    echo "  ARG SUPERAGENT_REVISION/SUPERAGENT_SHA256 may only be declared globally, in superagent-build and in labels-superagent;" >&2
    echo "  in any other stage a fork bump invalidates the build cache of every later step of every variant:" >&2
    echo "${misplaced}" >&2; return 1
  fi
}
superagent_paths_agree() {
  # The entrypoint and write-manifest.sh run in the image without the
  # Dockerfile's ARGs: they name the same paths literally.
  local plugin defaults
  plugin="$(sed -n 's/^ARG SUPERAGENT_PLUGIN_DIR=//p' Dockerfile)"
  defaults="$(sed -n 's/^ARG SUPERAGENT_DEFAULTS_DIR=//p' Dockerfile)"
  if ! { grep -qxF "superagent_defaults=${defaults}/orchestrator.sqlite" scripts/augmented-entrypoint \
    && grep -qxF "superagent_seed_cli=${plugin}/lib/seed.js" scripts/augmented-entrypoint \
    && grep -qF "link:${plugin}," scripts/augmented-entrypoint \
    && grep -qF 'test -f "${SUPERAGENT_PLUGIN_DIR}/lib/seed.js";' Dockerfile \
    && grep -qF "[[ -f ${defaults}/source.txt ]]" scripts/write-manifest.sh; }; then
    echo "  augmented-entrypoint, Dockerfile or write-manifest.sh no longer name ${plugin} / ${defaults} (ARG SUPERAGENT_PLUGIN_DIR / SUPERAGENT_DEFAULTS_DIR)" >&2; return 1
  fi
}
check "superagent paths: entrypoint and write-manifest.sh match the Dockerfile ARGs" superagent_paths_agree
check "superagent variant: fork commit + tarball sha256 pinned, built with its lockfile and tests, only in that variant" superagent_build

step "base image pins"
base_pins() {
  local rc=0 v line tag release="" pre='[0-9]+\.[0-9]+\.[0-9]+(-(alpha|beta|rc)\.[0-9]+)?-r[0-9]+'
  declare -A suffix=([DEFAULT]='' [BWRAP]='-bwrap\.[0-9]+' [UNGOOGLED]='-ungoogled\.[0-9]+')
  [[ "$(grep -cE '^ARG BASE_[A-Z]+=' Dockerfile)" == 3 ]] || { echo "  expected exactly three ARG BASE_* pins" >&2; rc=1; }
  for v in DEFAULT BWRAP UNGOOGLED; do
    line="$(grep -E "^ARG BASE_${v}=" Dockerfile || true)"
    if ! grep -Eq "^ARG BASE_${v}=docker\.io/runzhliu/deepseek-harness:${pre}${suffix[${v}]}@sha256:[0-9a-f]{64}$" <<<"${line}"; then
      echo "  BASE_${v} must be docker.io/runzhliu/deepseek-harness:<X.Y.Z[-pre.N]-rN>${suffix[${v}]//\\/}@sha256:<digest>" >&2; rc=1; continue
    fi
    grep -B1 -E "^ARG BASE_${v}=" Dockerfile | grep -qE "^# renovate: datasource=docker depName=upstream-${v,,} packageName=runzhliu/deepseek-harness$" \
      || { echo "  BASE_${v} lacks its renovate annotation" >&2; rc=1; }
    tag="$(sed -E 's/^ARG BASE_[A-Z]+=[^:]+:([^@]+)@.*/\1/' <<<"${line}")"
    tag="$(grep -oE "^${pre}" <<<"${tag}")"
    if [[ -z "${release}" ]]; then release="${tag}"
    elif [[ "${tag}" != "${release}" ]]; then echo "  BASE_${v} is upstream release ${tag}, BASE_DEFAULT is ${release}: all variants must share one" >&2; rc=1; fi
  done
  if grep -E '^ARG BASE_' Dockerfile | grep -Eq -- '-market\.|:latest'; then echo "  never the -market variant or latest" >&2; rc=1; fi
  return "${rc}"
}
check "three upstream bases (default, -bwrap.N, -ungoogled.N) pinned by tag+digest, same upstream release, never market/latest" base_pins

step "tag scheme (scripts/tag-scheme.sh)"
tag_scheme_consistent() {
  local IMAGE_REPO TAG_SUFFIX VARIANTS rc=0 v
  declare -A MOVING_TAGS VARIANT_BASE VARIANT_INFIX
  # shellcheck source=scripts/tag-scheme.sh
  . scripts/tag-scheme.sh
  grep -qxF "  IMAGE: docker.io/${IMAGE_REPO}" .github/workflows/ci.yml \
    || { echo "  ci.yml IMAGE is not docker.io/${IMAGE_REPO}" >&2; rc=1; }
  local joined; joined="$(IFS=,; echo "${VARIANTS[*]}")"
  grep -qxF "        variant: [${joined//,/, }]" .github/workflows/ci.yml \
    || { echo "  ci.yml build matrix variants differ from VARIANTS" >&2; rc=1; }
  for v in "${VARIANTS[@]}"; do
    [[ -n "${MOVING_TAGS[${v}]:-}" ]] || { echo "  no moving tag for variant ${v}" >&2; rc=1; }
    grep -qE "^ARG BASE_${VARIANT_BASE[${v}]^^}=" Dockerfile || { echo "  no ARG BASE_${VARIANT_BASE[${v}]^^} for variant ${v}" >&2; rc=1; }
    grep -qxF "FROM superagent-$([[ "${v}" == superagent ]] && echo build || echo none) AS superagent-for-${v}" Dockerfile \
      || { echo "  no superagent-for-${v} stage in the Dockerfile" >&2; rc=1; }
  done
  [[ "${MOVING_TAGS[default]:-}" == latest ]] || { echo "  latest must point at the default variant" >&2; rc=1; }
  for v in "${VARIANTS[@]}"; do
    [[ -n "${VARIANT_BASE[${v}]:-}" ]] || { echo "  no VARIANT_BASE for variant ${v}" >&2; rc=1; continue; }
    [[ -v "VARIANT_INFIX[${v}]" ]] || { echo "  no VARIANT_INFIX for variant ${v}" >&2; rc=1; }
    [[ " default bwrap ungoogled " == *" ${VARIANT_BASE[${v}]} "* ]] || { echo "  variant ${v} has unknown base ${VARIANT_BASE[${v}]}" >&2; rc=1; }
  done
  [[ "${VARIANT_BASE[superagent]:-}" == bwrap ]] || { echo "  the superagent variant is built FROM the bwrap base" >&2; rc=1; }
  # The Dockerfile cannot source tag-scheme.sh: its contract and manifest steps
  # derive the base with this one line, which must agree with VARIANT_BASE.
  [[ "$(grep -cF 'base_variant="${VARIANT}"; [ "${VARIANT}" != superagent ] || base_variant=bwrap;' Dockerfile)" == 2 ]] \
    || { echo "  the Dockerfile's contract and manifest steps must both derive base_variant with the shared line (superagent -> bwrap)" >&2; rc=1; }
  # The suffix and image name must only be spelled in tag-scheme.sh.
  if grep -nF -e "-${TAG_SUFFIX}." -e "${IMAGE_REPO}" scripts/next-tag.sh scripts/release-plan.sh >&2; then
    echo "  hardcoded image name or tag suffix above; use IMAGE_REPO / TAG_SUFFIX" >&2; rc=1
  fi
  return "${rc}"
}
check "image name, tag suffix and variants defined once, ci.yml and Dockerfile agree" tag_scheme_consistent

step "release planning (scripts/release-plan.sh)"
release_plan_tests() {
  local t fb rc=0 c1 c2 rp="${root}/scripts/release-plan.sh" up=1.2.3-rc.4-r1
  local da db
  da="$(printf 'a%.0s' {1..64})"; db="$(printf 'b%.0s' {1..64})"
  pins() {  # pins <digest of the bwrap base>
    printf 'ARG BASE_DEFAULT=docker.io/runzhliu/deepseek-harness:%s@sha256:%s\n' "${up}" "${da}"
    printf 'ARG BASE_BWRAP=docker.io/runzhliu/deepseek-harness:%s-bwrap.2@sha256:%s\n' "${up}" "$1"
    printf 'ARG BASE_UNGOOGLED=docker.io/runzhliu/deepseek-harness:%s-ungoogled.3@sha256:%s\n' "${up}" "${da}"
  }
  t="$(mktemp -d)"; fb="$(mktemp -d)"
  (
    set -e
    cd "${t}"
    git init -q -b main .
    git config user.email t@t; git config user.name t
    { pins "${da}"; echo 'RUN true'; } > Dockerfile; git add Dockerfile; git commit -qm one
    { pins "${da}"; echo 'RUN echo tools'; } > Dockerfile; git commit -qam tools
  ) >/dev/null 2>&1 || rc=1
  c1="$(git -C "${t}" rev-parse HEAD~1 2>/dev/null)" || rc=1
  { pins "${db}"; echo 'RUN echo tools'; } > "${t}/Dockerfile"   # only one variant's digest moves
  git -C "${t}" commit -qam upstream >/dev/null 2>&1 || rc=1
  c2="$(git -C "${t}" rev-parse HEAD 2>/dev/null)" || rc=1
  git -C "${t}" branch -q side "${c1}" >/dev/null 2>&1 || rc=1
  # Every call gets its environment explicitly; nothing is exported. RELEASES
  # replaces the `gh release list` lookup (newline-separated tags, newest first).
  rp_env() { env RELEASE_PLAN_ROOT="${t}" RELEASE_PLAN_MAIN=main RELEASE_PLAN_RETRY_DELAY=0 "$@"; }
  rp_is() { local want="$1"; shift; [[ "$(rp_env "${rp}" "$@" 2>/dev/null)" == "${want}" ]] || { echo "  unexpected result: release-plan.sh $*" >&2; rc=1; }; }
  rp_fails() { if rp_env "${rp}" "$@" >/dev/null 2>&1; then echo "  should have failed: release-plan.sh $*" >&2; rc=1; fi; }
  rp_ok() { rp_env "${rp}" "$@" >/dev/null 2>&1 || { echo "  should have passed: release-plan.sh $*" >&2; rc=1; }; }
  with_releases() { local r="$1"; shift; rp_env RELEASE_PLAN_RELEASES="${r}" "$@"; }
  r_is() { local r="$1" want="$2"; shift 2; [[ "$(with_releases "${r}" "${rp}" "$@" 2>/dev/null)" == "${want}" ]] || { echo "  unexpected result (releases: ${r:-none}): release-plan.sh $*" >&2; rc=1; }; }
  r_fails() { local r="$1"; shift; if with_releases "${r}" "${rp}" "$@" >/dev/null 2>&1; then echo "  should have failed (releases: ${r:-none}): release-plan.sh $*" >&2; rc=1; fi; }
  r_ok() { local r="$1"; shift; with_releases "${r}" "${rp}" "$@" >/dev/null 2>&1 || { echo "  should have passed (releases: ${r:-none}): release-plan.sh $*" >&2; rc=1; }; }
  d_is() { local want="$1"; shift; r_is "$1" "${want}" "${@:2}"; }   # d_is WANT RELEASES args...
  local t1="${up}-augmented.1" t2="${up}-augmented.2" old="${up}-bwrap.2-augmented.1"

  rp_is "${up}" upstream-tag
  rp_is "${up}-bwrap.2" upstream-tag "" bwrap
  rp_is "${up}-ungoogled.3" upstream-tag "" ungoogled
  rp_is "${up}-bwrap.2" upstream-tag "" superagent                           # built FROM the bwrap base
  rp_fails upstream-tag "" market
  rp_ok validate-tag "${up}-augmented.1"
  rp_ok validate-tag "${up}-augmented.12"
  rp_fails validate-tag "${up}-augmented.0"
  rp_fails validate-tag "${up}-augmented.01"
  rp_fails validate-tag "${up}-augmented.x"
  rp_fails validate-tag "${up}-augmented."
  rp_fails validate-tag "${up}"
  rp_fails validate-tag "${up}-bwrap.2-augmented.1"                         # releases are named after the default variant
  rp_fails validate-tag "${up}-bwrap.2-superagent-augmented.1"
  rp_fails validate-tag "${up}-devkit.1"                                     # retired schemes are not publishable
  rp_fails validate-tag "${up}-dev.1"
  rp_fails validate-tag 9.9.9-r1-augmented.1
  rp_fails validate-tag bogus
  rp_fails validate-tag v1.0.0
  rp_is "$(printf 'default %s-augmented.7 latest\nbwrap %s-bwrap.2-augmented.7 bwrap\nungoogled %s-ungoogled.3-augmented.7 ungoogled\nsuperagent %s-bwrap.2-superagent-augmented.7 superagent' "${up}" "${up}" "${up}" "${up}")" \
    variant-tags "${up}-augmented.7"
  rp_fails variant-tags "${up}-bwrap.2-augmented.7"

  git -C "${t}" tag "${old}" "${c1}"
  git -C "${t}" tag "${t1}" "${c1}"
  git -C "${t}" tag "${t2}" "${c2}"
  git -C "${t}" tag bogus "${c2}"
  git -C "${t}" tag "${up}-augmented.9" side # on a branch that is not main
  git -C "${t}" branch -q -f side "${c1}"
  git -C "${t}" checkout -q --detach "${c1}" && git -C "${t}" commit -q --allow-empty -m stray && git -C "${t}" tag "${up}-augmented.8" HEAD
  git -C "${t}" checkout -q main

  # last-release: newest *valid* release; strays and failed hand-made releases are skipped
  r_is "${t2}"$'\n'"${t1}" "${t2}" last-release
  r_is "bogus"$'\n'"${t2}" "${t2}" last-release                           # a stray, non-augmented release is ignored
  r_is "${up}-augmented.8"$'\n'"${t1}" "${t1}" last-release                   # tagged commit not on main is ignored
  r_is "${old}" "${old}" last-release                                       # pre-split (bwrap-named) releases are still a baseline
  r_is "" "" last-release                                                   # no release at all
  r_is "${up}-devkit.3" "" last-release                                     # retired-scheme tags are never a baseline

  # upstream-changed: compare all three pins with the last release, else with BEFORE, else never publish
  r_ok    "${t1}" upstream-changed "${c2}"                                  # one variant's pin differs from last release
  r_ok    "${old}" upstream-changed "${c2}"
  r_fails "${t2}" upstream-changed "${c1}"                                  # same pins as last release
  r_ok    "" upstream-changed "${c1}"                                       # no release: compare with BEFORE
  r_fails "" upstream-changed "${c2}"
  r_fails "" upstream-changed 0000000000000000000000000000000000000000      # nothing to compare: never publish
  r_fails "" upstream-changed
  r_ok    "bogus"$'\n'"${t1}" upstream-changed "${c2}"                      # a stray release is not the baseline

  # decide: HEAD is the tip of main
  d_is "$(printf 'publish=true\nlatest=true')"   "${t1}" decide push refs/heads/main "${c2}"
  d_is "$(printf 'publish=false\nlatest=false')" "${t2}" decide push refs/heads/main "${c2}"
  d_is "$(printf 'publish=false\nlatest=false')" "${t1}" decide push refs/heads/other "${c2}"
  d_is "$(printf 'publish=false\nlatest=false')" ""      decide pull_request refs/pull/1/merge "${c1}"
  d_is "$(printf 'publish=true\nlatest=true')"   ""      decide schedule refs/heads/main ""
  d_is "$(printf 'publish=true\nlatest=true')"   ""      decide workflow_dispatch refs/heads/main ""
  d_is "$(printf 'publish=false\nlatest=false')" ""      decide workflow_dispatch refs/heads/feature ""
  d_is "$(printf 'publish=true\nlatest=true')"   ""      decide release refs/tags/x ""

  # decide: a run for an older commit (re-run, or main moved on) never publishes
  git -C "${t}" checkout -q --detach "${c1}"
  d_is "$(printf 'publish=false\nlatest=false')" "${t1}" decide push refs/heads/main "${c1}"
  d_is "$(printf 'publish=false\nlatest=false')" ""      decide schedule refs/heads/main ""
  d_is "$(printf 'publish=false\nlatest=false')" ""      decide workflow_dispatch refs/heads/main ""
  # a release on an older commit of main is published, but does not move the moving tags
  d_is "$(printf 'publish=true\nlatest=false')"  ""      decide release refs/tags/x ""
  git -C "${t}" checkout -q main

  # tag-free checks every variant's tag (fake Docker Hub: only the bwrap tag exists)
  printf '#!/bin/sh\nfor a; do case "$a" in *-bwrap.2-augmented.5) echo 200; exit 0;; esac; done\necho 404\n' > "${fb}/curl"; chmod +x "${fb}/curl"
  if PATH="${fb}:${PATH}" rp_env "${rp}" tag-free "${up}-augmented.5" >/dev/null 2>&1; then
    echo "  tag-free must fail when any variant tag exists" >&2; rc=1
  fi
  PATH="${fb}:${PATH}" rp_env "${rp}" tag-free "${up}-augmented.6" >/dev/null 2>&1 || { echo "  tag-free should pass when no variant tag exists" >&2; rc=1; }
  printf '#!/bin/sh\nfor a; do case "$a" in *-bwrap.2-superagent-augmented.6) echo 200; exit 0;; esac; done\necho 404\n' > "${fb}/curl"
  if PATH="${fb}:${PATH}" rp_env "${rp}" tag-free "${up}-augmented.6" >/dev/null 2>&1; then
    echo "  tag-free must fail when the superagent tag exists" >&2; rc=1
  fi
  printf '#!/bin/sh\necho 503\n' > "${fb}/curl"
  if PATH="${fb}:${PATH}" rp_env "${rp}" tag-free "${up}-augmented.6" >/dev/null 2>&1; then
    echo "  tag-free must fail when Docker Hub fails" >&2; rc=1
  fi
  rm -f "${fb}/curl"

  # a failing GitHub API is fatal, never a silent "nothing to publish"
  printf '#!/bin/sh\necho "HTTP 502" >&2\nexit 1\n' > "${fb}/gh"; chmod +x "${fb}/gh"
  if PATH="${fb}:${PATH}" rp_env "${rp}" decide push refs/heads/main "${c1}" >/dev/null 2>&1; then
    echo "  decide must fail when 'gh release list' fails" >&2; rc=1
  fi
  if PATH="${fb}:${PATH}" rp_env "${rp}" last-release >/dev/null 2>&1; then
    echo "  last-release must fail when 'gh release list' fails" >&2; rc=1
  fi
  # a failing API must not be mistaken for "no release" in release-free either
  if PATH="${fb}:${PATH}" rp_env "${rp}" release-free "${t1}" >/dev/null 2>&1; then
    echo "  release-free must fail when 'gh release view' fails" >&2; rc=1
  fi
  printf '#!/bin/sh\necho "release not found" >&2\nexit 1\n' > "${fb}/gh"
  PATH="${fb}:${PATH}" rp_env "${rp}" release-free "${t1}" >/dev/null 2>&1 || { echo "  release-free should pass when the release does not exist" >&2; rc=1; }
  printf '#!/bin/sh\necho "tag: x"\nexit 0\n' > "${fb}/gh"
  if PATH="${fb}:${PATH}" rp_env "${rp}" release-free "${t1}" >/dev/null 2>&1; then
    echo "  release-free must fail when the release exists" >&2; rc=1
  fi
  rm -rf "${t}" "${fb}"
  return "${rc}"
}
check "tag validation, variant tags and publish decisions" release_plan_tests

step "dsh plugins (tools/dsh-plugins/package.json)"
if python3 - <<'PY'
import json, re, sys
p = json.load(open("tools/dsh-plugins/package.json"))
deps = p.get("dependencies", {})
enabled = p.get("dshPlugins", {}).get("enabled", [])
errors = []
if not deps:
    errors.append("no plugins listed")
for name, spec in deps.items():
    if not re.fullmatch(r"\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?|github:[\w.-]+/[\w.-]+#[0-9a-f]{40}", spec):
        errors.append(f"{name}: '{spec}' is not an exact version or a github:<owner>/<repo>#<commit sha> pin")
for name in enabled:
    if name not in deps:
        errors.append(f"enabled plugin {name} is not in dependencies")
if not enabled:
    errors.append("at least one plugin must be enabled by default")
if "@louisremi/dsh-docker-adapter" in deps:
    errors.append("@louisremi/dsh-docker-adapter is superseded by (and conflicts with) @louisremi/dsh-always-on")
for e in errors:
    print(e, file=sys.stderr)
sys.exit(1 if errors else 0)
PY
then ok "exact pins, enabled set valid"; else bad "dsh plugins list"; fi

step "model-facing AGENTS.md command list"
agents_commands() {
  local block
  block="$(sed -n '/^<!-- commands:/,/^<!-- \/commands -->/p' agents/AGENTS.md)"
  [[ -n "${block}" ]] && grep -oE '`[^` ]+`' <<<"${block}" | grep -q .
}
check "agents/AGENTS.md has a smoke-testable <!-- commands --> block" agents_commands

step "release binary checksums"
check "checksum ARGs well-formed" python3 scripts/refresh-checksums.py --check

step "npm lockfile"
if python3 - <<'PY'
import json, sys
pkg = json.load(open("tools/npm/package.json"))
lock = json.load(open("tools/npm/package-lock.json"))
root = lock["packages"][""]
errors = []
if root.get("dependencies") != pkg["dependencies"]:
    errors.append("package-lock.json root dependencies differ from package.json (run npm install --package-lock-only)")
for name, spec in pkg["dependencies"].items():
    if not spec[0].isdigit():
        errors.append(f"{name}: '{spec}' is not an exact version")
    got = lock["packages"].get(f"node_modules/{name}", {}).get("version")
    if got != spec:
        errors.append(f"{name}: lockfile has {got}, package.json pins {spec}")
if "pnpm" in pkg["dependencies"]:
    errors.append("pnpm must not be bundled (upstream pins its own for dsh plugin)")
for ai in ("@anthropic-ai/claude-code", "@google/gemini-cli", "@openai/codex", "task-master-ai", "opencode-ai", "@mariozechner/pi-coding-agent"):
    if ai in pkg["dependencies"]:
        errors.append(f"{ai}: AI CLIs are deliberately not bundled")
allowed = pkg.get("allowScripts", {})
for key, meta in lock["packages"].items():
    if key and meta.get("hasInstallScript"):
        name = key.split("node_modules/")[-1]
        if name not in allowed:
            errors.append(f"{name}@{meta.get('version')} has install scripts but no allowScripts decision")
locked = {k.split("node_modules/")[-1] for k in lock["packages"] if k}
for name in allowed:
    if name not in locked:
        errors.append(f"allowScripts entry {name} matches no locked package; remove it")
for e in errors:
    print(e, file=sys.stderr)
sys.exit(1 if errors else 0)
PY
then ok "lockfile consistent, exact pins, no AI CLIs, install-script policy complete"; else bad "npm lockfile"; fi

step "python requirements"
if python3 - <<'PY'
import re, sys
bad = [l.strip() for l in open("tools/python/requirements.txt")
       if l.strip() and not l.startswith("#") and not re.fullmatch(r"[A-Za-z0-9._-]+==[A-Za-z0-9.+!-]+", l.strip())]
for b in bad:
    print(f"not an exact pin: {b}", file=sys.stderr)
sys.exit(1 if bad else 0)
PY
then ok "all requirements exactly pinned"; else bad "python requirements"; fi

step "Superagent overlay (compose.superagent.yaml)"
superagent_overlay() {
  # Its own project and volumes, mounted at compose.yaml's paths so they
  # replace the personal Harness home and DSH_WORKSPACE: its Executors run
  # with danger-full-access on agents steered by other people's issues.
  # Desktop/noVNC/CDP are off by default, and CPU/memory are bounded. The
  # removed DSH_SUPERAGENT_GH_TOKEN is still passed through, unchanged, so the
  # entrypoint refuses a value left in an old .env.superagent.
  local o=compose.superagent.yaml
  [[ "$(yq '.name' "${o}")" == dsh-superagent ]] \
    && [[ "$(yq '.services.deepseek-harness.volumes | join(",")' "${o}")" == 'dsh-superagent-home:/home/node/.dsh,${DSH_SUPERAGENT_WORKSPACE:-dsh-superagent-workspace}:/workspace' ]] \
    && [[ "$(yq '.volumes | keys | join(",")' "${o}")" == dsh-superagent-home,dsh-superagent-workspace ]] \
    && [[ "$(yq '.services.deepseek-harness.volumes | join(",")' compose.yaml)" == *':/home/node/.dsh,'*':/workspace' ]] \
    && [[ "$(yq '.services.deepseek-harness.environment.DSH_DESKTOP_ENABLED' "${o}")" == '0' ]] \
    && ! yq '.services.deepseek-harness.ports[]' "${o}" | grep -q ':6080' \
    && [[ -n "$(yq '.services.deepseek-harness.mem_limit // ""' "${o}")" ]] \
    && [[ -n "$(yq '.services.deepseek-harness.cpus // ""' "${o}")" ]] \
    && [[ "$(yq '.services.deepseek-harness.environment.DSH_GITHUB_AUTH_ALLOWED_USERS // ""' "${o}")" == '' ]] \
    && [[ "$(yq '.services.deepseek-harness.environment.DSH_SUPERAGENT_GH_TOKEN // ""' "${o}")" == '${DSH_SUPERAGENT_GH_TOKEN:-}' ]] \
    && ! grep -Eq '^[^#]*(DSH_WORKSPACE|docker\.sock)' "${o}" \
    && ! grep -Eq '^[^#]*(DEEPSEEK_API_KEY|DSH_SUPERAGENT_GH_TOKEN|DSH_GITHUB_AUTH_CLIENT_SECRET):[[:space:]]+[^[:space:]$]' "${o}" compose.yaml
}
superagent_secret_hygiene() {
  # Tokens passed to augmented-entrypoint must be unset before exec and never echoed.
  grep -qF 'unset DSH_SUPERAGENT_GH_TOKEN DSH_SUPERAGENT_GH_TOKEN_FILE' scripts/augmented-entrypoint \
    && grep -qF 'unset DEEPSEEK_API_KEY_FILE' scripts/augmented-entrypoint \
    && grep -qF 'unset "${_dsh_secret_var}"' scripts/augmented-entrypoint \
    && ! grep -Eq 'echo .*\$\{?(DEEPSEEK_API_KEY|DSH_SUPERAGENT_GH_TOKEN|_dsh_secret_val|_dsh_secret_existing)\b' scripts/augmented-entrypoint
}
entrypoint_secret_files_tests() {
  local t ep fake_ep rc=0 err out reserved_var
  t="$(mktemp -d)"
  ep="${t}/augmented-entrypoint"
  fake_ep="${t}/fake-upstream-entrypoint"
  cat > "${fake_ep}" <<'SH'
#!/bin/sh
exec node -e 'process.stdout.write(JSON.stringify(process.env))'
SH
  chmod +x "${fake_ep}"
  sed "s|^exec /usr/local/bin/deepseek-harness-entrypoint \"\\\$@\"$|exec \"${fake_ep}\" \"\\\$@\"|" \
    scripts/augmented-entrypoint > "${ep}"
  if cmp -s scripts/augmented-entrypoint "${ep}"; then
    echo "  could not stub final exec in augmented-entrypoint" >&2
    rm -rf "${t}"
    return 1
  fi
  chmod +x "${ep}"

  mkdir -p "${t}/home" "${t}/dir with spaces" "${t}/a-dir"
  printf 'sk-deepseek-1\r\n' > "${t}/deepseek"
  printf 'sk-provider-a\r\n' > "${t}/prov-a"
  ln -s "${t}/prov-a" "${t}/prov-a-link"
  printf 'sk-provider-b\n' > "${t}/dir with spaces/prov b"
  # Canary inside ${t}: never a shared path in /tmp.
  printf '%s\n' 's$ecret $(touch '"${t}"'/pwn) `touch '"${t}"'/pwn` "dq" '"'sq'"' \bs; echo nope *' > "${t}/special"
  printf -- '-----BEGIN KEY-----\r\nAAA\nBBB\n-----END KEY-----\r\n\n' > "${t}/multiline"
  : > "${t}/empty"
  printf '\r\n\n\r' > "${t}/crlf-only"
  printf 'sk-unreadable\n' > "${t}/unreadable"
  chmod 000 "${t}/unreadable"

  run_ep() {
    env -i PATH="${PATH}" HOME="${t}/home" DSH_HOME="${t}/home" DSH_AUGMENTED_SEED=0 "$@" "${ep}"
  }
  expect_fail() {
    local label="$1" want="$2" secret="${3:-}"
    shift 3
    err="$(run_ep "$@" 2>&1 >/dev/null)" && { echo "  ${label}: should have failed" >&2; rc=1; return; }
    grep -qF "${want}" <<<"${err}" || { echo "  ${label}: expected '${want}', got: ${err}" >&2; rc=1; }
    if [[ -n "${secret}" ]] && grep -qF "${secret}" <<<"${err}"; then
      echo "  ${label}: error output leaked secret value" >&2; rc=1
    fi
  }
  assert_env() {
    local label="$1" check_js="$2"
    shift 2
    local errf="${t}/stderr"
    if ! out="$(run_ep "$@" 2>"${errf}")"; then
      echo "  ${label}: exited non-zero: $(cat "${errf}")" >&2; rc=1; return
    fi
    if ! printf '%s' "${out}" | node -e "${check_js}" "${t}" 2>&1; then
      echo "  ${label}: env assertion failed" >&2; rc=1
    fi
    if grep -qE 'sk-(deepseek-1|provider-a|provider-b)' "${errf}"; then
      echo "  ${label}: stderr leaked secret value" >&2; rc=1
    fi
  }

  # Single + multiple secrets + path with spaces + DEEPSEEK_API_KEY_FILE together + multiline unrelated var.
  assert_env "multiple secrets and DEEPSEEK_API_KEY_FILE" '
    const env = JSON.parse(require("node:fs").readFileSync(0, "utf8"))
    const ok = env.DEEPSEEK_API_KEY === "sk-deepseek-1"
      && env.PROVIDER_A_KEY === "sk-provider-a"
      && env.PROVIDER_B_KEY === "sk-provider-b"
      && env.PROVIDER_LINK_KEY === "sk-provider-a"
      && !("DEEPSEEK_API_KEY_FILE" in env)
      && !("DSH_SECRET_PROVIDER_A_KEY_FILE" in env)
      && !("DSH_SECRET_PROVIDER_B_KEY_FILE" in env)
      && !("DSH_SECRET_PROVIDER_LINK_KEY_FILE" in env)
      && !("BOGUS" in env)
      && !Object.keys(env).some((k) => k.startsWith("_dsh_secret_"))
    if (!ok) { console.error(env); process.exit(1) }
  ' \
    "DEEPSEEK_API_KEY_FILE=${t}/deepseek" \
    "DSH_SECRET_PROVIDER_A_KEY_FILE=${t}/prov-a" \
    "DSH_SECRET_PROVIDER_B_KEY_FILE=${t}/dir with spaces/prov b" \
    "DSH_SECRET_PROVIDER_LINK_KEY_FILE=${t}/prov-a-link" \
    "MULTILINE_OTHER=line1"$'\n'"DSH_SECRET_BOGUS_FILE=/nonexistent"

  # Special shell metacharacters preserved verbatim with zero evaluation.
  assert_env "special characters preserved verbatim" '
    const fs = require("node:fs")
    const env = JSON.parse(fs.readFileSync(0, "utf8"))
    const want = fs.readFileSync(process.argv[1] + "/special", "utf8").replace(/[\r\n]+$/, "")
    if (env.SPECIAL_KEY !== want || "DSH_SECRET_SPECIAL_KEY_FILE" in env) {
      console.error({ got: env.SPECIAL_KEY, want }); process.exit(1)
    }
  ' "DSH_SECRET_SPECIAL_KEY_FILE=${t}/special"
  if [[ -e "${t}/pwn" ]]; then
    echo "  special characters test executed command substitution!" >&2
    rc=1
  fi

  # Multi-line secret: inner line endings kept, trailing CR/LF stripped.
  assert_env "multi-line secret keeps inner newlines" '
    const env = JSON.parse(require("node:fs").readFileSync(0, "utf8"))
    const want = "-----BEGIN KEY-----\r\nAAA\nBBB\n-----END KEY-----"
    if (env.MULTILINE_KEY !== want) { console.error({ got: env.MULTILINE_KEY, want }); process.exit(1) }
  ' "DSH_SECRET_MULTILINE_KEY_FILE=${t}/multiline"

  # Empty _FILE var is skipped and unset; existing target value preserved; empty target var allows _FILE.
  assert_env "empty _FILE skipped and empty target allowed" '
    const env = JSON.parse(require("node:fs").readFileSync(0, "utf8"))
    const ok = env.EXISTING_KEY === "keep-me"
      && !("DSH_SECRET_EXISTING_KEY_FILE" in env)
      && env.PROVIDER_A_KEY === "sk-provider-a"
      && !("DSH_SECRET_PROVIDER_A_KEY_FILE" in env)
      && env.DEEPSEEK_API_KEY === "sk-deepseek-1"
      && !("DSH_SECRET_DEEPSEEK_API_KEY_FILE" in env)
    if (!ok) { console.error(env); process.exit(1) }
  ' \
    EXISTING_KEY=keep-me DSH_SECRET_EXISTING_KEY_FILE= \
    PROVIDER_A_KEY= "DSH_SECRET_PROVIDER_A_KEY_FILE=${t}/prov-a" \
    DEEPSEEK_API_KEY= DEEPSEEK_API_KEY_FILE= "DSH_SECRET_DEEPSEEK_API_KEY_FILE=${t}/deepseek"

  # is_info_cmd (--version) skips secret files completely.
  if ! out="$(env -i PATH="${PATH}" HOME="${t}/home" DSH_HOME="${t}/home" DSH_AUGMENTED_SEED=0 \
      DSH_SECRET_MISSING_KEY_FILE=/nonexistent "${ep}" --version 2>/dev/null)"; then
    echo "  is_info_cmd (--version) should skip secret loading" >&2; rc=1
  elif ! printf '%s' "${out}" | node -e 'const e = JSON.parse(require("node:fs").readFileSync(0, "utf8")); process.exit("MISSING_KEY" in e ? 1 : 0)'; then
    echo "  is_info_cmd (--version) exported MISSING_KEY" >&2; rc=1
  fi

  # Fail-closed cases: conflicts, missing/dir/unreadable/empty files, invalid/reserved names.
  expect_fail "both target and DSH_SECRET_*_FILE set" \
    "both PROVIDER_A_KEY and DSH_SECRET_PROVIDER_A_KEY_FILE are set; set only one" "sk-provider-a" \
    PROVIDER_A_KEY=inline-secret "DSH_SECRET_PROVIDER_A_KEY_FILE=${t}/prov-a"
  expect_fail "DEEPSEEK_API_KEY_FILE and DSH_SECRET_DEEPSEEK_API_KEY_FILE both set" \
    "both DEEPSEEK_API_KEY_FILE and DSH_SECRET_DEEPSEEK_API_KEY_FILE are set; set only one" "sk-deepseek-1" \
    "DEEPSEEK_API_KEY_FILE=${t}/deepseek" "DSH_SECRET_DEEPSEEK_API_KEY_FILE=${t}/prov-a"
  expect_fail "missing secret file" \
    "DSH_SECRET_NO_SUCH_KEY_FILE (${t}/nope) is missing or unreadable" "" \
    "DSH_SECRET_NO_SUCH_KEY_FILE=${t}/nope"
  expect_fail "directory as secret file" \
    "DSH_SECRET_DIR_KEY_FILE (${t}/a-dir) is missing or unreadable" "" \
    "DSH_SECRET_DIR_KEY_FILE=${t}/a-dir"
  if [[ "$(id -u)" != 0 ]]; then
    expect_fail "unreadable secret file" \
      "DSH_SECRET_UNREADABLE_KEY_FILE (${t}/unreadable) is missing or unreadable" "sk-unreadable" \
      "DSH_SECRET_UNREADABLE_KEY_FILE=${t}/unreadable"
  fi
  expect_fail "empty secret file" \
    "DSH_SECRET_EMPTY_KEY_FILE (${t}/empty) is empty" "" \
    "DSH_SECRET_EMPTY_KEY_FILE=${t}/empty"
  expect_fail "crlf-only secret file" \
    "DSH_SECRET_CRLF_KEY_FILE (${t}/crlf-only) is empty" "" \
    "DSH_SECRET_CRLF_KEY_FILE=${t}/crlf-only"
  expect_fail "empty secret name (DSH_SECRET__FILE)" \
    "DSH_SECRET__FILE does not name a valid environment variable" "" \
    "DSH_SECRET__FILE=${t}/prov-a"
  expect_fail "digit-leading secret name" \
    "DSH_SECRET_123_FILE does not name a valid environment variable" "" \
    "DSH_SECRET_123_FILE=${t}/prov-a"
  # sh drops such names; the entrypoint finds them in /proc/<pid>/environ,
  # which only Linux has (as in the image).
  if [[ -r /proc/self/environ ]]; then
    expect_fail "hyphen in secret name" \
      "DSH_SECRET_FOO-BAR_FILE does not name a valid environment variable" "" \
      "DSH_SECRET_FOO-BAR_FILE=${t}/prov-a"
    expect_fail "space in secret name" \
      "DSH_SECRET_FOO BAR_FILE does not name a valid environment variable" "" \
      "DSH_SECRET_FOO BAR_FILE=${t}/prov-a"
  fi
  for reserved_var in PATH LD_PRELOAD LD_BIND_NOW GCONV_PATH NODE_OPTIONS NODE_EXTRA_CA_CERTS PYTHONHOME \
      BASH_ENV PS4 DSH_HOME DSH_SECRET_X_FILE seed_json_tmp \
      DEEPSEEK_API_KEY_FILE DSH_SUPERAGENT_GH_TOKEN_FILE DSH_SUPERAGENT_SEED_FILE; do
    expect_fail "reserved variable ${reserved_var}" \
      "DSH_SECRET_${reserved_var}_FILE cannot set reserved variable ${reserved_var}" "sk-provider-a" \
      "DSH_SECRET_${reserved_var}_FILE=${t}/prov-a"
  done

  chmod 0644 "${t}/unreadable" 2>/dev/null || true
  rm -rf "${t}"
  return "${rc}"
}
superagent_friction_logs() {
  local v
  test -s superagent/friction-log.md \
    && grep -qF 'louisremi/dsh-software-factory' superagent/friction-log.md \
    && grep -qF -- '--label friction-log' superagent/friction-log.md \
    && grep -qxF 'COPY superagent/friction-log.md /out/friction-log.md' Dockerfile \
    && grep -qxF 'FROM friction-none AS friction-for-superagent' Dockerfile \
    && grep -qF 'SUPERAGENT GUARD: VARIANT=${VARIANT} must not contain friction-log instructions' Dockerfile \
    && grep -qF 'DSH_SUPERAGENT_FRICTION_LOGS: ${DSH_SUPERAGENT_FRICTION_LOGS:-}' compose.superagent.yaml \
    && grep -qF 'agents-friction' scripts/write-manifest.sh \
    || return 1
  for v in default bwrap ungoogled; do
    grep -qxF "FROM friction-none AS friction-for-${v}" Dockerfile || return 1
  done
}
entrypoint_friction_logs_tests() {
  local t ep_sa ep_other fake_ep rc=0 err out val
  t="$(mktemp -d)"
  ep_sa="${t}/augmented-entrypoint-sa"
  ep_other="${t}/augmented-entrypoint-other"
  fake_ep="${t}/fake-upstream-entrypoint"
  cat > "${fake_ep}" <<'SH'
#!/bin/sh
exec node -e 'process.stdout.write(JSON.stringify(process.env))'
SH
  chmod +x "${fake_ep}"
  mkdir -p "${t}/home" "${t}/agents" "${t}/agents-friction"
  printf '# base\n' > "${t}/agents/AGENTS.md"
  printf '# base + friction\n' > "${t}/agents-friction/AGENTS.md"

  sed \
    -e "s|^default_agents_home=/opt/deepseek-harness-augmented/agents$|default_agents_home=${t}/agents|" \
    -e "s|^friction_agents_home=/opt/deepseek-harness-augmented/agents-friction$|friction_agents_home=${t}/agents-friction|" \
    -e "s|^exec /usr/local/bin/deepseek-harness-entrypoint \"\\\$@\"$|exec \"${fake_ep}\" \"\\\$@\"|" \
    scripts/augmented-entrypoint > "${ep_sa}"
  sed \
    -e "s|^default_agents_home=/opt/deepseek-harness-augmented/agents$|default_agents_home=${t}/agents|" \
    -e "s|^friction_agents_home=/opt/deepseek-harness-augmented/agents-friction$|friction_agents_home=${t}/no-agents-friction|" \
    -e "s|^exec /usr/local/bin/deepseek-harness-entrypoint \"\\\$@\"$|exec \"${fake_ep}\" \"\\\$@\"|" \
    scripts/augmented-entrypoint > "${ep_other}"
  if cmp -s scripts/augmented-entrypoint "${ep_sa}" || cmp -s "${ep_sa}" "${ep_other}"; then
    echo "  could not stub friction_agents_home/exec in augmented-entrypoint" >&2
    rm -rf "${t}"
    return 1
  fi
  chmod +x "${ep_sa}" "${ep_other}"

  check_home_eq() {  # check_home_eq <label> <ep> <expected DSH_AGENTS_HOME> <expected stderr substring or empty> <env...>
    local label="$1" ep="$2" want_home="$3" want_err="$4"; shift 4
    local got_home
    err="$(mktemp "${t}/err.XXXXXX")"
    if ! out="$(env -i PATH="${PATH}" HOME="${t}/home" DSH_HOME="${t}/home" DSH_AUGMENTED_SEED=0 "$@" "${ep}" web 2>"${err}")"; then
      echo "  ${label}: unexpected failure: $(cat "${err}")" >&2; rc=1; return
    fi
    got_home="$(printf '%s' "${out}" | node -e 'const e = JSON.parse(require("node:fs").readFileSync(0, "utf8")); process.stdout.write(e.DSH_AGENTS_HOME ?? "<unset>")')"
    if [[ "${got_home}" != "${want_home}" ]]; then
      echo "  ${label}: got DSH_AGENTS_HOME='${got_home}', expected '${want_home}'" >&2; rc=1
    fi
    if [[ -n "${want_err}" ]]; then
      grep -qF "${want_err}" "${err}" || { echo "  ${label}: missing stderr '${want_err}', got: $(cat "${err}")" >&2; rc=1; }
    elif [[ -s "${err}" ]]; then
      echo "  ${label}: unexpected stderr: $(cat "${err}")" >&2; rc=1
    fi
  }
  expect_friction_fail() {  # expect_friction_fail <label> <ep> <expected stderr substring> <env...>
    local label="$1" ep="$2" want_err="$3"; shift 3
    err="$(mktemp "${t}/err.XXXXXX")"
    if env -i PATH="${PATH}" HOME="${t}/home" DSH_HOME="${t}/home" DSH_AUGMENTED_SEED=0 "$@" "${ep}" web >/dev/null 2>"${err}"; then
      echo "  ${label}: unexpectedly succeeded" >&2; rc=1; return
    fi
    grep -qF "${want_err}" "${err}" || { echo "  ${label}: missing stderr '${want_err}', got: $(cat "${err}")" >&2; rc=1; }
  }

  # Off by default and explicit falsey values leave DSH_AGENTS_HOME untouched.
  check_home_eq "unset" "${ep_sa}" "${t}/agents" "" "DSH_AGENTS_HOME=${t}/agents"
  for val in "" 0 false FALSE no No; do
    check_home_eq "off (${val:-empty})" "${ep_sa}" "${t}/agents" "" "DSH_AGENTS_HOME=${t}/agents" "DSH_SUPERAGENT_FRICTION_LOGS=${val}"
  done
  check_home_eq "off with custom DSH_AGENTS_HOME" "${ep_sa}" "/custom/agents" "" "DSH_AGENTS_HOME=/custom/agents" "DSH_SUPERAGENT_FRICTION_LOGS=0"

  # Truthy values switch DSH_AGENTS_HOME on superagent (default or unset DSH_AGENTS_HOME).
  for val in 1 true TRUE yes Yes; do
    check_home_eq "on (${val})" "${ep_sa}" "${t}/agents-friction" "augmented: friction-log mode enabled" "DSH_AGENTS_HOME=${t}/agents" "DSH_SUPERAGENT_FRICTION_LOGS=${val}"
  done
  check_home_eq "on with unset DSH_AGENTS_HOME" "${ep_sa}" "${t}/agents-friction" "augmented: friction-log mode enabled" "DSH_SUPERAGENT_FRICTION_LOGS=1"

  # Non-superagent variant warns and ignores when enabled.
  check_home_eq "non-superagent warns and ignores" "${ep_other}" "${t}/agents" "only supported in the superagent variant; ignoring" "DSH_AGENTS_HOME=${t}/agents" "DSH_SUPERAGENT_FRICTION_LOGS=1"

  # Fail-closed cases: invalid booleans and custom DSH_AGENTS_HOME conflict.
  for val in maybe 2 on; do
    expect_friction_fail "invalid value (${val}) on superagent" "${ep_sa}" "DSH_SUPERAGENT_FRICTION_LOGS must be a boolean" "DSH_AGENTS_HOME=${t}/agents" "DSH_SUPERAGENT_FRICTION_LOGS=${val}"
    # Other variants ignore the variable whatever its value.
    check_home_eq "invalid value (${val}) on other variant warns and ignores" "${ep_other}" "${t}/agents" "only supported in the superagent variant; ignoring" "DSH_AGENTS_HOME=${t}/agents" "DSH_SUPERAGENT_FRICTION_LOGS=${val}"
  done
  # A trailing slash on the default path is not a custom DSH_AGENTS_HOME.
  check_home_eq "default path with trailing slash" "${ep_sa}" "${t}/agents-friction" "augmented: friction-log mode enabled" "DSH_AGENTS_HOME=${t}/agents//" "DSH_SUPERAGENT_FRICTION_LOGS=1"
  expect_friction_fail "custom DSH_AGENTS_HOME conflict" "${ep_sa}" "DSH_SUPERAGENT_FRICTION_LOGS cannot be combined with a custom DSH_AGENTS_HOME (/custom/agents)" "DSH_AGENTS_HOME=/custom/agents" "DSH_SUPERAGENT_FRICTION_LOGS=1"
  expect_friction_fail "empty DSH_AGENTS_HOME conflict" "${ep_sa}" "DSH_SUPERAGENT_FRICTION_LOGS cannot be combined with a custom DSH_AGENTS_HOME ()" "DSH_AGENTS_HOME=" "DSH_SUPERAGENT_FRICTION_LOGS=1"

  # Informational invocations skip friction-log handling completely.
  if ! out="$(env -i PATH="${PATH}" HOME="${t}/home" DSH_HOME="${t}/home" DSH_AUGMENTED_SEED=0 \
      "DSH_AGENTS_HOME=${t}/agents" DSH_SUPERAGENT_FRICTION_LOGS=invalid "${ep_sa}" --version 2>/dev/null)"; then
    echo "  is_info_cmd (--version) should skip DSH_SUPERAGENT_FRICTION_LOGS validation" >&2; rc=1
  elif ! printf '%s' "${out}" | node -e 'const e = JSON.parse(require("node:fs").readFileSync(0, "utf8")); process.exit(e.DSH_AGENTS_HOME === process.argv[1] ? 0 : 1)' "${t}/agents"; then
    echo "  is_info_cmd (--version) modified DSH_AGENTS_HOME" >&2; rc=1
  fi

  rm -rf "${t}"
  return "${rc}"
}
superagent_egress_overlay() {
  # Optional egress-allowlist proxy: pinned Squid, hardened, internal-only
  # network for deepseek-harness, private/metadata/tailnet IPs denied.
  local o=compose.superagent-egress.yaml conf=superagent/squid.conf
  yq '.services["egress-proxy"].image' "${o}" | grep -Eq '^ubuntu/squid:[0-9]+\.[0-9]+-[0-9]+\.[0-9]+_stable@sha256:[0-9a-f]{64}$' \
    && [[ "$(yq '.services["egress-proxy"].read_only' "${o}")" == true ]] \
    && [[ "$(yq '.services["egress-proxy"].cap_drop[0]' "${o}")" == ALL ]] \
    && yq '.services["egress-proxy"].security_opt[]' "${o}" | grep -qx 'no-new-privileges:true' \
    && [[ "$(yq '.networks["superagent-internal"].internal' "${o}")" == true ]] \
    && [[ "$(yq '.services.deepseek-harness.networks | join(",")' "${o}")" == superagent-internal ]] \
    && [[ "$(yq '.services.deepseek-harness.ports | length' "${o}")" == 0 ]] \
    && [[ "$(yq '.services.ingress.networks | sort | join(",")' "${o}")" == superagent-ingress,superagent-internal ]] \
    && [[ "$(yq '.services.ingress.ports | join(",")' "${o}")" == '127.0.0.1:${DSH_PORT:-3080}:3080' ]] \
    && [[ "$(yq '.services.ingress.read_only' "${o}")" == true ]] \
    && [[ "$(yq '.services.ingress.cap_drop[0]' "${o}")" == ALL ]] \
    && yq '.services.ingress.security_opt[]' "${o}" | grep -qx 'no-new-privileges:true' \
    && [[ "$(yq '.services.ingress.entrypoint | join(" ")' "${o}")" == 'node /opt/ingress-forward.cjs deepseek-harness 3080' ]] \
    && [[ "$(yq '.services["egress-proxy"].user' "${o}")" == 584792:584792 ]] \
    && [[ "$(yq '.services.deepseek-harness.environment.NODE_USE_ENV_PROXY' "${o}")" == 1 ]] \
    && grep -qE '^max_filedescriptors [0-9]+$' "${conf}" \
    && grep -qE '^acl allowed_domains dstdomain -n ' "${conf}" \
    && [[ "$(grep -E '^http_access ' "${conf}")" == "$(printf '%s\n' \
         'http_access deny !CONNECT' 'http_access deny !SSL_ports' 'http_access deny !allowed_domains' \
         'http_access deny private_nets' 'http_access allow allowed_domains' 'http_access deny all')" ]]
}
if command -v yq >/dev/null 2>&1; then
  check "superagent overlay: own project, own volumes, desktop off, bounded CPU/mem, no DSH_WORKSPACE, Docker socket or literal tokens" superagent_overlay
  check "superagent egress overlay: pinned hardened non-root Squid on internal network, refuses names off the allowlist before any DNS lookup, then private/metadata IPs, defaults to deny all; NODE_USE_ENV_PROXY; only the hardened ingress forwarder publishes the port" superagent_egress_overlay
else
  skip_or_strict "yq not installed (superagent overlay checks)"
fi
check "augmented-entrypoint unsets secret env vars before exec and never echoes them" superagent_secret_hygiene
check "superagent friction-log prompt wired only in superagent variant, compose and manifest" superagent_friction_logs
if command -v node >/dev/null; then
  check "augmented-entrypoint DSH_SECRET_<NAME>_FILE: exports secrets, preserves special chars, unsets _FILE, fails closed" entrypoint_secret_files_tests
  check "augmented-entrypoint DSH_SUPERAGENT_FRICTION_LOGS: opt-in toggle, non-superagent warning, fail-closed validation and conflicts" entrypoint_friction_logs_tests
else
  skip_or_strict "node not installed (augmented-entrypoint DSH_SECRET_<NAME>_FILE and DSH_SUPERAGENT_FRICTION_LOGS tests)"
fi

step "Sysbox DinD overlay (compose.dind-sysbox.yaml)"
# The overlay is checked against an allow-list: every key of both services
# and of the file is named here, so adding one (cap_add, security_opt,
# devices, pid, userns_mode, network_mode, ports, a volume...) fails until
# this check, the guide's security model and AGENTS.md are updated with it.
dind_sysbox_pin() {
  local line
  line="$(yq '.services.dind.image' compose.dind-sysbox.yaml)"
  grep -Eq '^docker\.io/library/docker:29\.[0-9]+\.[0-9]+-dind@sha256:[0-9a-f]{64}$' <<<"${line}" \
    || { echo "  dind image must be docker.io/library/docker:29.<Y.Z>-dind@sha256:<digest>, got ${line}" >&2; return 1; }
}
# keys_are <file> <yq path> <expected keys, sorted, comma-separated>
keys_are() {
  local got
  got="$(yq "$2 | keys | sort | join(\",\")" "$1")"
  [[ "${got}" == "$3" ]] || { echo "  $1 $2: keys ${got}, expected $3" >&2; return 1; }
}
# value_is <file> <yq expression> <expected>
value_is() {
  local got
  got="$(yq "$2" "$1")"
  [[ "${got}" == "$3" ]] || { echo "  $1 $2: ${got}, expected $3" >&2; return 1; }
}
# The /workspace source a compose file mounts into one of its services.
workspace_of() { yq ".services.\"$2\".volumes[] | select(test(\":/workspace\$\"))" "$1"; }
dind_sysbox_overlay() {
  local o=compose.dind-sysbox.yaml
  keys_are "${o}" '.' services,volumes \
    && keys_are "${o}" '.services' deepseek-harness,dind \
    && keys_are "${o}" '.volumes' dind-certs-ca,dind-certs-client,dind-data \
    && value_is "${o}" '[.volumes[]] | all_c(. == null)' true \
    && keys_are "${o}" '.services.dind' entrypoint,environment,healthcheck,image,privileged,restart,runtime,volumes \
    && value_is "${o}" '.services.dind.runtime' sysbox-runc \
    && value_is "${o}" '.services.dind.privileged' false \
    && value_is "${o}" '.services.dind.entrypoint | join(" ")' '/bin/sh /usr/local/bin/dind-guard.sh' \
    && value_is "${o}" '.services.dind.healthcheck.test | join(" ")' 'CMD /bin/sh /usr/local/bin/dind-guard.sh check' \
    && value_is "${o}" '.services.dind.environment | to_entries | map(.key + "=" + .value) | join(",")' \
         'DOCKER_TLS_CERTDIR=/certs,DOCKER_TLS_SAN=DNS:dind' \
    && value_is "${o}" '.services.dind.volumes | join(",")' \
         "./dind/dind-guard.sh:/usr/local/bin/dind-guard.sh:ro,dind-certs-ca:/certs/ca,dind-certs-client:/certs/client,dind-data:/var/lib/docker,$(workspace_of compose.yaml deepseek-harness)" \
    && keys_are "${o}" '.services.deepseek-harness' depends_on,environment,volumes \
    && value_is "${o}" '.services.deepseek-harness.environment | to_entries | map(.key + "=" + .value) | join(",")' \
         'DOCKER_HOST=tcp://dind:2376,DOCKER_TLS_VERIFY=1,DOCKER_CERT_PATH=/certs/client' \
    && value_is "${o}" '.services.deepseek-harness.volumes | join(",")' 'dind-certs-client:/certs/client:ro' \
    && value_is "${o}" '.services.deepseek-harness.depends_on | to_entries | map(.key + "=" + .value.condition) | join(",")' \
         'dind=service_healthy'
}
dind_sysbox_superagent() {
  # Replaces dind's /workspace with the Superagent's own, and nothing else.
  local o=compose.dind-sysbox.superagent.yaml
  keys_are "${o}" '.' services \
    && keys_are "${o}" '.services' dind \
    && keys_are "${o}" '.services.dind' volumes \
    && value_is "${o}" '.services.dind.volumes | join(",")' "$(workspace_of compose.superagent.yaml deepseek-harness)"
}
dind_guard() {
  # Rules before dockerd, for IPv6 too, fail closed (including when a family
  # has no subnet to drop), checked by the healthcheck, the image's
  # entrypoint unchanged.
  local g=dind/dind-guard.sh
  sh -n "${g}" \
    && grep -qx 'set -eu' "${g}" \
    && grep -qF '[ "${added}" -gt 0 ] || {' "${g}" \
    && grep -qF 'links="$(ip -o link show up)"' "${g}" \
    && grep -qF 'guard "${ip6t}" inet6' "${g}" \
    && grep -qF -- '--icmpv6-type "${type}" -j RETURN' "${g}" \
    && grep -qF 'while read -r t; do check_family "${t}"; done < "${state}"' "${g}" \
    && grep -qx 'exec dockerd-entrypoint.sh "\$@"' "${g}" \
    && grep -qF -- '-A DIND-GUARD -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN' "${g}" \
    && grep -qF -- '-A DIND-GUARD -d "${net}" -j DROP' "${g}" \
    && grep -qF -- '-A DIND-GUARD-API -p tcp -m multiport --dports 2375,2376 -j DROP' "${g}" \
    && for c in 'FORWARD 1 -j DIND-GUARD' 'OUTPUT 1 -j DIND-GUARD' 'INPUT 1 -j DIND-GUARD-API'; do
         grep -qF -- "-t mangle -I ${c}" "${g}" || return 1
       done \
    && ! grep -qF 'scope link |' "${g}"
}
if command -v yq >/dev/null 2>&1; then
  check "Sysbox DinD image pinned by 29.x-dind tag+digest" dind_sysbox_pin
  check "Sysbox DinD overlay: exactly the allowed keys; sysbox-runc, unprivileged, guarded, TLS, compose.yaml's workspace, no Harness home" dind_sysbox_overlay
  check "Sysbox DinD Superagent companion: only dind's /workspace, the Superagent's own" dind_sysbox_superagent
else
  skip_or_strict "yq not installed (Sysbox DinD overlay checks)"
fi
check "dind-guard.sh: parses, fails closed, firewalls before exec'ing the image's entrypoint" dind_guard

step "Kata DinD overlay (compose.dind-kata.yaml)"
# Same strict allow-list discipline as compose.dind-sysbox.yaml: every key of
# both services and of the file is checked here, plus pin parity with Sysbox.
dind_kata_pin() {
  local sysbox_img kata_img
  sysbox_img="$(yq '.services.dind.image' compose.dind-sysbox.yaml)"
  kata_img="$(yq '.services.dind.image' compose.dind-kata.yaml)"
  [[ "${kata_img}" == "${sysbox_img}" ]] \
    || { echo "  compose.dind-kata.yaml dind image '${kata_img}' differs from compose.dind-sysbox.yaml '${sysbox_img}'" >&2; return 1; }
}
dind_kata_overlay() {
  local o=compose.dind-kata.yaml
  keys_are "${o}" '.' services,volumes \
    && keys_are "${o}" '.services' deepseek-harness,dind \
    && keys_are "${o}" '.volumes' dind-certs-ca,dind-certs-client,dind-kata-data \
    && value_is "${o}" '[.volumes[]] | all_c(. == null)' true \
    && keys_are "${o}" '.services.dind' cap_add,device_cgroup_rules,entrypoint,environment,healthcheck,image,privileged,restart,runtime,security_opt,tmpfs,volumes \
    && value_is "${o}" '.services.dind.runtime' kata \
    && value_is "${o}" '.services.dind.privileged' false \
    && value_is "${o}" '.services.dind.cap_add | join(",")' ALL \
    && value_is "${o}" '.services.dind.security_opt | join(",")' 'apparmor=unconfined,seccomp=unconfined' \
    && value_is "${o}" '.services.dind.device_cgroup_rules | join(",")' 'a *:* rwm' \
    && value_is "${o}" '.services.dind.tmpfs | join(",")' '/var/lib/docker' \
    && value_is "${o}" '.services.dind.entrypoint | join(" ")' '/bin/sh /usr/local/bin/dind-kata-entrypoint.sh' \
    && value_is "${o}" '.services.dind.healthcheck.test | join(" ")' 'CMD /bin/sh /usr/local/bin/dind-kata-entrypoint.sh check' \
    && value_is "${o}" '.services.dind.environment | to_entries | map(.key + "=" + .value) | join(",")' \
         'DOCKER_TLS_CERTDIR=/certs,DOCKER_TLS_SAN=DNS:dind,DSH_DIND_KATA_DISK_SIZE=${DSH_DIND_KATA_DISK_SIZE:-20G},DSH_DIND_KATA_DNS=${DSH_DIND_KATA_DNS:-}' \
    && value_is "${o}" '.services.dind.volumes | join(",")' \
         "./dind/dind-kata-entrypoint.sh:/usr/local/bin/dind-kata-entrypoint.sh:ro,./dind/dind-guard.sh:/usr/local/bin/dind-guard.sh:ro,dind-certs-ca:/certs/ca,dind-certs-client:/certs/client,dind-kata-data:/var/lib/docker-backing,$(workspace_of compose.yaml deepseek-harness)" \
    && keys_are "${o}" '.services.deepseek-harness' depends_on,environment,volumes \
    && value_is "${o}" '.services.deepseek-harness.environment | to_entries | map(.key + "=" + .value) | join(",")' \
         'DOCKER_HOST=tcp://dind:2376,DOCKER_TLS_VERIFY=1,DOCKER_CERT_PATH=/certs/client' \
    && value_is "${o}" '.services.deepseek-harness.volumes | join(",")' 'dind-certs-client:/certs/client:ro' \
    && value_is "${o}" '.services.deepseek-harness.depends_on | to_entries | map(.key + "=" + .value.condition) | join(",")' \
         'dind=service_healthy'
}
dind_kata_superagent() {
  # Replaces dind's /workspace with the Superagent's own, and nothing else.
  local o=compose.dind-kata.superagent.yaml
  keys_are "${o}" '.' services \
    && keys_are "${o}" '.services' dind \
    && keys_are "${o}" '.services.dind' volumes \
    && value_is "${o}" '.services.dind.volumes | join(",")' "$(workspace_of compose.superagent.yaml deepseek-harness)"
}
# ci.yml downloads kata-static with its own KATA_VER and amd64 sha256 (Renovate
# cannot bump a pin that needs a new digest): they must equal the guide's.
dind_kata_ci_pin() {
  local ci_ver doc_ver ci_sha
  ci_ver="$(sed -n 's/^ *KATA_VER=\(.*\)$/\1/p' .github/workflows/ci.yml | head -n 1)"
  doc_ver="$(sed -n 's/^KATA_VER=\(.*\)$/\1/p' docs/kata-docker.md | head -n 1)"
  ci_sha="$(grep -o '[0-9a-f]\{64\}  /tmp/kata-static\.tar\.zst' .github/workflows/ci.yml | cut -c1-64)"
  [[ -n "${ci_ver}" && "${ci_ver}" == "${doc_ver}" ]] \
    || { echo "  KATA_VER differs: ci.yml '${ci_ver}', docs/kata-docker.md '${doc_ver}'" >&2; return 1; }
  [[ "${ci_sha}" =~ ^[0-9a-f]{64}$ ]] \
    || { echo "  ci.yml's kata-static sha256 not found" >&2; return 1; }
  grep -qF "amd64) KATA_SHA256=${ci_sha}" docs/kata-docker.md \
    || { echo "  ci.yml's kata-static amd64 sha256 is not the one in docs/kata-docker.md" >&2; return 1; }
}
dind_kata_entrypoint() {
  local e=dind/dind-kata-entrypoint.sh
  sh -n "${e}" \
    && grep -qx 'set -eu' "${e}" \
    && grep -qF "grep -Eq '^[1-9][0-9]*[GMK]\$'" "${e}" \
    && grep -qF '127\.0\.0\.11' "${e}" \
    && grep -qF 'mkfs.ext4 -q -F -L dind-data "${tmp}"' "${e}" \
    && grep -qF 'mv "${tmp}" "${img}"' "${e}" \
    && grep -qF 'e2fsck -p "${img}"' "${e}" \
    && grep -qF '[ "$(fs_type_of "${target}")" = ext4 ]' "${e}" \
    && grep -qx 'exec /bin/sh "${guard}" "\$@"' "${e}"
}
if command -v yq >/dev/null 2>&1; then
  check "Kata DinD image matches Sysbox DinD pin" dind_kata_pin
  check "Kata DinD overlay: exactly the allowed keys; kata runtime, privileged=false, explicit guest caps, ext4 loop backing, guarded, TLS, compose.yaml's workspace, no Harness home" dind_kata_overlay
  check "Kata DinD Superagent companion: only dind's /workspace, the Superagent's own" dind_kata_superagent
else
  skip_or_strict "yq not installed (Kata DinD overlay checks)"
fi
check "Kata DinD: KATA_VER and amd64 sha256 in ci.yml equal docs/kata-docker.md" dind_kata_ci_pin
check "dind-kata-entrypoint.sh: parses, fails closed, validates disk size, mounts ext4 loop, execs dind-guard.sh" dind_kata_entrypoint

step "Pocket ID sign-in overlay (compose.pocket-id.yaml)"
pocket_id_pin() {
  local line
  line="$(yq '.services.pocket-id.image' compose.pocket-id.yaml)"
  grep -Eq '^ghcr\.io/pocket-id/pocket-id:v[0-9]+\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}$' <<<"${line}" \
    || { echo "  pocket-id image must be ghcr.io/pocket-id/pocket-id:v<X.Y.Z>@sha256:<digest>, got ${line}" >&2; return 1; }
}
pocket_id_overlay() {
  # Hardened like the image, loopback-only behind the TLS proxy, and the dsh
  # side only gains the OIDC settings and its client secret.
  [[ "$(yq '.services.pocket-id.read_only' compose.pocket-id.yaml)" == true ]] \
    && [[ "$(yq '.services.pocket-id.cap_drop[0]' compose.pocket-id.yaml)" == ALL ]] \
    && yq '.services.pocket-id.security_opt[]' compose.pocket-id.yaml | grep -qx 'no-new-privileges:true' \
    && yq '.services.pocket-id.ports[]' compose.pocket-id.yaml | grep -Eq '^127\.0\.0\.1:' \
    && yq '.services.pocket-id.secrets[]' compose.pocket-id.yaml | grep -qx 'pocket_id_encryption_key' \
    && yq '.services.pocket-id.secrets[]' compose.pocket-id.yaml | grep -qx 'pocket_id_api_key' \
    && [[ "$(yq '.services.deepseek-harness | keys | sort | join(",")' compose.pocket-id.yaml)" == depends_on,environment,secrets ]] \
    && [[ "$(yq '.services.deepseek-harness.environment.DSH_OIDC_CLIENT_SECRET_FILE' compose.pocket-id.yaml)" == /run/secrets/dsh_oidc_client_secret ]]
}
pocket_id_settings() {
  # Settings a silent change of which would weaken the deployment.
  local o=compose.pocket-id.yaml
  [[ "$(yq '.services.pocket-id.environment.ALLOW_USER_SIGNUPS' "${o}")" == disabled ]] \
    && [[ "$(yq '.services.pocket-id.environment.EMAILS_VERIFIED' "${o}")" == true ]] \
    && [[ "$(yq '.services.pocket-id.environment.ANALYTICS_DISABLED' "${o}")" == true ]] \
    && [[ "$(yq '.services.pocket-id.environment.TRUST_PROXY' "${o}")" == true ]] \
    && yq '.services.pocket-id.environment.ENCRYPTION_KEY_FILE' "${o}" | grep -qx '/run/secrets/pocket_id_encryption_key' \
    && ! grep -Eq '^[^#]*ENCRYPTION_KEY: *[A-Za-z0-9+/=]{10,}' "${o}"
}
if command -v yq >/dev/null 2>&1; then
  check "Pocket ID image pinned by tag+digest" pocket_id_pin
  check "overlay keeps Pocket ID hardened, loopback-only, mounts both secrets, and only adds OIDC env/secret to dsh" pocket_id_overlay
  check "Pocket ID stays sign-up-free, verified-email, telemetry-free, proxy-aware, key from a secret" pocket_id_settings
else
  skip_or_strict "yq not installed (Pocket ID overlay checks)"
fi
check "pocket-id-setup.sh generates the key with openssl and never prints it" bash -c '! grep -q "cat \"\${key}\"" scripts/pocket-id-setup.sh'
pocket_id_bootstrap() {
  # The declarative setup must stay declarative: a one-shot service on the
  # `setup` profile, the admin API key only there and in pocket-id (never in
  # dsh), a fixed client id, and the script must not echo either secret.
  local o=compose.pocket-id.yaml
  yq -e '.services["pocket-id-bootstrap"]' "${o}" >/dev/null \
    && yq '.services["pocket-id-bootstrap"].profiles[]' "${o}" | grep -qx setup \
    && yq '.services["pocket-id-bootstrap"].secrets[]' "${o}" | grep -qx pocket_id_api_key \
    && yq '.services["pocket-id"].secrets[]' "${o}" | grep -qx pocket_id_api_key \
    && ! yq '.services.deepseek-harness.secrets[]' "${o}" | grep -qx pocket_id_api_key \
    && [[ "$(yq '.services.deepseek-harness.environment.DSH_OIDC_CLIENT_ID' "${o}")" == dsh ]] \
    && [[ "$(yq '.services["pocket-id"].environment.STATIC_API_KEY_FILE' "${o}")" == /run/secrets/pocket_id_api_key ]] \
    && ! grep -Eq 'echo .*\$\{?(api_key|client_secret)' scripts/pocket-id-bootstrap.sh
}
if command -v yq >/dev/null 2>&1; then
  check "bootstrap: setup profile only, API key in pocket-id and bootstrap only (never dsh), fixed client id" pocket_id_bootstrap
else
  skip_or_strict "yq not installed (bootstrap checks)"
fi

step "tsdproxy tailnet overlay (compose.tsdproxy.yaml)"
tsdproxy_overlay() {
  local o=compose.tsdproxy.yaml cfg=tsdproxy/tsdproxy.yaml
  yq '.services.tsdproxy.image' "${o}" | grep -Eq '^almeidapaulopt/tsdproxy:2\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}$' \
    && ! yq '.services.tsdproxy | has("ports")' "${o}" | grep -qx true \
    && [[ "$(yq '.services.deepseek-harness.ports | length' "${o}")" == 1 ]] \
    && yq '.services.deepseek-harness.ports[0]' "${o}" | grep -Eq '^127\.0\.0\.1:.*:6080$' \
    && [[ "$(yq '.http.hostname' "${cfg}")" == localhost ]] \
    && [[ "$(yq '.docker.local.tryDockerInternalNetwork' "${cfg}")" == true ]]
}
if command -v yq >/dev/null 2>&1; then
  check "tsdproxy overlay: 2.x digest-pinned, noVNC loopback-only, admin dashboard on loopback (localhost: 127.0.0.1 is rewritten; smoke-tsdproxy.sh)" tsdproxy_overlay
else
  skip_or_strict "yq not installed (tsdproxy overlay checks)"
fi

step "Docker Compose overlay merges"
compose_merges() {
  docker compose -f compose.yaml config -q \
    && docker compose -f compose.yaml -f compose.bwrap.yaml config -q \
    && docker compose -f compose.yaml -f compose.dind-sysbox.yaml config -q \
    && docker compose -f compose.yaml -f compose.dind-kata.yaml config -q \
    && docker compose -f compose.yaml -f compose.superagent.yaml config -q \
    && docker compose -f compose.yaml -f compose.bwrap.yaml -f compose.superagent.yaml config -q \
    && docker compose -f compose.yaml -f compose.superagent.yaml -f compose.dind-sysbox.yaml -f compose.dind-sysbox.superagent.yaml config -q \
    && docker compose -f compose.yaml -f compose.bwrap.yaml -f compose.superagent.yaml -f compose.dind-sysbox.yaml -f compose.dind-sysbox.superagent.yaml config -q \
    && docker compose -f compose.yaml -f compose.superagent.yaml -f compose.dind-kata.yaml -f compose.dind-kata.superagent.yaml config -q \
    && docker compose -f compose.yaml -f compose.bwrap.yaml -f compose.superagent.yaml -f compose.dind-kata.yaml -f compose.dind-kata.superagent.yaml config -q \
    && docker compose -f compose.yaml -f compose.superagent.yaml -f compose.superagent-egress.yaml config -q \
    && env DSH_AUTH_PUBLIC_URL=https://id.example.com DSH_AUTH_OWNER=owner \
         DSH_OIDC_PUBLIC_URL=https://dsh.example.com DSH_OIDC_ALLOWED_EMAILS=a@b.c \
         POCKET_ID_HOST=id.example.com POCKET_ID_ADDRESS=127.0.0.1 \
         docker compose -f compose.yaml -f compose.pocket-id.yaml config -q \
    && env DSH_AUTH_PUBLIC_URL=https://id.example.com DSH_AUTH_OWNER=owner \
         DSH_OIDC_PUBLIC_URL=https://dsh.example.com DSH_OIDC_ALLOWED_EMAILS=a@b.c \
         POCKET_ID_HOST=id.example.com POCKET_ID_ADDRESS=127.0.0.1 \
         DSH_TRUSTED_HOST=dsh.example.com \
         docker compose -f compose.yaml -f compose.pocket-id.yaml -f compose.tsdproxy.yaml config -q
}
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  check "all Docker Compose overlay combinations merge cleanly (docker compose config -q)" compose_merges
else
  skip_or_strict "docker compose not installed (overlay merge check)"
fi

step "CI build trigger covers the image's inputs"
ci_trigger_covers_copies() {
  # ci.yml builds the image only when a changed file matches its pattern:
  # every scripts/ file the Dockerfile COPYs, and every file the smoke tests
  # use, must match, or an edit to it would ship untested. (The extractor reads
  # the pattern of the `image_files` line, which leaves out
  # scripts/smoke-dind-kata.sh: it tests the sidecar, not the image.)
  local pattern f missing=0
  pattern="$(grep -E '^ *if grep -Eq .* <<<"\$\{image_files\}"; then$' .github/workflows/ci.yml | cut -d"'" -f2)"
  [[ -n "${pattern}" ]] || { echo "  image_changed pattern not found in ci.yml" >&2; return 1; }
  while read -r f; do
    grep -Eq "${pattern}" <<<"${f}" || { echo "  ${f} is used by the build or smoke tests but does not trigger it" >&2; missing=1; }
  done < <(
    grep -E '^COPY ' Dockerfile | grep -oE 'scripts/[A-Za-z0-9._-]+'
    printf '%s\n' scripts/smoke.sh scripts/smoke-github-login.mjs scripts/smoke-oidc.mjs scripts/smoke-egress.sh \
      compose.yaml compose.superagent.yaml compose.superagent-egress.yaml superagent/squid.conf superagent/ingress-forward.cjs superagent/friction-log.md
  )
  return "${missing}"
}
check "every scripts/ file the Dockerfile COPYs, and every file the smoke tests use, triggers the image build in ci.yml" ci_trigger_covers_copies

step "weekly rebuild refreshes Debian packages"
apt_refresh_wired() {
  # Both builds of a job (smoke test, push) must pass the same APT_REFRESH,
  # and the apt layer must come after the ARG, or the weekly run keeps the
  # cached apt layer forever.
  [[ "$(grep -cF "APT_REFRESH=\${{ (github.event_name == 'schedule' || github.event_name == 'workflow_dispatch') && github.run_id || '' }}" .github/workflows/ci.yml)" == 2 ]] \
    && awk '/^ARG APT_REFRESH=$/ { seen = 1 } seen && /apt-get update/ { found = 1; exit } END { exit !found }' Dockerfile
}
check "APT_REFRESH (run id on schedule/dispatch) reaches both CI builds, before the apt layer" apt_refresh_wired

step "GitHub Actions SHA pinning"
actions_sha_pinned() {
  local bad_lines
  bad_lines="$(grep -En '^[[:space:]]*-?[[:space:]]*uses:[[:space:]]*' .github/workflows/*.yml \
    | grep -Ev 'uses:[[:space:]]*[^[:space:]@]+@[0-9a-f]{40}([[:space:]]|$)' || true)"
  if [[ -n "${bad_lines}" ]]; then
    echo "  unpinned GitHub Action(s):" >&2
    echo "${bad_lines}" >&2
    return 1
  fi
}
check "every GitHub Action in .github/workflows/ is pinned to a 40-hex commit SHA" actions_sha_pinned

# renovate.yml runs on a ticked Dependency Dashboard box by matching the issue
# title; a dashboard rename in renovate.json5 must carry over, or ticks go unheard.
renovate_dashboard_title_wired() {
  local title
  title="$(grep -oE "^ +title: '[^']+'," renovate.json5 | head -1 | cut -d"'" -f2)"
  [[ -n "${title}" ]] || { echo "  no dependencyDashboard title in renovate.json5" >&2; return 1; }
  grep -qF "github.event.issue.title == '${title}'" .github/workflows/renovate.yml \
    || { echo "  renovate.yml does not match the dashboard title '${title}'" >&2; return 1; }
}
check "renovate.yml checkbox trigger matches the Dependency Dashboard title" renovate_dashboard_title_wired

step "renovate config"
if command -v npx >/dev/null 2>&1 && (( online )); then
  check "renovate.json5 valid" npx --yes --package renovate@44 -- renovate-config-validator --strict --no-global renovate.json5
  renovate_versioning() {
    # Run the upstream pins' versioning regexes through Renovate's own
    # comparison: a wrong order fails silently (no PR is ever proposed).
    # shellcheck disable=SC2016  # expanded by the inner sh, inside npx
    npx --yes --package renovate@44 -- sh -c \
      'node scripts/test-renovate-versioning.mjs "$(dirname "$(readlink -f "$(command -v renovate)")")"'
  }
  check "renovate orders upstream tags as upstream releases them" renovate_versioning
else
  skip "renovate-config-validator (offline; pass --online)"
fi

step "linters"
if command -v hadolint >/dev/null 2>&1; then
  check "hadolint" hadolint Dockerfile
else
  skip_or_strict "hadolint not installed"
fi
if command -v shellcheck >/dev/null 2>&1; then
  check "shellcheck" shellcheck -x scripts/*.sh scripts/augmented-entrypoint scripts/augmented-bash-env dind/dind-guard.sh dind/dind-kata-entrypoint.sh
else
  skip_or_strict "shellcheck not installed"
fi
check "augmented-bash-env parses (bash -n)" bash -n scripts/augmented-bash-env
check "refresh-checksums.py compiles" python3 -m py_compile scripts/refresh-checksums.py
check "install-dsh-plugins.mjs parses" node --check scripts/install-dsh-plugins.mjs
check "augmented-entrypoint parses (sh -n)" sh -n scripts/augmented-entrypoint
check "augmented-render-agents.mjs parses" node --check scripts/augmented-render-agents.mjs
check "smoke-always-on.mjs parses" node --check scripts/smoke-always-on.mjs
check "smoke-github-login.mjs parses" node --check scripts/smoke-github-login.mjs
check "smoke-oidc.mjs parses" node --check scripts/smoke-oidc.mjs
check "patch-dsh-fence.mjs parses" node --check scripts/patch-dsh-fence.mjs
check "test-dsh-fence.mjs parses" node --check scripts/test-dsh-fence.mjs
check "patch-dsh-tool-jobs.mjs parses" node --check scripts/patch-dsh-tool-jobs.mjs
check "test-dsh-tool-jobs.mjs parses" node --check scripts/test-dsh-tool-jobs.mjs
check "check-superagent-deps.mjs parses" node --check scripts/check-superagent-deps.mjs
check "test-renovate-versioning.mjs parses" node --check scripts/test-renovate-versioning.mjs
superagent_deps_checked() {
  # The fork's lockfile is the only source of the plugin's production
  # dependencies: the build checks the installed tree against it.
  grep -qF 'corepack pnpm --dir "${pkg}" list --prod --json --depth Infinity --lockfile-only > /tmp/superagent-locked.json;' Dockerfile \
    && grep -qF 'node /tmp/superagent-build-home/check-superagent-deps.mjs "${pkg}" /tmp/superagent-locked.json;' Dockerfile \
    && grep -qF 'SUPERAGENT GUARD:' scripts/check-superagent-deps.mjs \
    && [[ ! -e tools/superagent ]]
}
check "superagent production deps: checked against the fork's lockfile, no tools/superagent" superagent_deps_checked

if (( online )); then
  step "npm registry resolution"
  tmp="$(mktemp -d)"
  cp tools/npm/package.json tools/npm/package-lock.json "${tmp}/"
  if (cd "${tmp}" && npm ci --dry-run --ignore-scripts --no-audit --no-fund --cache "${tmp}/.cache" >/dev/null 2>&1); then
    ok "npm ci --dry-run"
  else
    bad "npm ci --dry-run"
  fi
  rm -rf "${tmp}"

  step "python wheels (cp313, x86_64 + aarch64)"
  BASE_GLIBC_MINOR=41  # glibc 2.41 of node:24-trixie, the upstream base
  for arch in x86_64 aarch64; do
    # pip does not expand --platform tags: list every glibc minor the image
    # accepts, from the base's glibc (trixie: 2.41) down, plus the legacy aliases.
    # A gap here rejects wheels the image would install (e.g. manylinux_2_38).
    # Lower BASE_GLIBC_MINOR if the base OS moves to an older glibc.
    plats=()
    for ((m = BASE_GLIBC_MINOR; m >= 5; m--)); do
      plats+=(--platform "manylinux_2_${m}_${arch}")
    done
    for t in manylinux2014 manylinux2010 manylinux1; do
      plats+=(--platform "${t}_${arch}")
    done
    dl="$(mktemp -d)"
    if python3 -m pip download --quiet --disable-pip-version-check --no-cache-dir --only-binary=:all: \
        --python-version 3.13 --implementation cp --abi cp313 "${plats[@]}" \
        -d "${dl}" -r tools/python/requirements.txt >/dev/null 2>&1; then
      ok "wheels resolve for ${arch}"
    else
      bad "wheels missing for ${arch} (rerun: pip download ... --platform manylinux_2_28_${arch})"
    fi
    rm -rf "${dl}"
  done

  step "Pocket ID pin matches the registry"
  pocket_id_registry_pin() {
    local ref tag digest repo token remote
    ref="$(yq '.services.pocket-id.image' compose.pocket-id.yaml)"
    [[ "${ref}" == *@sha256:* ]] || { echo "  invalid pocket-id image ref: '${ref}'" >&2; return 1; }
    tag="${ref%%@*}"; tag="${tag##*:}"
    digest="${ref##*@}"
    repo="pocket-id/pocket-id"
    token="$(curl -fsSL "https://ghcr.io/token?scope=repository:${repo}:pull&service=ghcr.io" | jq -r .token)" \
      || return 1
    remote="$(curl -fsSI -H "Authorization: Bearer ${token}" \
      -H 'Accept: application/vnd.oci.image.index.v1+json' \
      "https://ghcr.io/v2/${repo}/manifests/${tag}" \
      | tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p')"
    [[ -n "${digest}" && "${remote}" == "${digest}" ]] || { echo "  ${tag} is ${remote:-unknown}, pinned ${digest:-missing}" >&2; return 1; }
  }
  if command -v yq >/dev/null 2>&1; then
    check "pocket-id:<tag> still resolves to the pinned digest" pocket_id_registry_pin
  else
    skip_or_strict "yq not installed (Pocket ID registry pin check)"
  fi

  step "Sysbox DinD pin matches the registry"
  dind_registry_pin() {
    local ref tag digest token remote
    if command -v yq >/dev/null 2>&1; then
      ref="$(yq '.services.dind.image' compose.dind-sysbox.yaml)"
    else
      ref="$(sed -n 's/^[[:space:]]*image:[[:space:]]*//p' compose.dind-sysbox.yaml | head -n1)"
    fi
    [[ "${ref}" == *@sha256:* ]] || { echo "  invalid dind image ref: '${ref}'" >&2; return 1; }
    tag="${ref%%@*}"; tag="${tag##*:}"
    digest="${ref##*@}"
    token="$(curl -fsSL "https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/docker:pull" | jq -r .token)" \
      || return 1
    remote="$(curl -fsSI -H "Authorization: Bearer ${token}" \
      -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
      "https://registry-1.docker.io/v2/library/docker/manifests/${tag}" \
      | tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p')"
    [[ -n "${digest}" && "${remote}" == "${digest}" ]] || { echo "  docker:${tag} is ${remote:-unknown}, pinned ${digest:-missing}" >&2; return 1; }
  }
  check "docker:<tag> still resolves to the pinned digest" dind_registry_pin

  step "cross-site page-load patch against the pinned dsh"
  # The build runs the same test on the base image's file; this catches an
  # upstream change before a build is spent on it.
  fence_test() {
    local version tmp rc=0
    version="$(base_dsh_version_of "$(base_tag_of "$(base_pin DEFAULT)")")"
    tmp="$(mktemp -d)"
    { curl -fsSL "https://registry.npmjs.org/@deepseek-ai/dsh-client-connection/-/dsh-client-connection-${version}.tgz" \
        | tar -xz -C "${tmp}" \
        && node scripts/test-dsh-fence.mjs "${tmp}/package/lib/index.js"; } || rc=$?
    rm -rf "${tmp}"
    return "${rc}"
  }
  check "test-dsh-fence.mjs passes on dsh-client-connection of the pinned dsh" fence_test

  step "job_output wait-visibility patch against the pinned dsh"
  tool_jobs_test() {
    local version tmp rc=0
    version="$(base_dsh_version_of "$(base_tag_of "$(base_pin DEFAULT)")")"
    tmp="$(mktemp -d)"
    { curl -fsSL "https://registry.npmjs.org/@deepseek-ai/dsh-tool-jobs/-/dsh-tool-jobs-${version}.tgz" \
        | tar -xz -C "${tmp}" \
        && node scripts/test-dsh-tool-jobs.mjs "${tmp}/package/lib/index.js"; } || rc=$?
    rm -rf "${tmp}"
    return "${rc}"
  }
  check "test-dsh-tool-jobs.mjs passes on dsh-tool-jobs of the pinned dsh" tool_jobs_test

  step "release binary checksums (download + cross-check)"
  check "checksums match downloads and upstream-published sums" python3 scripts/refresh-checksums.py --verify
fi

echo
if (( failures )); then
  echo "static-check: ${failures} failure(s)" >&2
  exit 1
fi
echo "static-check: all passed"
