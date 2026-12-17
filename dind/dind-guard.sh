#!/bin/sh
# Firewall of the dind sidecar of compose.dind-sysbox.yaml (its entrypoint) and
# of compose.dind-kata.yaml (exec'd by dind-kata-entrypoint.sh, its entrypoint,
# once the guest is prepared); mounted read-only, not in the image. It
# firewalls the sidecar, then hands over to docker:dind's own
# dockerd-entrypoint.sh unchanged (TLS on :2376).
#
#   dind-guard.sh           apply the rules, then exec dockerd-entrypoint.sh
#   dind-guard.sh check     healthcheck: rules in place and the daemon answers
#
# The rules, applied before dockerd starts so no inner container ever runs
# without them:
#   - nothing inside dind (its inner containers, whatever their network, and
#     dind itself) may open a connection to an address on dind's own Compose
#     networks: the Harness (dsh on 3080, noVNC on 6080, which has no
#     authentication), the network's gateway (the Docker host). Replies to
#     connections the Harness opens (the Docker API, published ports) pass;
#   - the Docker API (2375/2376) answers only on those Compose networks, never
#     on an inner bridge or loopback (TLS client certificates are still
#     required there).
# IPv4 always; IPv6 too as soon as a Compose interface has any IPv6 address
# (link-local included), with neighbour/router discovery let through.
# Fails closed: if a rule cannot be applied, or a family has no subnet to
# guard, dind does not start; the healthcheck re-checks every guarded family.
# The healthcheck catches rules that disappear, not a deliberate bypass: an
# inner container with --network host and --privileged or NET_ADMIN can
# rewrite these rules. Accepted, since only Docker access can start one
# (docs/sysbox-docker.md and docs/kata-docker.md, "Security model").
set -eu

state=/run/dind-guard.iptables

# check_family <iptables>: the jumps are in place and DIND-GUARD drops.
check_family() {
  for c in FORWARD OUTPUT; do "$1" -t mangle -C "${c}" -j DIND-GUARD; done
  "$1" -t mangle -C INPUT -j DIND-GUARD-API
  "$1" -t mangle -S DIND-GUARD | grep -q -- ' -j DROP$'
  "$1" -t mangle -S DIND-GUARD-API | grep -q -- ' -j DROP$'
}

if [ "${1:-}" = check ]; then
  [ -s "${state}" ]
  while read -r t; do check_family "${t}"; done < "${state}"
  exec docker -H unix:///var/run/docker.sock info >/dev/null
fi

# The backend dockerd-entrypoint.sh will pick: nft unless it fails, then
# legacy. Rules written with legacy make it pick legacy too.
ipt=iptables
if ! iptables -t mangle -nL >/dev/null 2>&1; then
  ipt=/usr/local/sbin/.iptables-legacy/iptables
fi
ip6t="$(dirname "$(command -v "${ipt}")")/ip6tables"

# Before dockerd starts, every interface that is up, but lo, is a Compose
# network (down kernel fallback devices such as sit0 or tunl0 are skipped).
links="$(ip -o link show up)"
ifaces="$(printf '%s\n' "${links}" | awk -F': ' '{ sub(/@.*/, "", $2); if ($2 != "lo") print $2 }')"
[ -n "${ifaces}" ] || { echo "dind-guard: no network interface" >&2; exit 1; }

guard() { # <iptables> <inet|inet6>
  t="$1" added=0
  "${t}" -t mangle -N DIND-GUARD
  "${t}" -t mangle -A DIND-GUARD -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
  "${t}" -t mangle -A DIND-GUARD -m addrtype --dst-type LOCAL -j RETURN
  if [ "$2" = inet6 ]; then
    for type in neighbour-solicitation neighbour-advertisement router-solicitation router-advertisement; do
      "${t}" -t mangle -A DIND-GUARD -p ipv6-icmp --icmpv6-type "${type}" -j RETURN
    done
  fi
  "${t}" -t mangle -N DIND-GUARD-API
  for i in ${ifaces}; do
    "${t}" -t mangle -A DIND-GUARD-API -i "${i}" -j RETURN
    # Every prefix the interface reaches directly: its routes but the
    # default one and those through a gateway. (Not `scope link`: IPv6
    # routes are all scope global. BusyBox ignores `proto kernel`.)
    routes="$(ip -o -f "$2" route show dev "${i}")"
    for net in $(printf '%s\n' "${routes}" | awk '$1 != "default" && !/ via / { print $1 }'); do
      "${t}" -t mangle -A DIND-GUARD -d "${net}" -j DROP
      added=$((added + 1))
    done
  done
  [ "${added}" -gt 0 ] || { echo "dind-guard: no $2 subnet to guard on ${ifaces}" >&2; exit 1; }
  "${t}" -t mangle -A DIND-GUARD-API -p tcp -m multiport --dports 2375,2376 -j DROP
  "${t}" -t mangle -I FORWARD 1 -j DIND-GUARD
  "${t}" -t mangle -I OUTPUT 1 -j DIND-GUARD
  "${t}" -t mangle -I INPUT 1 -j DIND-GUARD-API
  echo "${t}" >> "${state}"
}

: > "${state}"
guard "${ipt}" inet
for i in ${ifaces}; do
  if [ -n "$(ip -o -f inet6 addr show dev "${i}")" ]; then
    guard "${ip6t}" inet6
    break
  fi
done
echo "dind-guard: inner containers cannot reach the Compose networks of ${ifaces} ($(tr '\n' ' ' < "${state}"| sed 's/ $//'))" | tr '\n' ' ' >&2
echo >&2

exec dockerd-entrypoint.sh "$@"
