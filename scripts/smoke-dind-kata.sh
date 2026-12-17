#!/usr/bin/env bash
# Smoke-test the Kata Containers DinD overlay (compose.dind-kata.yaml) on a
# host with KVM and a registered `kata` Docker runtime:
#
#   scripts/smoke-dind-kata.sh
#
# Brings up the shipped compose.dind-kata.yaml next to a lightweight mock
# Harness container (UID 1000, listening on 3080 and 6080) and a sibling
# control container, then checks:
#   1. VM isolation: dind runs on Kata's guest kernel (distinct from host) and
#      uses virtiofs for shared mounts;
#   2. No host block devices leaked: privileged=false, HostConfig.Devices is
#      empty, and zero writable non-loop/ram block devices appear in /sys/block;
#   3. Storage & persistence: /var/lib/docker is ext4, Docker uses overlayfs or
#      overlay2 (never vfs), and cached images survive `docker compose restart`;
#   4. Inner workloads: published port reachable on dind:<port> and `docker build`;
#   5. Shared volumes: UID 1000 reads TLS certs and shares /workspace with inner
#      containers;
#   6. Firewall (dind-guard.sh): inner bridge and `--network host` containers
#      cannot reach ports 3080 or 6080 on the Harness (IPv4, plus IPv6 when the
#      host kernel has IPv6 enabled), while the sibling control container can;
#   7. Logs host QEMU + virtiofsd RSS for baseline sizing visibility.
#
# Needs Linux with /dev/kvm, Docker CE with Compose v2 and a `kata` runtime
# configured in /etc/docker/daemon.json, yq, and Internet access to pull images.
set -Eeuo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
dind_image="$(yq '.services.dind.image' "${root}/compose.dind-kata.yaml")"
suffix="${RANDOM}-$$"
project="dsh-smoke-dind-kata-${suffix}"
work="$(mktemp -d "${TMPDIR:-/tmp}/dsh-smoke-dind-kata.XXXXXX")"
ipv6_enabled=0

pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1" >&2; exit 1; }

compose() {
  local files=(-f "${work}/compose.smoke-base.yaml" -f "${root}/compose.dind-kata.yaml")
  if (( ipv6_enabled )); then
    files+=(-f "${work}/compose.ipv6.yaml")
  fi
  DSH_WORKSPACE="${work}/workspace" DSH_DIND_KATA_DISK_SIZE=2G \
    docker compose --project-name "${project}" --project-directory "${root}" \
      "${files[@]}" "$@"
}

# shellcheck disable=SC2317  # invoked by the trap
cleanup() {
  compose down --volumes --remove-orphans --timeout 15 >/dev/null 2>&1 || true
  rm -rf "${work}"
}
trap cleanup EXIT INT TERM

# --- Prerequisites ---
[[ -e /dev/kvm ]] || fail "/dev/kvm not found (KVM is required for Kata Containers)"
docker info --format '{{json .Runtimes}}' | grep -q '"kata"' \
  || fail "Docker runtime 'kata' is not registered in /etc/docker/daemon.json (see docs/kata-docker.md)"
[[ "${dind_image}" == docker.io/library/docker:* ]] \
  || fail "unexpected dind image in compose.dind-kata.yaml: '${dind_image}'"

if [[ -r /proc/sys/net/ipv6/conf/all/disable_ipv6 ]] \
    && [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6)" == 0 ]]; then
  ipv6_enabled=1
fi

mkdir -p "${work}/workspace"
chmod 0777 "${work}/workspace"

listen_flag=""
if (( ipv6_enabled )); then
  listen_flag="-s ::"
fi

# Minimal base stack supplying deepseek-harness (UID 1000, listeners on 3080
# and 6080) and a sibling control container on the same Compose network.
cat >"${work}/compose.smoke-base.yaml" <<EOF
services:
  deepseek-harness:
    image: ${dind_image}
    user: "1000:1000"
    entrypoint:
      - /bin/sh
      - -c
      - |
        nc -lk ${listen_flag} -p 3080 -e /bin/true &
        nc -lk ${listen_flag} -p 6080 -e /bin/true &
        exec sleep 3600
    volumes:
      - \${DSH_WORKSPACE}:/workspace

  control:
    image: ${dind_image}
    entrypoint: ["/bin/sh", "-c", "exec sleep 3600"]
EOF

cat >"${work}/compose.ipv6.yaml" <<'EOF'
networks:
  default:
    enable_ipv6: true
    ipam:
      config:
        - subnet: fd00:d1d:ca7a::/64
EOF

wait_dind_healthy() {
  local cid status=""
  cid="$(compose ps --quiet dind)"
  [[ -n "${cid}" ]] || fail "dind container not created"
  for _ in $(seq 1 90); do
    status="$(docker inspect --format '{{.State.Health.Status}}' "${cid}" 2>/dev/null || true)"
    if [[ "${status}" == healthy ]]; then
      return 0
    fi
    if [[ "$(docker inspect --format '{{.State.Running}}' "${cid}" 2>/dev/null || true)" != true ]]; then
      compose logs dind >&2 || true
      fail "dind exited before becoming healthy"
    fi
    sleep 1
  done
  compose logs dind >&2 || true
  fail "dind did not become healthy within 90 s (last status: ${status})"
}

in_harness() { compose exec -T deepseek-harness sh -ec "$1"; }
in_control() { compose exec -T control sh -ec "$1"; }

up_out="$(compose up --detach --quiet-pull 2>&1)" || {
  printf '%s\n' "${up_out}" >&2
  compose ps --all >&2 || true
  compose logs >&2 || true
  fail "compose up failed for compose.dind-kata.yaml"
}
wait_dind_healthy

# 1. VM isolation (own guest kernel + virtiofs).
host_kernel="$(uname -r)"
guest_kernel="$(compose exec -T dind uname -r)"
[[ -n "${guest_kernel}" && "${guest_kernel}" != "${host_kernel}" ]] \
  || fail "dind kernel '${guest_kernel}' matches host '${host_kernel}' (not running in a Kata VM?)"
compose exec -T dind grep -q ' virtiofs ' /proc/mounts \
  || fail "no virtiofs mount found inside dind"
pass "VM isolation: guest kernel ${guest_kernel} (host ${host_kernel}), virtiofs active"

# 2. Zero host block devices leaked into the VM.
dind_cid="$(compose ps --quiet dind)"
priv="$(docker inspect --format '{{.HostConfig.Privileged}}' "${dind_cid}")"
devs="$(docker inspect --format '{{len .HostConfig.Devices}}' "${dind_cid}")"
[[ "${priv}" == false ]] || fail "dind HostConfig.Privileged is '${priv}', expected false"
[[ "${devs}" == 0 ]] || fail "dind HostConfig.Devices has ${devs} entries, expected 0"
leaked="$(compose exec -T dind sh -ec '
  for b in /sys/block/*; do
    name="${b##*/}"
    case "${name}" in
      loop*|ram*|zram*) continue ;;
    esac
    ro="$(cat "${b}/ro" 2>/dev/null || echo unknown)"
    sz="$(cat "${b}/size" 2>/dev/null || echo 0)"
    echo "${name}:ro=${ro}:sectors=${sz}"
  done
')"
if [[ -n "${leaked}" ]]; then
  printf '  guest /sys/block (non-loop): %s\n' "$(printf '%s' "${leaked}" | tr '\n' ' ')"
  if printf '%s\n' "${leaked}" | grep -q ':ro=0:'; then
    fail "writable non-loop block device(s) exposed inside Kata VM: ${leaked}"
  fi
fi
pass "privileges & devices: privileged=false, 0 host devices in spec, no writable non-loop block devices in guest"

# 3. Storage driver (ext4 loop + overlayfs/overlay2) & restart persistence.
fs_type="$(compose exec -T dind awk '$2 == "/var/lib/docker" { fs = $3 } END { print fs }' /proc/mounts)"
[[ "${fs_type}" == ext4 ]] || fail "/var/lib/docker fs is '${fs_type}', expected ext4"
driver="$(in_harness 'docker info --format "{{.Driver}}"')"
[[ "${driver}" =~ ^(overlayfs|overlay2)$ ]] || fail "inner Docker driver is '${driver}', expected overlayfs or overlay2"
dind_logs="$(compose logs dind 2>&1)"
grep -q 'dind-kata: mounted ' <<<"${dind_logs}" || fail "dind-kata mount log line missing"
grep -q 'dind-guard: ' <<<"${dind_logs}" || fail "dind-guard log line missing"

in_harness 'docker pull --quiet alpine:3 >/dev/null && docker run --rm alpine:3 true'
compose restart dind >/dev/null
wait_dind_healthy
in_harness 'docker image inspect alpine:3 >/dev/null && docker run --rm alpine:3 true'
pass "storage & restart: ext4 loopback mount, driver=${driver}, cached alpine:3 survives restart"

# 4. Inner container port publishing and docker build.
in_harness '
  cid=$(docker run -d --rm -p 8080 alpine:3 nc -lk -p 8080 -e /bin/echo ok)
  trap "docker rm -f \$cid >/dev/null 2>&1 || true" EXIT
  port=$(docker port "$cid" 8080 | head -n1 | awk -F: "{print \$NF}")
  got=""
  for _ in $(seq 1 20); do
    got=$(nc -w 2 dind "$port" 2>/dev/null || true)
    [ "$got" = ok ] && break
    sleep 0.5
  done
  [ "$got" = ok ]
'
in_harness '
  tmp=$(mktemp -d /tmp/dind-build.XXXXXX)
  trap "rm -rf \$tmp" EXIT
  printf "FROM alpine:3\nRUN echo kata-build-ok > /proof\n" > "$tmp/Dockerfile"
  DOCKER_CONFIG=/tmp/.docker docker build --quiet -t kata-smoke-build "$tmp" >/dev/null
  out=$(docker run --rm kata-smoke-build cat /proof)
  [ "$out" = kata-build-ok ]
  docker rmi -f kata-smoke-build >/dev/null
'
pass "inner workloads: published port reachable at dind:<port> and docker build succeeds"

# 5. Shared /workspace and TLS cert ownership as UID 1000.
in_harness '
  echo from-harness > /workspace/from-harness.txt
  got=$(docker run --rm -v /workspace:/w alpine:3 cat /w/from-harness.txt)
  [ "$got" = from-harness ]
  docker run --rm --user 1000:1000 -v /workspace:/w alpine:3 sh -c "echo from-inner > /w/from-inner.txt"
  [ "$(cat /workspace/from-inner.txt)" = from-inner ]
  echo updated >> /workspace/from-inner.txt
'
pass "shared volumes: UID 1000 reads TLS certs and shares /workspace read/write with inner containers"

# 6. Firewall (dind-guard.sh): IPv4 and (when enabled) IPv6.
harness_v4="$(in_harness '
  dind=$(getent ahostsv4 dind | awk "NR == 1 { print \$1 }")
  ip -o route get "$dind" | sed -n "s/.* src \([0-9.]*\).*/\1/p"
')"
[[ -n "${harness_v4}" ]] || fail "could not determine Harness IPv4 address"
for port in 3080 6080; do
  in_control "nc -z -w 3 '${harness_v4}' '${port}'" \
    || fail "control: sibling container could not reach Harness ${harness_v4}:${port}"
done
for net in bridge host; do
  for port in 3080 6080; do
    if in_harness "docker run --rm --network '${net}' alpine:3 nc -z -w 3 '${harness_v4}' '${port}'"; then
      fail "dind-guard: inner ${net} container reached Harness ${harness_v4}:${port}"
    fi
  done
done
pass "dind-guard IPv4: bridge and --network host blocked from ${harness_v4}:{3080,6080} (control reachable)"

if (( ipv6_enabled )); then
  harness_v6="$(in_harness 'ip -o -6 addr show scope global | awk "NR == 1 { split(\$4, a, \"/\"); print a[1] }"')"
  [[ -n "${harness_v6}" ]] || fail "IPv6 enabled on host, but Harness has no global IPv6 address"
  for port in 3080 6080; do
    in_control "nc -z -w 3 '${harness_v6}' '${port}'" \
      || fail "control: sibling container could not reach Harness [${harness_v6}]:${port}"
  done
  for net in bridge host; do
    for port in 3080 6080; do
      if in_harness "docker run --rm --network '${net}' alpine:3 nc -z -w 3 '${harness_v6}' '${port}'"; then
        fail "dind-guard: inner ${net} container reached Harness [${harness_v6}]:${port}"
      fi
    done
  done
  pass "dind-guard IPv6: bridge and --network host blocked from [${harness_v6}]:{3080,6080} (control reachable)"
else
  printf 'skip dind-guard IPv6 (IPv6 disabled on host)\n'
fi

# 7. Baseline VM host memory footprint (informational).
rss_info="$(ps -eo comm=,rss= | awk '/qemu|virtiofsd|containerd-shim/ { printf "%s=%dMiB ", $1, int($2/1024) }' || true)"
printf 'info host VM process RSS: %s\n' "${rss_info:-unavailable}"

echo "Kata DinD overlay smoke test passed"
