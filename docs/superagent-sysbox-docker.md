# Running Docker containers in Superagent with Sysbox

This guide lets agents inside the `superagent` variant (and any other variant of
this image) run disposable Docker containers — for example `postgres:16-alpine`
test databases, `docker compose` stacks or `docker buildx` builds — **without**
`--privileged` and **without** mounting the host's `/var/run/docker.sock`.

It pairs the `docker` client CLI baked into the image (`docker`, `docker compose`,
`docker buildx`) with a pinned `docker:27-dind` sidecar running under
[Nestybox Sysbox](https://github.com/nestybox/sysbox) (`runtime: sysbox-runc`),
layered on top of the standard Superagent compose stack:

| File | Adds |
| --- | --- |
| [compose.yaml](../compose.yaml) | Hardened `deepseek-harness` (`read_only`, `cap_drop: ALL`, `no-new-privileges`, loopback ports) |
| [compose.bwrap.yaml](../compose.bwrap.yaml) | Bubblewrap `security_opt` for hosts without Landlock |
| [compose.superagent.yaml](../compose.superagent.yaml) | Dedicated `dsh-superagent` project, isolated home & workspace volumes, `superagent` image |
| [compose.dind-sysbox.yaml](../compose.dind-sysbox.yaml) | Unprivileged `docker:27-dind` sidecar under `sysbox-runc` sharing loopback with `deepseek-harness` |

## Why a Sysbox sidecar instead of in-container `dockerd`

Running `dockerd` directly inside `deepseek-harness` would require switching the
image from non-root `USER node` to `USER root`, dropping `read_only: true`,
`cap_drop: ALL` and `no-new-privileges`, bundling the full Docker Engine into our
image, and exposing `/home/node/.dsh` (`gh` tokens, dsh credentials,
`orchestrator.sqlite`) to the daemon.

Instead, the image ships only the inert client binaries (`docker-cli`,
`docker-compose`, `docker-buildx`), and [compose.dind-sysbox.yaml](../compose.dind-sysbox.yaml)
runs `docker:27.5.1-dind` in a separate `dind` service under `runtime: sysbox-runc`:

- **Shared loopback (`network_mode: "service:dind"`):** Real-world test suites
  commonly run `docker run -d -p 127.0.0.1::5432 postgres:16-alpine`, query
  `docker port`, and connect to `127.0.0.1:<port>`. Because `deepseek-harness`
  shares `dind`'s network namespace, published container ports appear on
  `127.0.0.1` inside `deepseek-harness` identically to a native local Docker
  host, with no test changes or shims.
- **Matching `/workspace` bind mounts:** `dind` mounts the same
  `DSH_SUPERAGENT_WORKSPACE` at `/workspace`, so `docker run -v /workspace/...`
  resolves identically. On Linux ≥ 5.19, Sysbox uses VFS idmapped mounts to
  translate UIDs across the user namespace automatically.
- **Both containers on `sysbox-runc`:** Linux ties a network namespace to the
  user namespace that created it; sharing a network namespace across a standard
  `runc` container and a `sysbox-runc` container fails. Therefore both `dind`
  and `deepseek-harness` run under `runtime: sysbox-runc` in this overlay.

## Security model

- **No `--privileged`, no host `/var/run/docker.sock`.** Sysbox runs `dind` in a
  Linux user namespace: root inside `dind` maps to an unprivileged host UID
  range, and `/proc` and `/sys` are virtualized by `sysbox-fs`. Inner containers
  cannot see host containers, host volumes, or the host Docker daemon.
- **Harness credentials stay out of `dind`.** `dind` mounts only
  `DSH_SUPERAGENT_WORKSPACE:/workspace` — never `dsh-superagent-home`
  (`/home/node/.dsh`) and never your personal `DSH_WORKSPACE`. An inner test
  container cannot bind-mount `gh` auth tokens, dsh session secrets, or
  `orchestrator.sqlite`.
- **Loopback-only Docker API.** `dind` runs `dockerd --host=tcp://127.0.0.1:2375
  --host=unix:///var/run/docker.sock --tls=false` with `DOCKER_TLS_CERTDIR=""`.
  Port `2375` is never bound on `0.0.0.0` and never published to the host; only
  processes inside the `dind` + `deepseek-harness` shared loopback can reach it.
- **What remains shared:** The host Linux kernel (Sysbox is OS-level
  virtualization, not a hypervisor), outbound network access (unless restricted
  by firewall/egress controls), and the project directory mounted at
  `DSH_SUPERAGENT_WORKSPACE`. Keep `DSH_SUPERAGENT_WORKSPACE` scoped to the
  single repository the Superagent works on.

## Host prerequisites

1. **Supported Linux host with `systemd`:** Ubuntu 22.04 / 24.04 or Debian 12 /
   13 (official `.deb` packages exist for `amd64` and `arm64`; other systemd
   distros require building Sysbox from source).
2. **Linux kernel ≥ 5.15** (kernel **≥ 5.19** strongly recommended so native VFS
   idmapped mounts work without needing the `shiftfs` module).
3. **`ext4` or `xfs` (with `d_type=true`)** backing `/var/lib/docker` and
   `/var/lib/sysbox`. Avoid ZFS, Btrfs, or FUSE filesystems (such as Unraid's
   `/mnt/user` `shfs`), which break Sysbox overlay/idmapped storage.
4. **Docker CE** installed on the host, with **Docker Compose ≥ 2.24** (the
   overlay uses `!reset`).
5. **Sysbox CE ≥ v0.7.1:** Earlier versions had a `sysbox-fs` crash when sharing
   a network namespace (`network_mode: "service:..."`).

## Hosts without Landlock — and Unraid

**Sysbox itself does not use or require Landlock.** Whether it runs on a
non-Landlock host depends on the host OS:

### Standard Linux host without Landlock (Ubuntu/Debian, `bwrap` only)

Sysbox installs and runs natively. Note one important upstream caveat:

- **Superagent Executor sessions work:** `dsh-superagent` runs its Executor
  sessions with `danger-full-access`, which does not invoke `bwrap`.
- **Interactive sandboxed sessions hit `nestybox/sysbox#1058`:** When you open a
  normal sandboxed session in DSH Web on a non-Landlock host, `dsh-sandbox-local`
  invokes `bwrap --ro-bind / / --dev /dev --unshare-pid --proc /proc ...`.
  Sysbox has an open bug
  ([nestybox/sysbox#1058](https://github.com/nestybox/sysbox/issues/1058):
  `procfs mount fails with ENOENT after pivot_root into a fresh tmpfs`) that
  breaks `bwrap --proc` inside a `sysbox-runc` container. Until that bug is
  fixed, interactive sessions on a non-Landlock host running this overlay will
  need `danger-full-access` or manual approval, or you can track the
  isolated-bridge topology in
  [#288](https://github.com/louisremi/deepseek-harness-docker-augmented/issues/288)
  (where `deepseek-harness` stays on standard `runc` and `bwrap` works untouched).

On Ubuntu 23.10+ / 24.04+, keep the host sysctl already required by
[compose.bwrap.yaml](../compose.bwrap.yaml):

```bash
sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
```

### Unraid

**Sysbox cannot be installed natively on Unraid.** Unraid boots from USB into a
Slackware/BusyBox RAM rootfs without `systemd`, has no `.deb` package system,
and exposes shares over FUSE (`shfs`).

- **Recommended path on Unraid (strong isolation):** Create a lightweight
  **Ubuntu 24.04 or Debian 12/13 KVM VM** on Unraid (with an `ext4` or `xfs`
  virtual disk, keeping storage off `/mnt/user`), install Docker CE + Sysbox CE
  inside the VM, and run the compose stack below there.
- **Weaker fallback directly on Unraid (no VM, lower host isolation):** If you
  cannot run a VM, you can run a DinD sidecar on Unraid's native Docker using
  `docker:27.5.1-dind-rootless` with **`privileged: true`** instead of
  `runtime: sysbox-runc` (we intentionally do not check a `privileged: true`
  overlay into this repository). Inside that sidecar, `dockerd` runs rootless in
  a user namespace, which adds defense-in-depth over plain privileged `dockerd`,
  but the outer sidecar container still holds `privileged: true` on the Unraid
  host — treat it as noticeably weaker than Sysbox or a VM, and still keep
  `dsh-superagent-home` out of the sidecar's volumes. Because both containers
  then run under standard `runc`, `network_mode: "service:dind"` works alongside
  `bwrap` without hitting `nestybox/sysbox#1058`.

## 1. Install Sysbox CE on the host

Check the kernel and filesystem first:

```bash
uname -r                                  # >= 5.15 (>= 5.19 recommended)
df -T /var/lib/docker                     # ext4 or xfs
docker compose version                    # >= 2.24
```

Stop running Docker containers if the Sysbox installer asks (Sysbox restarts
`dockerd` while registering `sysbox-runc`), then download and install the latest
**Sysbox CE ≥ v0.7.1** `.deb` for your architecture from the
[Sysbox releases page](https://github.com/nestybox/sysbox/releases):

```bash
# Replace 0.7.1 and amd64 (or arm64) with the release you verified on GitHub:
SYSBOX_VER=0.7.1
ARCH=$(dpkg --print-architecture)
curl -fsSLO "https://github.com/nestybox/sysbox/releases/download/v${SYSBOX_VER}/sysbox-ce_${SYSBOX_VER}-0.linux_${ARCH}.deb"
sudo apt-get update
sudo apt-get install -y jq "./sysbox-ce_${SYSBOX_VER}-0.linux_${ARCH}.deb"
```

Verify that `sysbox-runc` is registered in `/etc/docker/daemon.json` and that a
basic Sysbox container starts:

```bash
sudo systemctl status sysbox-mgr sysbox-fs --no-pager
grep -A4 sysbox-runc /etc/docker/daemon.json
docker run --rm --runtime=sysbox-runc hello-world
```

### Enable `relaxed-read-only` if `read_only: true` fails to start

[compose.yaml](../compose.yaml) sets `read_only: true` on `deepseek-harness`.
Sysbox mounts virtualized anchors during startup and historically rejected
strict read-only rootfs containers unless `sysbox-mgr` runs with
`--relaxed-read-only`:

```bash
# Check whether sysbox-mgr already enables relaxed read-only mode:
sudo journalctl -u sysbox-mgr -n 50 --no-pager | grep -i "read-only"
```

If `deepseek-harness` fails to start with a `read-only file system` OCI error,
either enable `--relaxed-read-only` in a systemd drop-in for `sysbox-mgr`
(`sudo systemctl edit sysbox-mgr`), or override `read_only: false` on
`deepseek-harness` in a local override file.

## 2. Start Superagent with Sysbox DinD

From a checkout of this repository:

```bash
DSH_PORT=3082 DSH_DESKTOP_PORT=6082 DSH_SUPERAGENT_WORKSPACE=/abs/path/to/project \
  docker compose \
    -f compose.yaml \
    -f compose.bwrap.yaml \
    -f compose.superagent.yaml \
    -f compose.dind-sysbox.yaml \
    up -d
```

Check that both `dind` and `deepseek-harness` become healthy:

```bash
docker compose -p dsh-superagent ps
```

## 3. Verify end-to-end (real database container test)

Run the exact `postgres:16-alpine` sequence (`docker run`, `exec pg_isready`,
`port`, `psql` over `127.0.0.1`, `stop`) from inside `deepseek-harness`:

```bash
docker compose -p dsh-superagent exec deepseek-harness bash -ec '
  docker info --format "server={{.ServerVersion}} driver={{.Driver}}"
  cid=$(docker run -d --rm -p 127.0.0.1::5432 -e POSTGRES_PASSWORD=test postgres:16-alpine)
  trap "docker stop $cid >/dev/null" EXIT
  for _ in $(seq 1 30); do
    docker exec "$cid" pg_isready -U postgres >/dev/null 2>&1 && break
    sleep 1
  done
  port=$(docker port "$cid" 5432 | head -n1 | awk -F: "{print \$NF}")
  PGPASSWORD=test psql -h 127.0.0.1 -p "$port" -U postgres -c "SELECT 1;"
'
```

You should see `driver=overlay2` (not `vfs`) and `SELECT 1` succeed over
`127.0.0.1`. Also confirm credential isolation:

```bash
docker compose -p dsh-superagent exec dind sh -c 'test ! -e /home/node/.dsh && echo isolated'
```

## Combining with Pocket ID / tsdproxy

Because `deepseek-harness` uses `network_mode: "service:dind"`, `dind` owns the
shared network stack:

- **`compose.pocket-id.yaml`:** Works, except `deepseek-harness` cannot declare
  `extra_hosts` while using `network_mode: "service:dind"` — place any
  `extra_hosts` entry (for example `POCKET_ID_HOST:POCKET_ID_ADDRESS`) on the
  `dind` service instead.
- **`compose.tsdproxy.yaml`:** Move the `tsdproxy.*` labels and `ports: !override`
  (keeping `6080` on loopback only, never proxied) onto the `dind` service,
  because `deepseek-harness` has no separate Docker network IP of its own.

## Troubleshooting

- **`driver=vfs` in `docker info` (slow image pulls/starts):** Check
  `df -T /var/lib/docker /var/lib/sysbox` and `sudo journalctl -u sysbox-mgr`.
  Sysbox needs `ext4` or `xfs` with `d_type=true` and kernel ≥ 5.15 (≥ 5.19 for
  native idmapped mounts).
- **Inner containers fail with `RWLayer ... is unexpectedly nil` after recreating
  `dind`:** By default, [compose.dind-sysbox.yaml](../compose.dind-sysbox.yaml)
  leaves `/var/lib/docker` on `docker:dind`'s ephemeral volume to avoid
  containerd snapshotter metadata issues across Sysbox container recreations. If
  you mount a named volume on `/var/lib/docker` to cache pulled images, stop
  `dind` cleanly (`docker compose stop dind`) rather than killing it, and prune
  the volume if metadata corrupts.
- **`bwrap: Can't mount proc on /newroot/proc: No such file or directory`:**
  This is [nestybox/sysbox#1058](https://github.com/nestybox/sysbox/issues/1058).
  Superagent Executor sessions are unaffected (`danger-full-access`), while
  interactive sessions on a non-Landlock host need approval or
  `danger-full-access` until Sysbox fixes `#1058`.
- **Why `docker:27.5.1-dind` (and not `28`/`29`)?** The `27.x` line is widely
  reported stable under Sysbox, whereas newer Docker `28+` / containerd updates
  occasionally introduce regressions with Sysbox's inner `runc` interception.
  Renovate keeps the pin current within `<28`; moving to `28+` should be tested
  on a live Sysbox host first.
