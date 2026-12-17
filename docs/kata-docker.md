# Running Docker containers from the Harness with Kata Containers

This guide gives the agents of any variant a Docker daemon of their own,
isolated inside a lightweight KVM virtual machine with its own guest Linux
kernel. They can run disposable containers — `postgres:16-alpine` test
databases, `docker compose` stacks, `docker buildx` builds — **without**
`--privileged`, **without** the host's `/var/run/docker.sock`, and **without**
sharing the host kernel with inner containers.

This is the VM-isolated alternative to the [Sysbox overlay](sysbox-docker.md).
The Harness image itself does not change: it ships only the Docker client
(`docker`, `docker compose`, `docker buildx`). The daemon is the same pinned
`docker:29-dind` sidecar, run under [Kata Containers](https://katacontainers.io/)
(`runtime: kata`, using Kata's actively maintained Rust runtime `runtime-rs`
with QEMU), added by an overlay on top of the stack you already run:

| File | Adds |
| --- | --- |
| [compose.yaml](../compose.yaml) | Hardened `deepseek-harness` (`read_only`, `cap_drop: ALL`, `no-new-privileges`, loopback ports) |
| [compose.bwrap.yaml](../compose.bwrap.yaml) | Bubblewrap variant and its `security_opt`, for hosts without Landlock |
| [compose.superagent.yaml](../compose.superagent.yaml) | Superagent stack: its own project, home and workspace |
| [compose.dind-kata.yaml](../compose.dind-kata.yaml) | The `dind` sidecar under `runtime: kata` on the stack's network, TLS client certificates for the Harness |
| [compose.dind-kata.superagent.yaml](../compose.dind-kata.superagent.yaml) | Superagent stack only: `dind` mounts the Superagent's workspace instead of `DSH_WORKSPACE` |
| [dind/dind-kata-entrypoint.sh](../dind/dind-kata-entrypoint.sh) | Kata guest wrapper: remounts `/sys` & `/proc/sys` writable, loop-mounts a sparse `ext4` image on `/var/lib/docker`, then hands off to `dind-guard.sh` |
| [dind/dind-guard.sh](../dind/dind-guard.sh) | Shared firewall entrypoint: blocks inner containers from the Compose network, then runs `docker:dind`'s own entrypoint |

## Kata Containers vs Sysbox

Both overlays share the same Harness-side configuration, TLS setup, and
`dind-guard.sh` firewall, and use separate data volumes (`dind-kata-data` vs
`dind-data`), so you can swap between them by changing the `-f` overlay files.

| | Kata Containers (`compose.dind-kata.yaml`) | Sysbox (`compose.dind-sysbox.yaml`) |
| --- | --- | --- |
| Isolation boundary | KVM microVM with its own guest Linux kernel | Linux user namespace + `sysbox-fs` (shared host kernel) |
| Best fit | Superagent watching public/untrusted repos, or hosts wanting hardware VM isolation | Hosts without `/dev/kvm`, or when minimal per-sidecar RAM overhead matters |
| Upstream maintenance | Actively maintained (`runtime-rs`, regular 4.x releases) | Slowing upstream activity |
| Host requirements | `/dev/kvm` (bare metal or nested virtualization), Docker CE ≥ 26 | `systemd`, Linux ≥ 5.19 (idmapped mounts), `ext4`/`xfs` |
| Inner storage | Sparse `ext4` loopback image in `dind-kata-data` → native `overlayfs` | Native `overlayfs` on host `ext4`/`xfs` |
| Per-sidecar overhead | Dedicated QEMU microVM + `virtiofsd` RAM + slightly slower cold start | Negligible baseline memory overhead |

## How it works

```
 host 127.0.0.1:3080/6080
          │
 ┌────────┴───────────┐  the stack's network       ┌───────────────────────────────┐
 │ deepseek-harness   │ ─ tcp://dind:2376, TLS ─▶  │ dind (kata: QEMU microVM)     │
 │ runc, read_only,   │ ─ dind:<published port> ▶  │  own guest kernel             │
 │ cap_drop ALL, bwrap│                            │  ext4 loop → /var/lib/docker  │
 │ or Landlock sandbox│ ◀─────── ✗ blocked ─────── │  dockerd, dind-guard          │
 └────────────────────┘                            │  └─ inner containers          │
    /workspace ◀──────── same volume (virtiofs) ───┴──────────────▶ /workspace     │
                                                   └───────────────────────────────┘
```

- **Only `dind` runs under Kata.** The Harness keeps its standard `runc`
  runtime, its own network namespace, and all of `compose.yaml`'s hardening.
  Its sandbox works as without the overlay (bwrap or Landlock), and the GitHub
  Login, Pocket ID, and tsdproxy overlays compose unchanged. `dind` joins the
  stack's existing network rather than a second one: upstream's Web relay
  listens on exactly one interface and refuses to start when the Harness has
  two.
- **The Harness reaches the daemon at `tcp://dind:2376` with TLS.** Identical
  to the Sysbox overlay: `docker:dind` generates a CA, server certificate, and
  client certificate on first start; the Harness mounts only
  `dind-certs-client` read-only and receives `DOCKER_HOST`,
  `DOCKER_TLS_VERIFY`, and `DOCKER_CERT_PATH`.
- **Native `overlayfs` via a sparse `ext4` loopback image.** Kata shares Docker
  volumes into the VM over `virtiofs` (`kataShared`), which Linux's OverlayFS
  cannot use as an upper layer (without intervention, `dockerd` either fails
  or falls back to `vfs`). `dind/dind-kata-entrypoint.sh` mounts the
  `dind-kata-data` volume at `/var/lib/docker-backing`, installs `e2fsprogs`
  via Alpine's signed `apk` repo when needed (`docker:29-dind` omits it, so the
  first start needs network access),
  creates a sparse `ext4` file (`docker.img`, bounded by
  `DSH_DIND_KATA_DISK_SIZE`, default `20G`) on first start, runs `e2fsck -p`
  on subsequent starts, and loop-mounts it onto `/var/lib/docker` using the
  guest kernel's built-in `loop`, `ext4`, and `overlay` drivers. Cached images
  survive restarts and recreates, and only written blocks consume host disk
  space.
- **Same `/workspace` in both, without idmapped mounts.** Kata shares
  `/workspace` and `/certs/client` over `virtiofs` (`virtiofsd`) in the same
  UID/GID space as the host and the `runc` Harness — no Linux user namespace
  remapping is involved, so Sysbox's Linux ≥ 5.19 idmapped-mount requirement
  does not apply (see the [Security model](#security-model) for what that
  means for a host-directory workspace). Only `/workspace` is shared: Superagent Ticket directories
  must live under `/workspace` (see
  [superagent.md](superagent.md#moving-the-ticket-directory-root)).
- **DNS inside the Kata VM (`DSH_DIND_KATA_DNS`):** on user-defined Compose
  networks, Docker writes `nameserver 127.0.0.11` (its host-side embedded DNS),
  which is unreachable inside a Kata VM
  ([kata-containers#6688](https://github.com/kata-containers/kata-containers/issues/6688)).
  `dind` never needs Compose service discovery (only the `runc` Harness
  resolves `dind`, and `dind-guard.sh` blocks the Compose subnet anyway), so
  `dind-kata-entrypoint.sh` replaces `127.0.0.11` in `/etc/resolv.conf` with
  `DSH_DIND_KATA_DNS` if set, otherwise any non-loopback IP from Docker's
  `# ExtServers:` hint, otherwise `1.1.1.1` and `9.9.9.9`. Set
  `DSH_DIND_KATA_DNS` (space- or comma-separated IPv4/IPv6 addresses; an entry
  that is not an address, or a list with none, stops `dind` from starting) if
  your network requires a specific internal resolver. A resolver on the Compose
  network's gateway (for example `172.x.0.1`) cannot be used: `dind-guard.sh`
  drops every connection to the Compose subnets. The setting only applies when
  Docker wrote `127.0.0.11`; otherwise `dind` logs a warning and leaves
  `/etc/resolv.conf` alone.
- **Published ports are on `dind`, not `127.0.0.1`.** Publish with `-p 5432`
  (not `-p 127.0.0.1::5432`) and connect to `dind:<port>`.

## Security model

- **Hardware VM boundary (own guest kernel).** Every inner container runs
  inside Kata's QEMU microVM under Kata's stock guest kernel, not the host
  kernel. A kernel exploit triggered by untrusted test code or a malicious
  container image inside `dind` compromises the disposable guest kernel rather
  than the host.
- **`privileged: false`, zero host block devices in the VM.** Under Docker
  Engine (unlike Kubernetes/containerd CRI, which has
  `privileged_without_host_devices`), setting `privileged: true` causes Docker
  to enumerate every host `/dev/*` device into `spec.linux.devices`. Kata
  (`runtime-rs` and the Go runtime alike) hotplugs block devices listed in
  `spec.linux.devices` into QEMU as virtual drives — exposing host disks to
  the VM or crashing startup. `compose.dind-kata.yaml` therefore keeps
  `privileged: false` and instead grants in-guest permissions explicitly
  (`cap_add: [ALL]`, `security_opt: [apparmor=unconfined, seccomp=unconfined]`,
  `device_cgroup_rules: ["a *:* rwm"]`), while `dind-kata-entrypoint.sh`
  remounts the guest's `/sys` and `/proc/sys` read-write. Host block devices
  never enter the OCI spec or the VM. **Do not remove `runtime: kata`** from
  this overlay: those capabilities and the in-guest `/sys` and `/proc/sys`
  remounts act on the Kata guest kernel, not the host kernel. One caveat is
  not verified: `device_cgroup_rules` is part of the OCI spec that Docker also
  uses for the container's host-side cgroup, where the Kata shim, QEMU and
  `virtiofsd` run. Whether Kata applies it there (loosening the host's device
  allowlist for the VMM) depends on the Kata version; check the sandbox cgroup
  of a running `dind` if that matters for your threat model.
- **Inner containers cannot reach the Harness.** `dind/dind-guard.sh` runs
  inside the Kata guest before `dockerd` starts and installs IPv4 (and IPv6,
  when present) `mangle`-table netfilter rules blocking all Compose subnets
  (the Harness's dsh on 3080 and unauthenticated noVNC on 6080, plus Pocket ID
  or tsdproxy) and keeping ports 2375/2376 off inner bridges. Kata's stock
  guest kernel builds in every required netfilter/xtables/nftables module.
  The same accepted caveat as Sysbox applies: a session with Docker access can
  start a `--network host` container with `--privileged` or `NET_ADMIN` to
  flush `dind`'s guest iptables rules (that session already runs inside the
  Harness and already controls the daemon; flushing guest iptables still does
  not cross the KVM boundary to the host).
- **Harness credentials stay out of `dind`.** `dind` mounts `/workspace`, never
  `/home/node/.dsh` (`gh` tokens, dsh session secrets, `orchestrator.sqlite`).
- **Docker access is root over the workspace, for every session.** Any session
  that can talk to `dind:2376` can mount `/workspace` as root in an inner
  container and write anywhere inside `/workspace`. Scope the workspace to what
  those sessions should access (a single repository for the Superagent).
- **The shared workspace crosses the VM boundary: use a named volume for
  untrusted repositories.** Because `virtiofsd` serves `/workspace` in the
  host's UID/GID space with no idmapping (see above), root in the guest is
  root over the files behind `/workspace` on the host. Test code that reaches
  `dind` can create root-owned files there, including setuid ones. If
  `DSH_WORKSPACE` or `DSH_SUPERAGENT_WORKSPACE` is a host directory, a host
  user or process that later executes a file from it can be handed root. The
  VM boundary does not prevent this, since the share is writable by design.
  - **Untrusted code** (public or contributor-supplied repositories, the
    Superagent on such a repository): leave the workspace a **named Docker
    volume**, the default (`dsh-workspace`, `dsh-superagent-workspace`). Its
    files live under Docker's data root, which host users do not normally
    execute from. You lose editing the project from the host; work through
    the Harness, or copy files out and inspect them before running anything.
  - **Host directory** (`DSH_WORKSPACE=/abs/path/to/project`): only for
    repositories you trust as much as your own shell, and keep host-side
    execution of files in that directory off (do not run binaries or scripts
    from it on the host; review what appears there first). A `nosuid` flag on
    the container's bind mount does not help: the guest creates the file
    regardless, and what matters is how the host reaches it afterwards.
  - The Harness itself is not affected: it runs with `no-new-privileges` and
    `cap_drop: ALL`, so it cannot gain privileges from such a file.
  - Whether `virtiofsd` can be hardened is tracked in #380.
- **What remains shared:** the KVM/QEMU hypervisor and `virtiofsd` boundary
  (not the host Linux kernel — unlike Sysbox, which shares the host kernel),
  outbound network access (inner containers reach whatever `dind` can reach,
  including your LAN, unless the host restricts egress), and host CPU, memory,
  and disk (see [Resource sizing and limits](#resource-sizing-and-limits)). Note
  also that `deepseek-harness` itself still runs under `runc` on the host
  kernel (hardened with `read_only`, `cap_drop: ALL`, `no-new-privileges`, and
  Landlock/bwrap).

## Host prerequisites

1. **Linux host with KVM (`/dev/kvm`):**
   - Bare metal with Intel VT-x or AMD-V (x86_64) or ARM virtualization
     extensions (`arm64`), **or**
   - A VM with **nested virtualization enabled** and a `host-passthrough` CPU
     model (expect slower inner builds than bare metal).
2. **`amd64` or `arm64` architecture.**
3. **Docker CE ≥ 26** on the host, with Docker Compose v2.
4. **`zstd` and `jq`** (to unpack `kata-static` and update
   `/etc/docker/daemon.json`).
5. **No special host filesystem or Linux ≥ 5.19 idmapped-mount requirement**
   (unlike Sysbox): `dind-kata-data` only needs to store a sparse file, and
   `virtiofs` shares `/workspace` without user-namespace remapping.

Only `dind` runs under Kata. On a host without Landlock, run the Harness as
usual with the bwrap variant and [compose.bwrap.yaml](../compose.bwrap.yaml).

### Unraid

**Kata Containers cannot be installed natively on Unraid** in a supported way
(Unraid's USB Slackware RAM rootfs lacks standard persistent package
management and `systemd`).

- **Recommended path on Unraid:** Create a lightweight **Ubuntu 24.04/26.04 or
  Debian 12/13 KVM VM** on Unraid with **nested virtualization enabled** (CPU
  mode `host-passthrough`), install Docker CE + Kata Containers inside the VM,
  and run the compose stack there. Expect noticeably slower inner container
  builds under nested virtualization compared to bare metal.

## 1. Install Kata Containers (`runtime-rs`) and configure Docker

Check KVM and Docker first:

```bash
ls -la /dev/kvm                          # must exist
docker --version                         # >= 26
docker compose version                   # v2
```

Install `zstd` and `jq` if missing, then download and verify the official
**Kata Containers `kata-static`** release (`runtime-rs`, actively maintained
default runtime) from the
[Kata Containers releases page](https://github.com/kata-containers/kata-containers/releases):

```bash
KATA_VER=4.4.0
ARCH=$(dpkg --print-architecture 2>/dev/null || uname -m | sed -e 's/x86_64/amd64/' -e 's/aarch64/arm64/')

# sha256 of the kata-static tarball of KATA_VER, as published on its GitHub
# release page (update both when you change KATA_VER):
case "${ARCH}" in
  amd64) KATA_SHA256=ccbc0cbc591089d0c57012b78da64b23ef43e0bac0f869dc7bfebe8588c33986 ;;
  arm64) KATA_SHA256=9dd4407d4b756858fe9ce33322a605f5a932743839a8ec47108e8513dcc3aaa3 ;;
esac
curl -fsSLO "https://github.com/kata-containers/kata-containers/releases/download/${KATA_VER}/kata-static-${KATA_VER}-${ARCH}.tar.zst"
# Chained with &&: nothing is unpacked unless the digest matches.
echo "${KATA_SHA256}  kata-static-${KATA_VER}-${ARCH}.tar.zst" | sha256sum --check --strict - \
  && sudo tar --zstd -xf "kata-static-${KATA_VER}-${ARCH}.tar.zst" -C / \
  && rm -f "kata-static-${KATA_VER}-${ARCH}.tar.zst"
```

Register the `kata` runtime in `/etc/docker/daemon.json` pointing at the
`runtime-rs` shim and its QEMU configuration (the VMM tested with Docker by
upstream Kata). If `/etc/docker/daemon.json` already exists (for example, with
`sysbox-runc` registered), merge the `kata` entry into `"runtimes"` with `jq`
so existing settings are preserved:

```bash
sudo mkdir -p /etc/docker
tmp=$(mktemp)
if [ -s /etc/docker/daemon.json ]; then
  jq '.runtimes.kata = {
    "runtimeType": "/opt/kata/runtime-rs/bin/containerd-shim-kata-v2",
    "options": {
      "ConfigPath": "/opt/kata/share/defaults/kata-containers/runtime-rs/configuration-qemu-runtime-rs.toml"
    }
  }' /etc/docker/daemon.json > "$tmp"
else
  jq -n '{
    "runtimes": {
      "kata": {
        "runtimeType": "/opt/kata/runtime-rs/bin/containerd-shim-kata-v2",
        "options": {
          "ConfigPath": "/opt/kata/share/defaults/kata-containers/runtime-rs/configuration-qemu-runtime-rs.toml"
        }
      }
    }
  }' > "$tmp"
fi
sudo install -m 0644 "$tmp" /etc/docker/daemon.json
rm -f "$tmp"
sudo systemctl restart docker
```

Verify that Docker starts a container inside Kata's guest kernel (the printed
kernel version should differ from `uname -r` on the host):

```bash
uname -r
docker run --rm --runtime=kata alpine:3 uname -r
```

> **Stock guest kernel:** Kata's bundled guest kernel already enables
> `overlayfs`, `ext4`, `loop`, `bridge`, `veth`, `tmpfs` xattrs, and the full
> `netfilter`/`iptables`/`nftables` `mangle` + `conntrack` + `multiport` +
> `addrtype` stack. No custom kernel build is required.

## 2. Start the stack with the overlay

Run everything from a checkout of this repository (the overlay mounts
`dind/dind-kata-entrypoint.sh` and `dind/dind-guard.sh` from it).

Personal Harness, any variant (on a host without Landlock, insert
`compose.bwrap.yaml` after `compose.yaml`):

```bash
export COMPOSE_FILE=compose.yaml:compose.dind-kata.yaml
DSH_WORKSPACE=/abs/path/to/project docker compose up -d
```

Superagent stack: pass **both** Kata files, with
`compose.dind-kata.superagent.yaml` last (without it, `dind` mounts
`DSH_WORKSPACE` instead of the Superagent's workspace):

```bash
export COMPOSE_FILE=compose.yaml:compose.superagent.yaml:compose.dind-kata.yaml:compose.dind-kata.superagent.yaml
DSH_PORT=3082 DSH_SUPERAGENT_WORKSPACE=/abs/path/to/project \
  docker compose up -d
```

Optional: set `DSH_DIND_KATA_DISK_SIZE` (default `20G`, e.g. `40G`) before the
first start to change the sparse `ext4` disk size for `/var/lib/docker`, or
`DSH_DIND_KATA_DNS` (e.g. `192.168.1.1` or `1.1.1.1 8.8.8.8`) to override the
DNS servers used inside the Kata VM.

The examples above use a host directory for convenience. For untrusted
repositories keep the default named volume instead (omit `DSH_WORKSPACE` /
`DSH_SUPERAGENT_WORKSPACE`): see
[Security model](#security-model).

Check that both `dind` and `deepseek-harness` become healthy:

```bash
docker compose ps
```

## 3. Verify

You can run the repository's automated smoke test against your Kata host before
starting your own stack:

```bash
scripts/smoke-dind-kata.sh
```

Or verify your running stack directly (with `COMPOSE_FILE` exported as in step
2):

**Guest kernel, storage driver, and a database container:**

```bash
docker compose exec dind uname -r    # Kata guest kernel (differs from host uname -r)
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

You should see `driver=overlayfs` (or `overlay2`, never `vfs`) and `SELECT 1`
succeed.

**Zero host block devices in the VM:**

```bash
docker compose exec dind sh -c '
  for b in /sys/block/*; do
    n=${b##*/}
    case "$n" in loop*|ram*|zram*) continue ;; esac
    echo "$n ro=$(cat "$b/ro") sectors=$(cat "$b/size")"
  done
'
```

No writable (`ro=0`) non-loop host disk should appear.

**Shared `/workspace`, firewall (`dind-guard.sh`), and credential isolation:**
run the same verification commands from
[docs/sysbox-docker.md § 3. Verify](sysbox-docker.md#3-verify) — they apply
verbatim here (and check `docker compose logs dind` for both `dind-kata:` and
`dind-guard:` lines).

## Writing tests and inner container limits

All test-writing guidance from
[docs/sysbox-docker.md](sysbox-docker.md#writing-tests-against-this-daemon)
(publishing with `-p <port>`, connecting to `dind:<port>`, Testcontainers
`DOCKER_HOST`, `--user "$(id -u):$(id -g)"` so files written to `/workspace`
belong to `node`, and the Docker-socket runner recipe for loopback-hardcoded
suites) applies unchanged.

Because `dind` runs inside a Kata microVM, several Docker features behave
differently for inner containers than on a bare host:

- **`--network host`:** shares the **Kata VM's** network namespace (the `dind`
  container's Compose network), never the host's network stack. `dind-guard.sh`
  still blocks the Harness and Compose subnets unless flushed.
- **`--pid host`:** sees only processes inside the **Kata VM** (`dockerd`,
  `kata-agent`, inner containers), never host processes.
- **`--device` and `--privileged` on inner containers:** only expose virtual
  devices inside the **Kata VM's** guest kernel (such as `/dev/loop*` or
  `/dev/net/tun`), never host hardware or host disks.
- **No nested KVM:** Kata's stock guest kernel does not enable nested KVM, so
  inner containers cannot launch KVM VMs (e.g. Android KVM emulators).
- **Large files over `/workspace`:** `/workspace` crosses `virtiofs` between the
  host and the Kata VM, while `/var/lib/docker` lives on the guest's `ext4`
  loopback image (which itself sits on `dind-kata-data` over `virtiofs`). For
  heavy `node_modules` or build caches inside inner containers, prefer named
  Docker volumes (inside `/var/lib/docker`) over bind-mounting build output
  directories through `/workspace`.

## Resource sizing and limits

Unlike Sysbox (where an idle sidecar costs only a few megabytes of RAM), each
Kata `dind` sidecar boots its own QEMU microVM and `virtiofsd` process.

### How Kata VM resources are sized

In Kata's `configuration-qemu-runtime-rs.toml`:

- When **no** `cpus` or `mem_limit` is set on `dind` in Compose, the VM starts
  with Kata's defaults (`default_vcpus`, typically `1`, and `default_memory`,
  typically `2048 MiB`). Running `docker build` on 1 vCPU can feel slow.
- When you **do** set `cpus` and `mem_limit` in a local Compose override, Kata
  sizes the VM's vCPUs and memory up to those limits (capped by
  `default_maxvcpus` and `default_maxmemory` in the Kata config).

Add a local override file (not checked into this repository) tuned for your
host:

```yaml
# compose.override-dind-kata-limits.yaml (yours, not in this repository)
services:
  dind:
    cpus: 4
    mem_limit: 4g
    pids_limit: 4096
```

### Planning capacity across multiple stacks

Budget per running Kata `dind` sidecar:

- **Idle VM overhead:** ~150–300 MiB of host RSS for QEMU + guest kernel +
  `virtiofsd` + `dockerd` (before inner containers allocate memory; exact
  numbers vary with `virtio_fs_cache` and workload).
- **Active workload RAM:** whatever `mem_limit` (or `default_memory`) you give
  the VM — typically `2–4 GiB` for a test database + test runner, `4–8 GiB`
  for heavy builds or multi-container Compose stacks.
- **Example host sizing:** 1 personal Harness + 2 Superagents, each with its
  own Kata `dind` sidecar at `4 GiB` limit, needs ~12 GiB headroom for the
  three sidecars when all three run tests simultaneously, plus the Harnesses'
  own memory. Note that unused memory inside a VM is only committed as
  touched (and reclaimed when `enable_virtio_mem` / memory ballooning is
  configured in Kata), so idle Superagents consume closer to their baseline
  overhead than their full `mem_limit`.
- **Disk:** `DSH_DIND_KATA_DISK_SIZE` (default `20G`) creates a **sparse** file
  in `dind-kata-data`: it starts at a few megabytes and grows only as images
  and layers are pulled, up to the configured cap. It does not shrink
  automatically after `docker system prune` (reclaim host space by recreating
  the `dind-kata-data` volume; see [Troubleshooting](#troubleshooting)). The
  size is applied only when `docker.img` is created: raising
  `DSH_DIND_KATA_DISK_SIZE` on an existing volume changes nothing (`dind`
  logs a warning with the real size), so recreate the volume to resize.

### `tmpfs` instead of the sparse `ext4` disk is not supported

Kata's stock guest kernel could run `overlayfs` on a RAM-backed `tmpfs`, but
this overlay does not offer it: `dind-kata-entrypoint.sh` is what makes `/sys`
and `/proc/sys` writable, rewrites the DNS servers and then loop-mounts the
`ext4` image, and `dockerd` cannot start without the first two under
`privileged: false`. Going back to `dind-guard.sh` as the entrypoint therefore
leaves `dind` unable to start or to resolve names. To reclaim disk space, or to
start from an empty image cache, recreate the `dind-kata-data` volume (see
[Troubleshooting](#troubleshooting)).

## Combining with GitHub Login / Pocket ID / tsdproxy

The Harness keeps its own network and ports, so
[compose.pocket-id.yaml](../compose.pocket-id.yaml) and
[compose.tsdproxy.yaml](../compose.tsdproxy.yaml) (as well as
[docs/github-login.md](github-login.md)) apply unchanged: add
`compose.dind-kata.yaml` (and the Superagent companion) after them.

## Troubleshooting

- **`/dev/kvm: no such file or directory` or QEMU fails to start:** check that
  hardware virtualization (VT-x / AMD-V) is enabled in BIOS/UEFI, or nested
  virtualization + `host-passthrough` is enabled on your VM host.
- **`unknown or invalid runtime name: kata`:** check `/etc/docker/daemon.json`
  and run `sudo systemctl restart docker`. Confirm `kata` appears in
  `docker info --format '{{json .Runtimes}}'`.
- **`dind` never becomes healthy:** inspect `docker compose logs dind`. You
  should see both `dind-kata: mounted /var/lib/docker-backing/docker.img …`
  and `dind-guard: inner containers cannot reach …`. An error before those
  lines means either the `ext4` loop mount or the netfilter rules failed, and
  `dind` fails closed rather than starting unprotected or on `vfs`.
- **`e2fsck failed` on startup, out of space in `/var/lib/docker`, or need to
  reclaim sparse-file disk space:** stop and remove `dind`, then remove the
  `dind-kata-data` volume and bring the stack back up (with `COMPOSE_FILE`
  exported as in step 2):

  ```bash
  docker compose rm -s -f dind
  docker volume rm "$(docker compose config --format json | jq -r '.name')_dind-kata-data"
  docker compose up -d
  ```

  To increase the cap on the fresh volume, export a larger
  `DSH_DIND_KATA_DISK_SIZE` (e.g. `40G`) before `docker compose up -d`.
- **Slow `docker build` inside Kata:** check whether `dind` has no `cpus`
  override — Kata's default `default_vcpus` is `1`. Add a local override with
  `cpus: 4` (and `mem_limit: 4g` or higher).
- **`docker build` fails with `mkdir …: read-only file system`:** point
  `DOCKER_CONFIG` at a writable directory, for example
  `DOCKER_CONFIG="$TMPDIR/.docker" docker build …`.
- **Why `docker:29.x-dind`?** `compose.dind-kata.yaml` shares the exact pinned
  29.x image digest with `compose.dind-sysbox.yaml`; `scripts/static-check.sh`
  keeps both in sync, Renovate bumps both together within `<30`, and CI runs
  `scripts/smoke-dind-kata.sh` on every bump.
- **Verification scope:** `scripts/smoke-dind-kata.sh` verifies VM isolation,
  zero host block device leakage, `ext4` loopback + `overlayfs`, restart
  persistence, `dind-guard.sh` (IPv4 + IPv6), shared `/workspace` & TLS cert
  permissions, and inner builds/runs under Kata `runtime-rs` in CI. Full
  bare-metal benchmarks against Sysbox and multi-stack memory sizing with live
  sandboxed Harness sessions are tracked in the follow-up verification issue.
