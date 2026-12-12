#!/usr/bin/env bash
# Test that tsdproxy's dashboard stays unreachable from other containers, with
# the image pinned in compose.tsdproxy.yaml and the shipped
# tsdproxy/tsdproxy.yaml:
#
#   scripts/smoke-tsdproxy.sh
#
# Why: in Docker, tsdproxy 2.x rewrites `http.hostname: 127.0.0.1` to 0.0.0.0
# and turns on adminAllowLocalhost, which trusts every private address. Any
# container sharing a network with tsdproxy (dsh, the superagent) is then a
# dashboard admin, without a token: it can pause or restart every proxy (the
# Pocket ID one included, which locks everyone out) and list their internal
# targets. `http.hostname: localhost` is not rewritten, so tsdproxy listens on
# its own loopback only. That rests on tsdproxy's code, not on a documented
# option, so this test runs on every PR, Renovate's tsdproxy bumps included:
# a release that breaks it fails `validate` instead of auto-merging.
#
# Checks:
# - control: the same image with `http.hostname: 0.0.0.0` answers this probe
#   (so a refusal below means "not listening", not "probe broken");
# - tsdproxy with the shipped config passes its own healthcheck, which dials
#   127.0.0.1 from inside the container;
# - with the shipped config, port 8080 refuses connections from outside the
#   container (the probe comes from the Docker bridge gateway, a private
#   address like any sibling container's).
#
# tsdproxy gets no Docker socket and a dummy auth key: it proxies nothing and
# never contacts Tailscale. Needs Docker on Linux (the probe dials container
# addresses from the host) and Internet access to pull the image.
set -Eeuo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
image="$(yq '.services.tsdproxy.image' "${root}/compose.tsdproxy.yaml")"
config="${root}/tsdproxy/tsdproxy.yaml"
port="$(yq '.http.port' "${config}")"
suffix="${RANDOM}-$$"
network="dsh-augmented-smoke-tsdproxy-${suffix}"
work="$(mktemp -d "${TMPDIR:-/tmp}/dsh-augmented-smoke-tsdproxy.XXXXXX")"

pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1" >&2; exit 1; }

# shellcheck disable=SC2317  # invoked by the trap (shellcheck < 0.10 misses it)
cleanup() {
  docker container ls --all --quiet --filter "name=-${suffix}\$" \
    | xargs -r docker container rm --force >/dev/null 2>&1 || true
  docker network rm "${network}" >/dev/null 2>&1 || true
  rm -rf "${work}"
}
trap cleanup EXIT INT TERM

[[ "${image}" == almeidapaulopt/tsdproxy:* ]] || fail "no tsdproxy image in compose.tsdproxy.yaml (got '${image}')"
docker network create "${network}" >/dev/null

# Start tsdproxy with the given config file. Prints the container's address
# once its own healthcheck passes; fails (with its log) otherwise.
start() {
  local name="$1" cfg="$2" dir="${work}/$1" ip
  mkdir -p "${dir}"
  cp "${cfg}" "${dir}/tsdproxy.yaml"
  # authKeyFile must exist; with no Docker socket nothing ever uses it.
  printf 'tskey-auth-smoke-test-not-a-real-key\n' >"${dir}/authkey"
  chmod 0644 "${dir}/tsdproxy.yaml" "${dir}/authkey"
  docker run --detach --name "smoke-tsdproxy-${name}-${suffix}" \
    --network "${network}" --tmpfs /data \
    --volume "${dir}:/config:ro" "${image}" >/dev/null
  for _ in $(seq 1 30); do
    if docker exec "smoke-tsdproxy-${name}-${suffix}" /healthcheck >/dev/null 2>&1; then
      ip="$(docker inspect --format "{{(index .NetworkSettings.Networks \"${network}\").IPAddress}}" \
        "smoke-tsdproxy-${name}-${suffix}")"
      [[ -n "${ip}" ]] || fail "${name}: no address on ${network}"
      printf '%s\n' "${ip}"
      return 0
    fi
    sleep 1
  done
  docker logs "smoke-tsdproxy-${name}-${suffix}" >&2 || true
  fail "${name}: tsdproxy did not pass its healthcheck within 30 s"
}

# HTTP status of GET <url> from the host, or curl's exit code as `curl:<n>`
# when no HTTP response came back (7: refused, 28: timeout).
probe() {
  local code rc=0
  code="$(curl --silent --output /dev/null --max-time 5 --write-out '%{http_code}' "$1")" || rc=$?
  if (( rc != 0 )); then printf 'curl:%s\n' "${rc}"; else printf '%s\n' "${code}"; fi
}

# 1. Control: an exposed dashboard must be visible to this probe.
yq '.http.hostname = "0.0.0.0"' "${config}" >"${work}/exposed.yaml"
ip="$(start exposed "${work}/exposed.yaml")"
got="$(probe "http://${ip}:${port}/api/v1/proxies")"
[[ "${got}" =~ ^[0-9]{3}$ && "${got}" != 000 ]] \
  || fail "control: tsdproxy bound to 0.0.0.0 at ${ip}:${port} gave no HTTP answer (${got}); this probe cannot see container ports (Docker Desktop?), so the test below would prove nothing"
pass "control: with http.hostname 0.0.0.0 the probe reaches the dashboard (HTTP ${got} on /api/v1/proxies)"

# 2. The shipped config.
ip="$(start shipped "${config}")"
pass "shipped config: tsdproxy is up and passes its own healthcheck (127.0.0.1:${port} inside the container)"
log="$(docker logs "smoke-tsdproxy-shipped-${suffix}" 2>&1)"
! grep -q 'defaulting http.hostname to 0.0.0.0' <<<"${log}" \
  || fail "shipped config: tsdproxy rewrote http.hostname '$(yq '.http.hostname' "${config}")' to 0.0.0.0 ('defaulting http.hostname to 0.0.0.0' in its log)"
for path in / /api/v1/proxies; do
  got="$(probe "http://${ip}:${port}${path}")"
  [[ "${got}" == curl:* ]] \
    || fail "shipped config: ${path} on ${ip}:${port} answered HTTP ${got} from outside the container; the dashboard is reachable from other containers again (see the header of this script)"
done
pass "shipped config: port ${port} refuses connections from outside the container (${got})"
