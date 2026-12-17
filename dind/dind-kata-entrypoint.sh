#!/bin/sh
# Entrypoint of the dind sidecar of compose.dind-kata.yaml (mounted read-only;
# not in the image). Prepares the Kata guest VM for Docker-in-Docker, then
# hands over to dind-guard.sh unchanged (which firewalls the sidecar and execs
# dockerd-entrypoint.sh with TLS on :2376).
#
#   dind-kata-entrypoint.sh         prepare guest + ext4 loop, exec dind-guard.sh
#   dind-kata-entrypoint.sh check   healthcheck: ext4 mounted + dind-guard.sh check
#
# Why this wrapper exists (docs/kata-docker.md):
#   - Docker Engine has no privileged_without_host_devices, so compose.dind-kata.yaml
#     keeps privileged: false (avoiding host /dev/* block-device hotplug into
#     the VM) and grants in-guest capabilities instead. With privileged: false,
#     Docker mounts /sys and /proc/sys read-only; inside the guest VM we
#     remount them read-write so dockerd can manage cgroups and sysctls.
#   - Kata shares Docker named volumes via virtiofs (kataShared), which cannot
#     act as an OverlayFS upper layer. We store a sparse ext4 image inside the
#     dind-kata-data volume (/var/lib/docker-backing/docker.img) and loop-mount
#     it on /var/lib/docker so dockerd uses native overlayfs/overlay2 with a
#     persistent image cache.
# Fails closed: if /sys or /proc/sys cannot be made writable, DSH_DIND_KATA_DISK_SIZE
# is invalid, e2fsck reports unrecoverable errors, or /var/lib/docker is not
# mounted as ext4, dind does not start.
set -eu

backing=/var/lib/docker-backing
img="${backing}/docker.img"
tmp="${backing}/docker.img.tmp"
target=/var/lib/docker
guard=/usr/local/bin/dind-guard.sh

# Last filesystem type mounted at <path>, or empty if not a mount point.
fs_type_of() {
  awk -v target="$1" '$2 == target { fs = $3 } END { print fs }' /proc/mounts
}

if [ "${1:-}" = check ]; then
  [ "$(fs_type_of "${target}")" = ext4 ]
  exec /bin/sh "${guard}" check
fi

# Remount a path read-write when Docker mounted it read-only under privileged: false.
remount_rw() {
  [ -d "$1" ] || return 0
  opts="$(awk -v target="$1" '$2 == target { o = $4 } END { print o }' /proc/mounts)"
  case ",${opts}," in
    *,ro,*) mount -o remount,rw "$1" ;;
  esac
}

remount_rw /sys
remount_rw /sys/fs/cgroup
remount_rw /proc/sys

# is_ip <word>: an IPv4 address (four octets <= 255) or an IPv6 address shape
# (hex digits, at least one colon; dots allowed for an embedded IPv4 tail).
is_ip() {
  case "$1" in
    *:*) printf '%s\n' "$1" | grep -Eq '^[0-9a-fA-F:.]+$' ;;
    *) printf '%s\n' "$1" \
         | grep -Eq '^(25[0-5]|2[0-4][0-9]|1?[0-9]?[0-9])(\.(25[0-5]|2[0-4][0-9]|1?[0-9]?[0-9])){3}$' ;;
  esac
}

# On user-defined Compose networks, Docker writes `nameserver 127.0.0.11`
# (its host-side embedded DNS), which is unreachable inside a Kata VM
# (kata-containers/kata-containers#6688). dind never needs Compose service
# DNS (dind-guard.sh blocks the Compose subnet anyway; only the runc Harness
# resolves `dind`). Replace 127.0.0.11 with DSH_DIND_KATA_DNS if set, else
# any non-loopback IP from Docker's `# ExtServers: [...]` hint, else public DNS.
if [ -f /etc/resolv.conf ] \
    && grep -Eq '^[[:space:]]*nameserver[[:space:]]+127\.0\.0\.11([[:space:]]|$)' /etc/resolv.conf; then
  dns_list=""
  if [ -n "${DSH_DIND_KATA_DNS:-}" ]; then
    dns_list="$(printf '%s\n' "${DSH_DIND_KATA_DNS}" | tr ',' ' ')"
    n=0
    for ns in ${dns_list}; do
      if ! is_ip "${ns}"; then
        echo "dind-kata: invalid DSH_DIND_KATA_DNS entry '${ns}' (expected IPv4/IPv6 address)" >&2
        exit 1
      fi
      n=$((n + 1))
    done
    if [ "${n}" -eq 0 ]; then
      echo "dind-kata: DSH_DIND_KATA_DNS='${DSH_DIND_KATA_DNS}' contains no address (unset it to use the defaults)" >&2
      exit 1
    fi
  else
    ext="$(sed -n 's/^# ExtServers: \[\(.*\)\]$/\1/p' /etc/resolv.conf | head -n 1)"
    for tok in ${ext}; do
      case "${tok}" in
        127.*|::1|host\(*|*\)*) continue ;;
      esac
      if is_ip "${tok}"; then
        dns_list="${dns_list:+${dns_list} }${tok}"
      fi
    done
    [ -n "${dns_list}" ] || dns_list="1.1.1.1 9.9.9.9"
  fi
  {
    printf '# Rewritten by dind-kata-entrypoint.sh (127.0.0.11 is unreachable in Kata)\n'
    for ns in ${dns_list}; do
      printf 'nameserver %s\n' "${ns}"
    done
  } > /etc/resolv.conf
  echo "dind-kata: replaced unreachable 127.0.0.11 in /etc/resolv.conf with (${dns_list})" >&2
elif [ -n "${DSH_DIND_KATA_DNS:-}" ]; then
  echo "dind-kata: warning: DSH_DIND_KATA_DNS is set but /etc/resolv.conf has no 127.0.0.11 entry; leaving it unchanged" >&2
fi

size="${DSH_DIND_KATA_DISK_SIZE:-20G}"
if ! printf '%s\n' "${size}" | grep -Eq '^[1-9][0-9]*[GMK]$'; then
  echo "dind-kata: invalid DSH_DIND_KATA_DISK_SIZE='${size}' (expected e.g. 20G, 512M)" >&2
  exit 1
fi

[ -d "${backing}" ] || { echo "dind-kata: missing backing directory ${backing}" >&2; exit 1; }

# Under privileged: false, guest loop device nodes may not exist in /dev yet.
# Inside the Kata VM these refer to the guest kernel's loop driver, never the host's.
[ -e /dev/loop-control ] || mknod -m 0660 /dev/loop-control c 10 237
i=0
while [ "${i}" -lt 8 ]; do
  [ -e "/dev/loop${i}" ] || mknod -m 0660 "/dev/loop${i}" b 7 "${i}"
  i=$((i + 1))
done

if [ "$(fs_type_of "${target}")" != ext4 ]; then
  if [ ! -f "${img}" ]; then
    command -v mkfs.ext4 >/dev/null 2>&1 || apk add --no-cache -q e2fsprogs || {
      echo "dind-kata: mkfs.ext4 is missing and 'apk add e2fsprogs' failed: docker:dind does not ship e2fsprogs, so the first start needs network access to Alpine's package repository" >&2
      exit 1
    }
    rm -f "${tmp}"
    truncate -s "${size}" "${tmp}"
    mkfs.ext4 -q -F -L dind-data "${tmp}"
    mv "${tmp}" "${img}"
  else
    if ! command -v e2fsck >/dev/null 2>&1; then
      apk add --no-cache -q e2fsprogs || echo "dind-kata: e2fsprogs unavailable offline; skipping e2fsck (ext4 kernel journal replay still runs on mount)" >&2
    fi
    if command -v e2fsck >/dev/null 2>&1; then
      rc=0
      fsck_out="$(e2fsck -p "${img}" 2>&1)" || rc=$?
      if [ "${rc}" -ge 2 ]; then
        printf '%s\n' "${fsck_out}" >&2
        echo "dind-kata: e2fsck failed (exit ${rc}) on ${img}; inspect or remove the dind-kata-data volume" >&2
        exit 1
      fi
    fi
  fi
  mkdir -p "${target}"
  mount -t ext4 -o loop "${img}" "${target}"
fi

[ "$(fs_type_of "${target}")" = ext4 ] || {
  echo "dind-kata: ${target} is not mounted as ext4 (got '$(fs_type_of "${target}")')" >&2
  exit 1
}

# The image is sized once, when it is created; report its real size, and say so
# when DSH_DIND_KATA_DISK_SIZE asks for a different one.
actual="$(stat -c %s "${img}" 2>/dev/null || echo 0)"
case "${size}" in
  *G) want=$(( ${size%?} * 1073741824 )) ;;
  *M) want=$(( ${size%?} * 1048576 )) ;;
  *) want=$(( ${size%?} * 1024 )) ;;
esac
if [ "${actual}" -ne "${want}" ]; then
  echo "dind-kata: warning: DSH_DIND_KATA_DISK_SIZE=${size} only applies when ${img} is created; the existing image is $((actual / 1048576))M. To change it, remove the dind-kata-data volume (this drops cached images; see docs/kata-docker.md, Troubleshooting)" >&2
fi
echo "dind-kata: mounted ${img} on ${target} (ext4, sparse limit $((actual / 1048576))M)" >&2

exec /bin/sh "${guard}" "$@"
