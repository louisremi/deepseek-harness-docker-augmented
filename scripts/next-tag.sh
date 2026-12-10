#!/usr/bin/env bash
# Print the next release tag: <X-rN>-<suffix>.<N> (the default variant's tag),
# where N is one more than the highest N already published on Docker Hub for
# this upstream release, across all variants (they share the counter). The
# other variants' tags for the same N: `release-plan.sh variant-tags <tag>`.
#
#   scripts/next-tag.sh [repository]      default: IMAGE_REPO from tag-scheme.sh
#
# Anonymous Docker Hub API access is enough (public repository). A repository
# that does not exist yet yields N=1.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/tag-scheme.sh
. "${root}/scripts/tag-scheme.sh"
repo="${1:-${IMAGE_REPO}}"

release="$("${root}/scripts/release-plan.sh" upstream-tag)"

# Build the variant-base and infix groups from tag-scheme.sh so adding a new
# variant or infix there automatically flows into tag discovery.
bases=()
infixes=()
for v in "${VARIANTS[@]}"; do
  b="${VARIANT_BASE[${v}]}"
  if [[ "${b}" != default && " ${bases[*]} " != *" ${b} "* ]]; then bases+=("${b}"); fi
  inf="${VARIANT_INFIX[${v}]}"
  if [[ -n "${inf}" && " ${infixes[*]} " != *" ${inf} "* ]]; then infixes+=("${inf}"); fi
done
base_re=""
(( ${#bases[@]} )) && base_re="(-($(IFS='|'; printf '%s' "${bases[*]}"))\\.[0-9]+)?"
infix_re=""
(( ${#infixes[@]} )) && infix_re="($(IFS='|'; printf '%s' "${infixes[*]}"))?"
re="^${release//./\\.}${base_re}${infix_re}-${TAG_SUFFIX}\\.[1-9][0-9]*$"

url="https://hub.docker.com/v2/repositories/${repo}/tags?page_size=100&name=${release}-"
max=0
while [[ -n "${url}" && "${url}" != null ]]; do
  # 404 = repository does not exist yet; any other failure aborts (never guess N,
  # or a later run could overwrite an existing tag).
  out="$(curl --silent --retry 3 --retry-all-errors --max-time 30 --write-out '\n%{http_code}' "${url}" || true)"
  code="${out##*$'\n'}"
  body="${out%$'\n'*}"
  [[ "${code}" == 404 ]] && break
  if [[ "${code}" != 200 ]] || ! jq -e '.results' >/dev/null 2>&1 <<<"${body}"; then
    echo "Docker Hub tag listing failed (HTTP ${code}); refusing to guess the next tag" >&2
    exit 1
  fi
  while read -r name; do
    if [[ "${name}" =~ ${re} ]]; then
      n="${name##*.}"
      (( n > max )) && max="${n}"
    fi
  done < <(jq -r '.results[].name' <<<"${body}")
  url="$(jq -r '.next // empty' <<<"${body}")"
done

printf '%s-%s.%d\n' "${release}" "${TAG_SUFFIX}" "$((max + 1))"
