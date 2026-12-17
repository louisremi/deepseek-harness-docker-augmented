# Running Docker containers from the Harness with Sysbox

This guide gives the agents of any variant a Docker daemon of their own. They
can then run disposable containers: `postgres:16-alpine` test databases,
`docker compose` stacks, `docker buildx` builds. The daemon runs **without**
`--privileged` and **without** the host's `/var/run/docker.sock`.

The image ships only the Docker client (`docker`, `docker compose`,
`docker buildx`). The daemon is a pinned `docker:29-dind` sidecar run by
[Nestybox Sysbox](https://github.com/nestybox/sysbox) (`runtime: sysbox-runc`),
added by an overlay on top of the stack you already run (if your host has KVM
and you prefer a dedicated guest kernel with hardware VM isolation instead of
Sysbox's shared-kernel user namespace, see the
[Kata Containers overlay](kata-docker.md)):

| File | Adds |
| --- | --- |
| [compose.yaml](../compose.yaml) | Hardened `deepseek-harness` (`read_only`, `cap_drop: ALL`, `no-new-privileges`, loopback ports) |
| [compose.bwrap.yaml](../compose.bwrap.yaml) | Bubblewrap variant and its `security_opt`, for hosts without Landlock |
| [compose.superagent.yaml](../compose.superagent.yaml) | Superagent stack: its own project, home and workspace |
| [compose.dind-sysbox.yaml](../compose.dind-sysbox.yaml) | The `dind` sidecar under `sysbox-runc` on the stack's network, TLS client certificates for the Harness |
| [compose.dind-sysbox.superagent.yaml](../compose.dind-sysbox.superagent.yaml) | Superagent stack only: `dind` mounts the Superagent's workspace instead of `DSH_WORKSPACE` |
| [dind/dind-guard.sh](../dind/dind-guard.sh) | The sidecar's entrypoint: firewalls it, then runs `docker:dind`'s own |

## How it works

```
 host 127.0.0.1:3080/6080
          │
 ┌────────┴───────────┐  the stack's network       ┌────────────────────────┐
 │ deepseek-harness   │ ─ tcp://dind:2376, TLS ─▶  │ dind (sysbox-runc)     │
 │ runc, read_only,   │ ─ dind:<published port> ▶  │  dockerd, dind-guard   │
 │ cap_drop ALL, bwrap│                            │  └─ inner containers   │
 │ or Landlock sandbox│ ◀─────── ✗ blocked ─────── │     (tests, databases) │
 └────────────────────┘                            └────────────────────────┘
    /workspace ◀────────────────── same volume ──────────────────▶ /workspace
```

- **Only `dind` runs under Sysbox.** The Harness keeps its standard runtime,
  its own network namespace and all of `compose.yaml`'s hardening. Its
  sandbox works as without the overlay (bwrap or Landlock), and the Pocket ID
  and tsdproxy overlays compose unchanged. `dind` joins the stack's existing
  network rather than a second one: upstream's Web relay listens on exactly
  one interface, and refuses to start when the Harness has two.
- **The Harness reaches the daemon at `tcp://dind:2376` with TLS.** On first
  start, `docker:dind` generates a CA, a server certificate and a client
  certificate. The CA's private key stays in `dind` (`dind-certs-ca`). The
  Harness mounts only the client side (`dind-certs-client`, read-only) and
  gets `DOCKER_HOST`, `DOCKER_TLS_VERIFY` and `DOCKER_CERT_PATH`, so `docker`
  works with no configuration.
- **Same `/workspace` in both.** `dind` mounts the Harness's workspace at the
  same path, so `docker run -v /workspace/myproject:/src …` mounts the files
  the agent sees. On Linux ≥ 5.19, Sysbox's idmapped mounts translate UIDs
  across its user namespace. Only `/workspace`: a path elsewhere in the
  Harness, such as its home, mounts an empty directory of `dind`'s. The
  Superagent's Ticket directories are under `/workspace` on volumes seeded
  by current images; an older deployment must move their root
  ([superagent.md](superagent.md#moving-the-ticket-directory-root)).
- **Published ports are on the host `dind`, not on `127.0.0.1`.** The daemon
  has its own network namespace. A container started with `-p 5432` (or
  `-p 0:5432`) is reached at `dind:<port>`. One started with
  `-p 127.0.0.1::5432` is bound to `dind`'s loopback and cannot be reached
  from the Harness. See "Writing tests against this daemon" below.

## Security model

- **No `--privileged`, no host `/var/run/docker.sock`.** Sysbox runs `dind` in
  a Linux user namespace: root inside `dind` maps to an unprivileged host UID
  range, and `sysbox-fs` virtualizes `/proc` and `/sys`. Inner containers
  cannot see host containers, host volumes or the host's Docker daemon.
- **Inner containers cannot reach the Harness.** Without a guard, any
  container the daemon runs could open dsh (3080) or the noVNC desktop (6080)
  on the Harness's address on the stack's network. noVNC has no authentication
  of its own and drives Chromium with its signed-in sessions.
  `dind/dind-guard.sh` applies netfilter rules in `dind` before `dockerd`
  starts. Nothing inside `dind` may open a connection to another address on
  its Compose networks (the Harness, and Pocket ID or tsdproxy when you use
  those overlays): inner containers on any bridge, `--network host`
  containers, and `dind` itself. Replies to connections the Harness opens
  still pass. The rules also keep the Docker API off the inner bridges. If a
  rule cannot be applied, `dind` does not start, and its healthcheck fails if
  the rules disappear. The guard holds against what runs in containers, not
  against whoever starts them (see "Docker access can remove the guard"
  below).
- **Harness credentials stay out of `dind`.** `dind` mounts the workspace,
  never the Harness home (`/home/node/.dsh`: `gh` tokens, dsh session
  secrets, `orchestrator.sqlite`).
- **Docker access is root over the workspace, for every session.** Anything
  that can run `docker` in the Harness controls the daemon. That includes
  every agent session, sandboxed or not: dsh's sandbox limits which files a
  tool call may write, but not the network, and the client certificate is
  readable by `node`. Such a session can therefore run
  `docker run -v /workspace:/w alpine …` and write anywhere in the workspace,
  as root, without approval. The TLS certificates do not change that: they
  keep out everyone *else* on the network (inner containers, other
  containers of the stack), not the Harness's own processes. Add this overlay only to a
  Harness whose sessions you would trust with the whole workspace. Keep that
  workspace scoped to what they work on: one repository for the Superagent.
- **Docker access can remove the guard.** A container started with
  `--network host` and either `--privileged` or `--cap-add NET_ADMIN` can
  change the netfilter rules in `dind`'s network namespace, so it can delete
  or bypass `dind-guard.sh`'s rules. After that, every inner container can
  reach the Harness's dsh and noVNC. Only something with Docker access can
  start such a container: an agent session, or code to which it gives the
  daemon's socket. We accept this. Such a session already controls the daemon
  and the workspace (see the previous point), and it can already reach dsh and
  noVNC from inside the Harness. Preventing it would mean filtering
  `docker run` options. `dockerd` has no setting for that, so it would need an
  authorization plugin that refuses every route to that namespace and those
  capabilities, which would also break legitimate privileged workloads.
  The healthcheck does not protect against this. It notices rules that
  disappeared, but not rules bypassed while still present (for example an
  `ACCEPT` inserted before the jump to the guard), and nothing restarts an
  unhealthy `dind`. If `dind` is unhealthy, `docker compose restart dind`
  applies the rules again.
- **What remains shared:** the host's Linux kernel (Sysbox is OS-level
  virtualization, not a hypervisor — if you want a separate guest kernel behind
  a KVM boundary, use the [Kata Containers overlay](kata-docker.md) instead),
  outbound network access (inner containers reach whatever `dind` can reach,
  including your LAN, unless the host restricts egress), and the host's CPU,
  memory and PIDs (see "Resource limits").

## Host prerequisites

1. **Supported Linux host with `systemd`:** Ubuntu 22.04 / 24.04 or Debian 12 /
   13 (official `.deb` packages exist for `amd64` and `arm64`; other systemd
   distros require building Sysbox from source). Ubuntu 25.04 and later, tested
   on 26.04, need one extra AppArmor rule
   ([step 1](#1-install-sysbox-ce-on-the-host)).
2. **Linux kernel ≥ 5.19**, for native VFS idmapped mounts. `dind` (in
   Sysbox's user namespace) and the Harness (`node`, uid 1000, no user
   namespace) share `/workspace` and the TLS client certificates; idmapped
   mounts keep their ownership the same on both sides. Sysbox itself runs
   from 5.15 (with `shiftfs` on Ubuntu), but this overlay is untested there,
   and the shared volumes may come out with ownership `node` cannot use
   (#293).
3. **`ext4` or `xfs` (with `d_type=true`)** backing `/var/lib/docker` and
   `/var/lib/sysbox`. Avoid ZFS, Btrfs, or FUSE filesystems (such as Unraid's
   `/mnt/user` `shfs`), which break Sysbox overlay/idmapped storage.
4. **Docker CE** installed on the host, with Docker Compose v2.
5. **Sysbox CE ≥ v0.7.1.**

Sysbox does not need Landlock, and only `dind` runs under it. On a host
without Landlock, run the Harness as usual with the bwrap variant and
[compose.bwrap.yaml](../compose.bwrap.yaml).

### Unraid

**Sysbox cannot be installed natively on Unraid.** Unraid boots from USB into a
Slackware/BusyBox RAM rootfs without `systemd`, has no `.deb` package system,
and exposes shares over FUSE (`shfs`).

- **Recommended path on Unraid (strong isolation):** Create a lightweight
  **Ubuntu 24.04 or Debian 12/13 KVM VM** on Unraid (with an `ext4` or `xfs`
  virtual disk, keeping storage off `/mnt/user`), install Docker CE + Sysbox CE
  inside the VM, and run the compose stack there.
- **Weaker fallback directly on Unraid (no VM, lower host isolation):** in a
  local override, replace `runtime: sysbox-runc` on `dind` with
  **`privileged: true`**. We do not check that override into this
  repository. A privileged `dind` is root on the Unraid host for anyone who
  can talk to its daemon, which here means every agent session. Treat it as
  much weaker than Sysbox or a VM, and still keep the Harness home out of
  `dind`'s volumes.

## 1. Install Sysbox CE on the host

Check the kernel and filesystem first:

```bash
uname -r                                  # >= 5.19
df -T /var/lib/docker                     # ext4 or xfs
docker compose version                    # v2
```

**Remove** the host's Docker containers first; stopping them is not enough.
The package's post-install step (Sysbox restarts `dockerd` while registering
`sysbox-runc`) aborts if **any** container exists, even a stopped one, and asks
you to `docker rm` them all. With an existing compose stack, run
`docker compose down` in each project (it removes the containers and keeps the
named volumes; never add `-v`), and `docker ps -a` should then list nothing.
Back up `/etc/docker/daemon.json` too, because the installer rewrites it (see
below):

```bash
sudo cp -a /etc/docker/daemon.json /etc/docker/daemon.json.bak 2>/dev/null || true
docker compose down        # in every compose project; keeps volumes
docker ps -a               # must list no container at all
```

Then download and install the latest **Sysbox CE ≥ v0.7.1** `.deb` for your
architecture from the
[Sysbox releases page](https://github.com/nestybox/sysbox/releases):

```bash
# Replace 0.7.2 with the release you verified on GitHub (assets: sysbox-ce_<version>.linux_<arch>.deb):
SYSBOX_VER=0.7.2
ARCH=$(dpkg --print-architecture)
curl -fsSLO "https://github.com/nestybox/sysbox/releases/download/v${SYSBOX_VER}/sysbox-ce_${SYSBOX_VER}.linux_${ARCH}.deb"
sudo apt-get update
sudo apt-get install -y jq "./sysbox-ce_${SYSBOX_VER}.linux_${ARCH}.deb"
```

If the installation was aborted by a leftover container, remove it and run
`sudo dpkg --configure -a` (or repeat the `apt-get install`), then
`docker compose up -d` for your stacks again.

**The installer rewrites `/etc/docker/daemon.json`.** Besides registering the
`sysbox-runc` runtime, on a tested host it also set `"bip": "172.20.0.1/16"` and
a `default-address-pools` entry (`172.25.0.0/16`). Compose networks then get new
subnets on the next `up`, which matters for firewall rules or anything that
hard-codes a container address. Compare the file with your backup and put back
what you need.

Verify that `sysbox-runc` is registered in `/etc/docker/daemon.json` and that a
basic Sysbox container starts:

```bash
sudo systemctl status sysbox-mgr sysbox-fs --no-pager
grep -A4 sysbox-runc /etc/docker/daemon.json
docker run --rm --runtime=sysbox-runc hello-world
```

**Ubuntu 25.04 and later (tested on 26.04): AppArmor blocks `sysbox-fs`.** If
the `hello-world` run fails with `failed to pre-register with sysbox-fs … FuseServer
InitWait error`, `dmesg` shows Ubuntu's `fusermount3` AppArmor profile denying
the FUSE mount on `/var/lib/sysboxfs/<id>/`. Ubuntu 22.04 and 24.04 ship no
such profile. Allow it in the profile's local override and reload it:

```bash
sudo tee -a /etc/apparmor.d/local/fusermount3 <<'AA'
mount fstype=fuse options=(nosuid,nodev) options in (rw) sysboxfs -> /var/lib/sysboxfs/*/,
umount /var/lib/sysboxfs/*/,
AA
sudo apparmor_parser -r /etc/apparmor.d/fusermount3
docker run --rm --runtime=sysbox-runc hello-world
```

With this rule every check in [step 3](#3-verify) passes on Ubuntu 26.04
(Sysbox CE 0.7.2, Linux 7.0): `overlay2`, PostgreSQL through `dind`, the shared
`/workspace`, inner containers blocked from the Harness, and no Harness home in
`dind`.

## 2. Start the stack with the overlay

Run everything from a checkout of this repository (the overlay mounts
`dind/dind-guard.sh` from it). `COMPOSE_FILE` lists the files once, so that
every later `docker compose` command (`exec`, `logs`, `ps`) sees the whole
stack, `dind` included.

Personal Harness, any variant (on a host without Landlock, insert
`compose.bwrap.yaml` after `compose.yaml`):

```bash
export COMPOSE_FILE=compose.yaml:compose.dind-sysbox.yaml
DSH_WORKSPACE=/abs/path/to/project docker compose up -d
```

Superagent stack: **both** dind files, `compose.dind-sysbox.superagent.yaml`
last (on a host without Landlock, insert `compose.bwrap.yaml` after
`compose.yaml`). Without it, `dind` mounts `DSH_WORKSPACE` (your personal
workspace, if it is set in your shell) instead of the Superagent's:

```bash
export COMPOSE_FILE=compose.yaml:compose.superagent.yaml:compose.dind-sysbox.yaml:compose.dind-sysbox.superagent.yaml
DSH_PORT=3082 DSH_SUPERAGENT_WORKSPACE=/abs/path/to/project \
  docker compose up -d
```

Check that both `dind` and `deepseek-harness` become healthy:

```bash
docker compose ps
```

## 3. Verify

Run these in the shell where you exported `COMPOSE_FILE`.

**A database container, from inside the Harness:**

```bash
docker compose exec deepseek-harness bash -ec '
  docker info --format "server={{.ServerVersion}} driver={{.Driver}}"
  cid=$(docker run -d --rm -p 5432 -e POSTGRES_PASSWORD=test postgres:16-alpine)
  trap "docker stop $cid >/dev/null" EXIT
  for _ in $(seq 1 30); do
    docker exec "$cid" pg_isready -U postgres >/dev/null 2>&1 && break
    sleep 1
  done
  port=$(docker port "$cid" 5432 | head -n1 | awk -F: "{print \$NF}")
  PGPASSWORD=test psql -h dind -p "$port" -U postgres -c "SELECT 1;"
'
```

You should see `driver=overlay2` or `driver=overlayfs` (not `vfs`) and
`SELECT 1` succeed. Engine 29 uses the containerd image store, whose
snapshotter reports `overlayfs`, on a new `dind-data` volume; a volume first
used by an older Engine keeps `overlay2`. Both are native overlay storage.

**The same workspace on both sides** (the listing must match `ls /workspace`
in the Harness):

```bash
docker compose exec deepseek-harness bash -c \
  'ls /workspace; echo ---; docker run --rm -v /workspace:/w alpine:3 ls /w'
```

**Inner containers cannot reach the Harness**: every line must print
`blocked`, on the default bridge and with `--network host`. The script stops
with an error if it cannot find the Harness's address or if the Harness itself
cannot reach dsh there (the control):

```bash
docker compose exec deepseek-harness bash -ec '
  # The Harness'"'"'s own IPv4 address on the network it shares with dind:
  dind=$(getent ahostsv4 dind | awk "NR == 1 { print \$1 }")
  ip=$(ip -o route get "$dind" | sed -n "s/.* src \([0-9.]*\).*/\1/p")
  [ -n "$ip" ] || { echo "no Harness address found" >&2; exit 1; }
  curl -s -o /dev/null -m 3 "http://$ip:3080/" || { echo "control failed: dsh not reachable on $ip" >&2; exit 1; }
  for net in bridge host; do
    for port in 3080 6080; do
      docker run --rm --network "$net" alpine:3 \
        sh -c "nc -z -w 3 $ip $port && echo $net $port REACHABLE || echo $net $port blocked"
    done
  done
'
```

If you enabled IPv6 on the stack's network, repeat with the Harness's IPv6
addresses (`ip -o -6 addr show`); `dind-guard.sh` guards both families.

**Credentials stay out of `dind`:**

```bash
docker compose exec dind sh -c 'test ! -e /home/node/.dsh && echo isolated'
```

## Writing tests against this daemon

- Publish on all of `dind`'s interfaces (`-p 5432`, `-p 0:5432`, or
  `ports: ["5432"]` in a compose file) and connect to `dind:<port>`.
  `-p 127.0.0.1::5432` binds `dind`'s loopback and cannot be reached.
- Tests that hardcode `127.0.0.1` or `localhost` for a container they started
  need a host setting (often `PGHOST`, `DB_HOST`, `REDIS_URL` and the like) set
  to `dind`.
- Testcontainers normally takes the host from `DOCKER_HOST`, so it connects
  to `dind` with no change. If a library or version does not, set its host
  override to `dind` (`TESTCONTAINERS_HOST_OVERRIDE`, or `TC_HOST` for
  Python). Ryuk mounts the daemon's own socket, which exists in `dind`.
- **Tests that hardcode `127.0.0.1` and have no host setting** (for example
  `docker run -p 127.0.0.1::5432` followed by a connection to
  `127.0.0.1:<port>`): run the whole suite in a container on the daemon's
  host network. There, `127.0.0.1` is `dind`'s loopback, where the port is
  published. Give that container the daemon's Unix socket and `dind`'s static
  `docker` CLI, so the suite can still start its containers. The TCP API is
  firewalled on loopback, but the socket is not. Run it from a directory
  under `/workspace`, since bind mounts resolve in `dind`:

  ```bash
  docker run --rm --network host \
    --user "$(id -u):$(id -g)" --group-add 2375 -e HOME=/tmp \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v /usr/local/bin/docker:/usr/local/bin/docker:ro \
    -v "$PWD:$PWD" -w "$PWD" node:22 npm test
  ```

  - `--user` and `--group-add 2375` make the files the suite writes belong to
    `node`. 2375 is the group of `/var/run/docker.sock` in `docker:dind`.
    Without them, the files belong to root, and `node` cannot change them
    (only delete them from its own directories).
  - Install dependencies in the Harness first (`npm ci`, then any code
    generation such as `npx prisma generate`). Native modules built there
    (Debian trixie) loaded in the Debian bookworm `node:22` image in our test.
    If yours do not, run `npm ci` in the runner container, or use a trixie
    `node` tag.
  - **Security cost:** the container holding the socket has the same full
    control of the daemon as the agent itself. Use it only for code the agent
    would run in the Harness anyway. Like any `--network host` container, it
    reaches `dind`'s loopback, and `dind-guard.sh` keeps it from the Harness
    and the rest of the stack's network. That holds only while it starts no
    privileged container on the host network (see "Docker access can remove
    the guard" in "Security model").

## Resource limits

The overlay sets no CPU, memory or PID limit on `dind`, so everything inner
containers run is bounded only by the host. The Harness keeps
`compose.yaml`'s `pids_limit: 512`. A fork bomb or a memory leak in a test
container can exhaust the host and take down its other services. Set limits
that suit your host in a local override file, added last:

```yaml
# compose.override-dind-limits.yaml (yours, not in this repository)
services:
  dind:
    pids_limit: 4096
    mem_limit: 8g
    cpus: 4
```

`mem_limit` covers `dockerd` and every inner container together. When it is
reached, the kernel kills a process inside `dind`, usually the largest test
container. `dind` restarts if `dockerd` itself is killed. The Harness keeps
running; its `docker` commands fail until `dind` is healthy again.

## Combining with Pocket ID / tsdproxy

The Harness keeps its own network and ports, so
[compose.pocket-id.yaml](../compose.pocket-id.yaml) and
[compose.tsdproxy.yaml](../compose.tsdproxy.yaml) apply unchanged: add
`compose.dind-sysbox.yaml` (and the Superagent companion) after them.

## Troubleshooting

- **`docker run --runtime=sysbox-runc` fails with `failed to pre-register with
  sysbox-fs … FuseServer InitWait error` (Ubuntu 25.04 and later):** the
  `fusermount3` AppArmor rule from [step 1](#1-install-sysbox-ce-on-the-host)
  is missing.
- **`driver=vfs` in `docker info` (slow image pulls/starts):** Check
  `df -T /var/lib/docker /var/lib/sysbox` and `sudo journalctl -u sysbox-mgr`.
  Sysbox needs `ext4` or `xfs` with `d_type=true` and kernel ≥ 5.15 (≥ 5.19 for
  native idmapped mounts).
- **`dind` never becomes healthy:** `docker compose logs dind`. A
  `dind-guard:` line means the firewall is in place; an iptables error before
  it means the rules could not be applied, and `dind` refuses to run without
  them.
- **Inner containers fail with `RWLayer ... is unexpectedly nil`, or the
  inner daemon's state is otherwise broken:** inner images, containers and
  volumes live in the `dind-data` volume. It survives `docker compose up`,
  `restart` and `--force-recreate`, which keeps pulled images cached. Stop
  `dind` cleanly (`docker compose stop dind`) rather than killing it. To start
  from an empty daemon, remove the container, then the volume (with
  `COMPOSE_FILE` exported as in step 2):

  ```bash
  docker compose rm -s -f dind
  docker volume rm "$(docker compose config --format json | jq -r '.name')_dind-data"
  docker compose up -d
  ```
- **`docker build` fails with `mkdir …: read-only file system`:** the
  client writes its config and build state under `$HOME/.docker`, and
  `HOME` (`/workspace`) may not be writable from a sandboxed session. Point
  it at a writable directory, for example the project's scratch directory:
  `DOCKER_CONFIG="$TMPDIR/.docker" docker build …`. `docker run` and
  `docker compose` work without it.
- **Why `docker:29.x-dind`, and not a newer line?** Engine 29 was tested on
  a live Sysbox host (Sysbox CE 0.7.2, Ubuntu 26.04, Linux 7.0;
  [#292](https://github.com/louisremi/dsh-software-factory/issues/292)),
  on a new `dind-data` volume and on one upgraded in place from 27.x. Renovate
  keeps the pin within `<30`; Engine 30 needs the same test before the pin
  moves. (The overlay first pinned 27.x, which is end of life and whose
  bundled runc lacks the late-2025 container-escape fixes.)
- **Live Sysbox verification:** this topology was tested with a privileged
  `dind` standing in for Sysbox. What remains to check on a Sysbox host
  (sandboxed sessions, TLS certificate ownership, the firewall) is tracked in
  [#293](https://github.com/louisremi/dsh-software-factory/issues/293).
