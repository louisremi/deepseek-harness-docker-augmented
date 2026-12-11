#!/usr/bin/env bash
# Test the egress-allowlist overlay (compose.superagent-egress.yaml) against a
# built superagent image, as docs/superagent.md runs it:
#
#   scripts/smoke-egress.sh <image>
#
# Brings up compose.yaml + compose.superagent.yaml + the overlay under a
# throwaway project, then checks that:
# - the panel answers on 127.0.0.1:${DSH_PORT} through the `ingress`
#   forwarder (deepseek-harness itself publishes nothing), with dsh's Host
#   fence intact;
# - deepseek-harness has no way out but the proxy: no direct TCP to a public
#   address, no DNS for public names;
# - egress-proxy lets HTTPS through to an allowlisted domain only, and refuses
#   other domains, plain HTTP, other ports, cloud metadata and private
#   addresses.
#
# Needs Docker with Compose >= 2.24, and Internet access (to pull Squid and to
# reach an allowlisted domain). CI runs it for the superagent variant.
set -Eeuo pipefail

image="${1:?usage: smoke-egress.sh <image>}"
root="$(cd "$(dirname "$0")/.." && pwd)"
suffix="${RANDOM}-$$"
project="dsh-augmented-smoke-egress-${suffix}"
# The overlay names its image by tag; give the image under test that name.
tag="smoke-egress-${suffix}"
local_ref="docker.io/louisremi/deepseek-harness-augmented:${tag}"

pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1" >&2; exit 1; }
free_port() {  # a loopback port nothing listens on, in bash alone
  local p
  for _ in $(seq 1 100); do
    p=$(( 20000 + RANDOM % 40000 ))
    (exec 3<>"/dev/tcp/127.0.0.1/${p}") 2>/dev/null || { printf '%s\n' "${p}"; return 0; }
  done
  fail "no free loopback port found"
}
port="$(free_port)"

compose() {
  DSH_PORT="${port}" DSH_AUGMENTED_TAG="${tag}" docker compose --project-name "${project}" \
    --project-directory "${root}" \
    -f "${root}/compose.yaml" -f "${root}/compose.superagent.yaml" -f "${root}/compose.superagent-egress.yaml" "$@"
}
# shellcheck disable=SC2317  # invoked by the trap
cleanup() {
  compose down --volumes --remove-orphans --timeout 10 >/dev/null 2>&1 || true
  docker image rm "${local_ref}" >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM

in_harness() { compose exec -T deepseek-harness sh -c "$1"; }
# The proxy's answer to a CONNECT (403 when Squid refuses), 000 if none.
connect_code() {  # connect_code <url> [curl args...]
  local url="$1"; shift
  in_harness "curl --silent --output /dev/null --max-time 20 --write-out '%{http_connect}' $* '${url}'" || true
}

docker tag "${image}" "${local_ref}"
# Quiet on success; on failure show compose's own error and each container's
# state, not only the logs of the containers that did start.
up_out="$(compose up --detach --quiet-pull 2>&1)" || {
  printf '%s\n' "${up_out}" >&2
  compose ps --all >&2 || true
  compose logs >&2 || true
  fail "the egress overlay did not start"
}

# 1. Ingress: the panel on the host's loopback, through the forwarder.
status=000
for _ in $(seq 1 90); do
  status="$(curl --silent --max-time 5 --output /dev/null --write-out '%{http_code}' "http://127.0.0.1:${port}/" || true)"
  [[ "${status}" == 401 ]] && break
  sleep 1
done
[[ "${status}" == 401 ]] || { compose logs >&2 || true; fail "127.0.0.1:${port} answered ${status}, expected dsh's 401 through ingress"; }
[[ -z "$(docker port "$(compose ps --quiet deepseek-harness)")" ]] || fail "deepseek-harness publishes a port itself"
host_code="$(curl --silent --max-time 5 --output /dev/null --write-out '%{http_code}' --header 'Host: evil.example' "http://127.0.0.1:${port}/" || true)"
[[ "${host_code}" == 403 ]] || fail "an undeclared Host through ingress gave ${host_code}, expected 403 (dsh's Host fence)"
pass "ingress: 127.0.0.1:${port} reaches dsh (401 signed out, 403 for another Host); deepseek-harness publishes no port"

# 2. No direct way out.
in_harness 'curl --noproxy "*" --silent --output /dev/null --max-time 10 https://1.1.1.1/' \
  && fail "deepseek-harness reached a public address directly (TCP, no proxy)"
in_harness 'getent hosts registry.npmjs.org >/dev/null' \
  && fail "deepseek-harness resolved a public name (DNS is a way out)"
pass "deepseek-harness: no direct TCP to a public address, no DNS for public names"

# 3. The proxy: allowlisted HTTPS only.
code="$(in_harness "curl --silent --output /dev/null --max-time 30 --write-out '%{http_code}' https://registry.npmjs.org/" || true)"
[[ "${code}" == 200 ]] || fail "an allowlisted domain (registry.npmjs.org) through egress-proxy gave ${code}, expected 200"
[[ "$(connect_code https://example.com/)" == 403 ]] || fail "egress-proxy did not refuse a domain off the allowlist"
[[ "$(connect_code https://registry.npmjs.org:8443/)" == 403 ]] || fail "egress-proxy did not refuse an allowlisted domain on another port"
[[ "$(connect_code https://169.254.169.254/)" == 403 ]] || fail "egress-proxy did not refuse the cloud metadata address"
[[ "$(connect_code https://10.0.0.1/)" == 403 ]] || fail "egress-proxy did not refuse a private address"
node_code="$(in_harness "node -e 'fetch(\"https://registry.npmjs.org/\").then((r) => console.log(r.status), (e) => console.log(\"error\", e.cause?.code ?? e.message))'" || true)"
[[ "${node_code}" == 200 ]] || fail "Node's fetch to an allowlisted domain gave '${node_code}', expected 200 (NODE_USE_ENV_PROXY=1 lost?)"
plain="$(in_harness "curl --silent --output /dev/null --max-time 20 --write-out '%{http_code}' http://registry.npmjs.org/" || true)"
[[ "${plain}" == 403 ]] || fail "egress-proxy did not refuse plain HTTP (gave ${plain})"
pass "egress-proxy: HTTPS to an allowlisted domain only (curl and Node's fetch); other domains, ports, metadata, private addresses and plain HTTP refused"

echo "egress overlay smoke test passed for ${image}"
