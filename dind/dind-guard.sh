#!/bin/sh
# Entrypoint of the dind sidecar of compose.dind-sysbox.yaml (mounted
# read-only; not in the image). It firewalls the sidecar, then hands over to
# docker:dind's own dockerd-entrypoint.sh unchanged (TLS on :2376).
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
# Fails closed: if a rule cannot be applied, dind does not start.
set -eu

state=/run/dind-guard.iptables

if [ "${1:-}" = check ]; then
  ipt="$(cat "${state}")"
  for c in FORWARD OUTPUT; do "${ipt}" -t mangle -C "${c}" -j DIND-GUARD; done
  "${ipt}" -t mangle -C INPUT -j DIND-GUARD-API
  exec docker -H unix:///var/run/docker.sock info >/dev/null
fi

# The backend dockerd-entrypoint.sh will pick: nft unless it fails, then
# legacy. Rules written with legacy make it pick legacy too.
ipt=iptables
if ! iptables -t mangle -nL >/dev/null 2>&1; then
  ipt=/usr/local/sbin/.iptables-legacy/iptables
fi
ip6t="$(dirname "$(command -v "${ipt}")")/ip6tables"

# Before dockerd starts, every interface but lo is a Compose network.
ifaces="$(ip -o link show | awk -F': ' '{ sub(/@.*/, "", $2); if ($2 != "lo") print $2 }')"
[ -n "${ifaces}" ] || { echo "dind-guard: no network interface" >&2; exit 1; }

guard() { # <iptables> <inet|inet6>
  t="$1"
  "${t}" -t mangle -N DIND-GUARD
  "${t}" -t mangle -A DIND-GUARD -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
  "${t}" -t mangle -A DIND-GUARD -m addrtype --dst-type LOCAL -j RETURN
  "${t}" -t mangle -N DIND-GUARD-API
  for i in ${ifaces}; do
    "${t}" -t mangle -A DIND-GUARD-API -i "${i}" -j RETURN
    for net in $(ip -o -f "$2" route show dev "${i}" scope link | awk '{ print $1 }'); do
      "${t}" -t mangle -A DIND-GUARD -d "${net}" -j DROP
    done
  done
  "${t}" -t mangle -A DIND-GUARD-API -p tcp -m multiport --dports 2375,2376 -j DROP
  "${t}" -t mangle -I FORWARD 1 -j DIND-GUARD
  "${t}" -t mangle -I OUTPUT 1 -j DIND-GUARD
  "${t}" -t mangle -I INPUT 1 -j DIND-GUARD-API
}

guard "${ipt}" inet
if [ -n "$(ip -o -f inet6 addr show scope global)" ]; then
  guard "${ip6t}" inet6
fi
echo "${ipt}" > "${state}"
echo "dind-guard: inner containers cannot reach the Compose networks of ${ifaces}" | tr '\n' ' ' >&2
echo >&2

exec dockerd-entrypoint.sh "$@"
