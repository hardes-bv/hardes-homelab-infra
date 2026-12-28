# Node Storage Migration Runbook: eMMC boot + NVMe system volumes

## Overview

Migrates each node to the split storage layout introduced with Talos v1.14 `VolumeConfig` / `RawVolumeConfig` documents:

- **eMMC** (`/dev/mmcblk0`) remains the boot/system disk: EFI, BOOT, META, STATE partitions. Boot files are only read at power-on and during upgrades, so eMMC speed no longer matters, and the eMMC remains available as a recovery path.
- **NVMe** holds all hot data as separate partitions:

| Partition | Size | Contents |
|-----------|------|----------|
| `ETCD` | 10 GiB — control-plane nodes only | `/var/lib/etcd`, isolated from image pulls and logs |
| `CRI` | 150 GiB | `/var/lib/containerd`: images + container writable layers; decouples kubelet `imagefs` from `nodefs` so image pulls cannot cause node-wide `DiskPressure` |
| `EPHEMERAL` | capped at 100 GiB | `/var` remainder: dir-backed `KUBELET` + `LOG`, pod logs, emptyDir |
| `r-miroir` | min 1 TiB, `grow: true` → remainder (~1.5 TiB) | raw partition for the Miroir CSI LVM-thin pool |

NVMe budget: ~260 GiB fixed of ~1.86 TiB, leaving ~1.5 TiB for `r-miroir`.

Patches (in `talos/{desk8s,rack8s}/patches/`):

- `all-storage.yaml` — `EPHEMERAL` + `CRI` VolumeConfigs (all nodes)
- `controlplane-storage.yaml` — `ETCD` VolumeConfig (control-plane only)
- `all-miroir.yaml` — `RawVolumeConfig` `name: miroir` (Talos adds the `r-` prefix automatically → `/dev/disk/by-partlabel/r-miroir`)

These replace the `all-ephemeral-size.yaml` / `all-longhorn.yaml` patches referenced by the previous version of this runbook, which were never created.

**Maintenance mode via usbboot (no USB stick):** these CM4 nodes have no USB boot option in the firmware boot menu. Instead, each node is put into USB device-boot mode (nRPIBOOT) and attached to the Mac, where `rpiboot` ([raspberrypi/usbboot](https://github.com/raspberrypi/usbboot)) exposes the eMMC — and on CM4 with the `mass-storage-gadget64` payload, usually the NVMe as well — as USB mass-storage disk(s). The eMMC is zeroed and flashed with the Talos base image **from the Mac**; after a standalone reboot the node boots Talos from the eMMC into maintenance mode, where the remaining steps (NVMe wipe, `apply-config`) run **over the LAN**. While attached via usbboot the CM4 runs no OS, so no `talosctl`/`kubectl` command works until the standalone reboot.

> **Permanence warning:** Talos honors volume configuration only when a volume is first provisioned. Backing (directory vs. dedicated partition) and sizes cannot be changed afterwards without wiping and reinstalling the node. **Validate the layout on one worker (desk8s-w5) before migrating any other node.**

Longhorn has been uninstalled and Miroir is not yet installed, so there are **no storage replica rebuilds** during this migration.

**Time per node:** ~30–60 minutes, including ~15–25 minutes of usbboot imaging over the CM4's USB 2.0 port. **Order:** workers first, then control-plane nodes one at a time — never two CP nodes simultaneously.

---

## desk8s: Shared Backplane Power (Super6C)

The 5 desk8s nodes share the Super6C backplane power, and the nRPIBOOT jumper / USB cabling can only be changed with the board powered off. **Every node reprovision therefore causes full-cluster power cycles.** rack8s nodes are powered independently and follow the standard procedure below.

### Safety rules

1. **Never cut board power while any node is running.** Gracefully shut down every running node first and wait until they are unreachable:
   ```bash
   talosctl --talosconfig talos/desk8s/talosconfig --nodes <ip> shutdown
   ```
   Unclean power cuts corrupt XFS filesystems and etcd WAL files — the desk8s NVMe already shows 78 unsafe shutdowns; do not add to that counter.
2. **Shut down the target BEFORE `kubectl delete node`.** Deleting the Node object while the node still runs prevents the kubelet from completing the graceful shutdown (status updates and pod termination fail against deleted API objects) and the shutdown sequence times out. Correct order: cordon/drain → `talosctl shutdown` → power off → `kubectl delete node`.
3. **Take an etcd snapshot before every control-plane window**, stored off-cluster (on the Mac), only while quorum is healthy:
   ```bash
   talosctl --talosconfig talos/desk8s/talosconfig --nodes <cp-ip> etcd snapshot ./etcd-backup-$(date +%Y%m%d-%H%M%S).db
   ```
4. **One node out at a time.** For CP nodes: `etcd remove-member` first, and never start the next CP window until `etcd status` shows 3 healthy members again.
5. **Checkpoint after every board power-on** before doing anything else:
   ```bash
   kubectl --context admin@desk8s get nodes                                              # expected nodes Ready
   talosctl --talosconfig talos/desk8s/talosconfig --nodes <cp-ips> etcd status          # quorum intact
   ```
6. **Drain the target first** and confirm the remaining 4 nodes (4× 8 GB RAM) can carry the workloads.

### Per-node window (two board power cycles)

A board power-on with the nRPIBOOT jumper fitted on *only* the target slot leaves the target in USB boot mode while the other nodes boot normally and rejoin — so the cluster stays available on the remaining nodes during the slow imaging step.

| Phase | Runbook steps | Board power | Cluster state |
|-------|---------------|-------------|---------------|
| A — prep | Step 1 (CP: Step 2 — etcd snapshot + `etcd remove-member`) | on | full (5 nodes) |
| B — power cycle #1 | Step 2 (shut down target) + shut down remaining nodes → board off → Step 3 (jumper ON, USB, board on) → Step 4 (delete node — target in USB boot mode) → checkpoint | off→on | brief full outage, then 4 nodes |
| C — imaging | Step 5 (zero + flash eMMC, ~15–25 min) | on | 4 nodes |
| D — power cycle #2 | shut down running nodes → board off → jumper OFF → board on (Step 6) → checkpoint | off→on | brief full outage, then 4 nodes + target in maintenance |
| E — provision | Steps 7–10 (NVMe wipe, apply-config, soft reboot of target, verify) | on | 4 nodes → 5 nodes |

Step numbers in the table refer to the worker procedure; in CP windows each step from Step 3 onward is numbered one higher (CP Step 2 is the etcd snapshot / remove-member).

Notes:

- Step 9's `talosctl reboot --nodes ${MAINT_IP}` is a **soft reboot of the target only** — no board power cycle is needed after apply-config.
- CP windows are the fragile ones: during them etcd runs with 2 members, so both remaining CPs must come up cleanly at every power-on. Take the snapshot, watch the checkpoints, and run CP windows back-to-back.
- If some nodes fail to boot after a power-on, suspect the PSU/boot storm or module seating first — never re-image a node that merely failed to boot.
- Expected outage profile per node: two brief full outages (the power-off→boot transitions, a few minutes each); the cluster runs on 4 nodes during imaging and provisioning.

---

## Prerequisites

- [ ] Patch files present: `all-storage.yaml`, `all-miroir.yaml`, `controlplane-storage.yaml` in `talos/{desk8s,rack8s}/patches/`
- [ ] On the Mac: `brew install rpiboot`
- [ ] On the Mac: Talos base image downloaded — `metal-arm64.raw.xz` (same factory URL as the cluster README "First Boot" section and `patches/all-install-image.yaml`)
- [ ] nRPIBOOT jumper/switch accessible on the carrier board (puts the CM4 in USB device-boot mode)
- [ ] Mac on the same LAN as the nodes — `talosctl` runs over the LAN once the node boots standalone
- [ ] Node connected to the LAN — it gets a DHCP address in maintenance mode
- [ ] Cluster healthy: `kubectl get nodes` — all `Ready`
- [ ] rack8s: every node confirmed to have an NVMe disk — the disk selectors require `disk.transport == "nvme"` and provisioning fails on nodes without one
- [ ] Anything irreplaceable on the nodes is backed up — **both disks are wiped**

---

## Pre-checks (run before each node)

```bash
CLUSTER="desk8s"  # or "rack8s"

# 1. All Kubernetes nodes Ready
kubectl --context admin@${CLUSTER} get nodes

# 2. Control-plane nodes only: etcd health — all 3 members must be healthy
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes <cp-node-ips> etcd status

# 3. Target node has both disks (run against the running node, before starting)
talosctl --nodes <node-ip> get disks   # expect /dev/mmcblk0 and /dev/nvme0n1
```

**Do not proceed if any check fails.**

---

## Worker Node Procedure

> **desk8s (Super6C shared backplane):** read the "desk8s: Shared Backplane Power" section above first — the window spans two full-board power cycles (Steps 2–6), and board power must never be cut while nodes are running.

Example: `desk8s-w5` (172.16.35.9). Substitute node name, IP and patch directory.

### Step 1: Cordon and drain

```bash
CLUSTER="desk8s"
NODE="desk8s-w5"
NODE_IP="172.16.35.9"

kubectl --context admin@${CLUSTER} cordon ${NODE}
kubectl --context admin@${CLUSTER} drain ${NODE} \
  --ignore-daemonsets \
  --delete-emptydir-data \
  --timeout=120s
```

### Step 2: Shut down the target gracefully

```bash
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes ${NODE_IP} shutdown
```

Wait until the node is unreachable — the command watches the shutdown sequence, and success means the machine powered off. (desk8s: immediately followed by shutting down the remaining nodes — see the shared-backplane section, Phase B.)

**Do NOT run `kubectl delete node` before this step.** Deleting the Node object while the node still runs prevents the kubelet from completing the graceful shutdown and the shutdown sequence times out ("error running phase … context deadline exceeded"). The Node object is deleted in Step 4, after the target is powered off.

### Step 3: Expose the disks via usbboot (on the Mac)

```bash
# 1. The target is already powered off (Step 2). Assert nRPIBOOT (USB-boot jumper/switch
#    on the carrier), connect the node to the Mac via USB, then power on.
#    (desk8s: this is a board power cycle — see the shared-backplane section.)

# 2. On the Mac, boot the mass-storage gadget:
sudo rpiboot -d "$(brew --prefix rpiboot)/share/rpiboot/mass-storage-gadget64"
# (plain `sudo rpiboot` also works — it defaults to the installed gadget payload)

# 3. The eMMC appears as a USB disk; on CM4 the NVMe usually appears as a second one.
#    If macOS asks to initialize a disk, click "Ignore".
diskutil list
# Identify by size and "external, physical": eMMC = 16 or 31 GB, NVMe = 2 TB.
# Triple-check the identifier before any dd — writing to the wrong disk destroys data on the Mac.
```

### Step 4: Remove from Kubernetes

```bash
kubectl --context admin@${CLUSTER} delete node ${NODE}
```

Only now — the target is powered off / in USB boot mode and not running Talos. Deleting the Node object earlier (while the node still runs) breaks the graceful shutdown in Step 2. If the Node object was already deleted (e.g. after a failed shutdown attempt), skip this step — the node registers fresh on rejoin.

### Step 5: Zero and flash the eMMC (on the Mac)

```bash
# From `diskutil list`, note the eMMC identifier, e.g. /dev/disk4.
# The raw device node for dd is the same number with "rdisk": /dev/rdisk4.
DISK=/dev/disk4      # <-- replace with the eMMC identifier from diskutil list
RDISK=/dev/rdisk4    # <-- same number, rdisk variant

diskutil unmountDisk ${DISK} 2>/dev/null || true

# Zero the eMMC. This replaces the old maintenance-mode eMMC wipe, which is impossible
# once the node boots from the eMMC — and all-install-image.yaml has wipe: false,
# so stale partitions from the previous install must be gone before apply-config.
# ~10 min for 16 GB, ~20 min for 31 GB over the CM4's USB 2.0. Press Ctrl-T for progress.
sudo dd if=/dev/zero of=${RDISK} bs=16m

# Flash the Talos base image
xz -dc ~/Downloads/metal-arm64.raw.xz | sudo dd of=${RDISK} bs=16m

diskutil eject ${DISK}
```

**Do NOT zero the NVMe from the Mac.** At USB 2.0 speeds a full 2 TB zero takes ~18 hours. The NVMe is wiped from maintenance mode in Step 7 (fast discard). If the NVMe appeared as a USB disk on the Mac, leave it untouched.

### Step 6: Boot standalone into maintenance mode

1. Power the node off, release nRPIBOOT, disconnect the USB cable.
2. Power the node on, connected to the LAN.
3. The node boots Talos from the freshly flashed eMMC into **maintenance mode** (no machine config yet). Note the DHCP-assigned IP from the console or the UniFi controller.

```bash
MAINT_IP="192.168.1.x"  # DHCP address from this step
```

### Step 7: Wipe the NVMe from maintenance mode

```bash
talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} get disks

# Removes the old Longhorn r-longhorn partition / previous layout.
# Fast (uses discard) — unlike a USB 2.0 zero from the Mac.
talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} wipe disk /dev/nvme0n1 --wait
```

The eMMC needs no wipe here — it was zeroed and flashed from the Mac in Step 5.

### Step 8: Apply machine config

```bash
cd talos/${CLUSTER}

talosctl apply-config --nodes ${MAINT_IP} --endpoints ${MAINT_IP} --insecure \
  --file worker.yaml \
  -p @patches/all.yaml \
  -p @patches/all-install-image.yaml \
  -p @patches/all-storage.yaml \
  -p @patches/all-miroir.yaml \
  -p @patches/all-network.yaml \
  -p @patches/all-resolver.yaml \
  -p @patches/all-spegel.yaml \
  -p @patches/w5/hostname.yaml \
  -p @patches/w5/linkaliasconfig.yaml \
  -p @patches/w5/linkconfig.yaml
```

### Step 9: Reboot

```bash
talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} reboot

kubectl --context admin@${CLUSTER} get nodes -w
```

This is a **soft reboot of the target only** — no board power cycle is needed (desk8s: the board stays powered, the other nodes are unaffected).

### Step 10: Verify the storage layout

```bash
T="talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes ${NODE_IP}"

# Boot disk must still be the eMMC
$T get systemdisk

# System volumes must be on the NVMe with the expected sizes
$T get discoveredvolumes

# Partition labels — expect r-miroir plus the system volume partitions on the NVMe
$T ls /dev/disk/by-partlabel/

kubectl --context admin@${CLUSTER} get nodes ${NODE}
```

**First node only (desk8s-w5):** verify sizes and labels exactly match the overview table before migrating any other node. If `r-miroir` took the wrong amount of space (provisioning-order interaction between the fixed-size system volumes and the `grow: true` raw volume), stop here, shut the node down and repeat Steps 2–7, adjust `minSize`/`maxSize` in the patches, and retry on this node only.

---

## Control Plane Node Procedure

Example: `desk8s-c1` (172.16.35.5). Extra steps compared to workers:

### Step 1: Cordon and drain

Same as worker Step 1.

### Step 2: Snapshot etcd and remove the member BEFORE shutting down

etcd quorum requires 2/3 healthy members. Do this while the target is still running.

```bash
# Verify all 3 members healthy first
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes <cp-node-ips> etcd status

# Snapshot to the Mac (off-cluster backup), only while quorum is healthy
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes <cp-ip> etcd snapshot ./etcd-backup-$(date +%Y%m%d-%H%M%S).db

# Remove the target's member (target still up)
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes ${NODE_IP} etcd remove-member

# Verify quorum with the 2 remaining members
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes <remaining-cp-ips> etcd status
```

### Step 3: Shut down the target gracefully

Same as worker Step 2. The Node object is deleted in Step 5, after power-off — never before this shutdown.

### Step 4: Expose the disks via usbboot

Same as worker Step 3.

### Step 5: Remove from Kubernetes

Same as worker Step 4 — only now, while the target is powered off / in USB boot mode.

### Steps 6–10: Imaging, maintenance boot, NVMe wipe, apply config, reboot

Same as worker Steps 5–9, with the control-plane patch list in the apply-config step (worker Step 8):

```bash
cd talos/${CLUSTER}

talosctl apply-config --nodes ${MAINT_IP} --endpoints ${MAINT_IP} --insecure \
  --file controlplane.yaml \
  -p @patches/all.yaml \
  -p @patches/all-install-image.yaml \
  -p @patches/all-storage.yaml \
  -p @patches/all-miroir.yaml \
  -p @patches/all-network.yaml \
  -p @patches/all-resolver.yaml \
  -p @patches/all-spegel.yaml \
  -p @patches/all-tuppr.yaml \
  -p @patches/controlplane.yaml \
  -p @patches/controlplane-storage.yaml \
  -p @patches/c1/hostname.yaml \
  -p @patches/c1/linkaliasconfig.yaml \
  -p @patches/c1/linkconfig.yaml
```

### Step 11: Verify

- Node joins Kubernetes: `kubectl --context admin@${CLUSTER} get nodes -w`
- etcd member automatically rejoined — verify 3 healthy members **before** proceeding to the next CP node:
  `talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes <cp-node-ips> etcd status`
- `ETCD` volume (10 GiB) present on the NVMe in `get discoveredvolumes`
- Storage layout checks as in worker Step 10

---

## Node Reference

### desk8s

| Node | IP | Type | Patch Dir |
|------|-----|------|-----------|
| desk8s-c1 | 172.16.35.5 | control-plane | `c1/` |
| desk8s-c2 | 172.16.35.6 | control-plane | `c2/` |
| desk8s-c3 | 172.16.35.7 | control-plane | `c3/` |
| desk8s-w4 | 172.16.35.8 | worker | `w4/` |
| desk8s-w5 | 172.16.35.9 | worker | `w5/` |

### rack8s

| Node | IP | Type | Patch Dir |
|------|-----|------|-----------|
| rack8s-c01 | 172.16.30.11 | control-plane | `c01/` |
| rack8s-c02 | 172.16.30.12 | control-plane | `c02/` |
| rack8s-c03 | 172.16.30.13 | control-plane | `c03/` |
| rack8s-w04 | 172.16.30.14 | worker | `w04/` |
| rack8s-w05 | 172.16.30.15 | worker | `w05/` |
| rack8s-w06 | 172.16.30.16 | worker | `w06/` |
| rack8s-w07 | 172.16.30.17 | worker | `w07/` |
| rack8s-w08 | 172.16.30.18 | worker | `w08/` |
| rack8s-w09 | 172.16.30.19 | worker | `w09/` |

(The 10th rack8s blade runs Home Assistant OS directly and is not part of the cluster.)

---

## Recommended Migration Order

### desk8s

```
1. desk8s-w5   (worker) — validate the layout on this node first
2. desk8s-w4   (worker)
3. desk8s-c3   (control-plane)
4. desk8s-c2   (control-plane)
5. desk8s-c1   (control-plane)
```

### rack8s

```
1. rack8s-w09   (worker)
2. rack8s-w08   (worker)
3. rack8s-w07   (worker)
4. rack8s-w06   (worker)
5. rack8s-w05   (worker)
6. rack8s-w04   (worker)
7. rack8s-c03   (control-plane)
8. rack8s-c02   (control-plane)
9. rack8s-c01   (control-plane)
```

---

## Rollback

1. **Do not proceed to other nodes.** Fix the current node first.
2. Get back into maintenance mode by repeating worker Steps 2–7 (shut down the target, usbboot expose, remove from Kubernetes if not already deleted, zero + flash the eMMC from the Mac, standalone boot, wipe the NVMe). Then inspect the layout:
   ```bash
   talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} get disks
   talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} get discoveredvolumes
   talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} ls /dev/disk/by-partlabel/
   ```
3. Volume backing and sizes **cannot be changed in place** — if the partitions are wrong, wipe again (eMMC from the Mac as in Step 5, NVMe from maintenance mode as in Step 7) and reapply the config (Step 8).
4. If etcd does not rejoin on a CP node: check `talosctl ... etcd status`; the member may need `talosctl etcd add-member`.

---

## Post-Migration

- [ ] Every node: `get systemdisk` shows `/dev/mmcblk0`; `EPHEMERAL` (≤ 100 GiB), `CRI` (150 GiB) and `r-miroir` (~1.5 TiB) on the NVMe; CP nodes additionally `ETCD` (10 GiB)
- [ ] etcd apply latency improved (was 150–415 ms on eMMC; expect < 10 ms on NVMe)
- [ ] Install Miroir next — requires a factory image with the `siderolabs/drbd` extension, kernel modules `drbd` (`usermode_helper=disabled`) and `drbd_transport_tcp`, and kubelet `shutdownGracePeriod: 120s` / `shutdownGracePeriodCriticalPods: 60s` — see https://miroir.home-operations.com/requirements/
- [ ] MiroirNode pool: `lvmthin` with `device: /dev/disk/by-partlabel/r-miroir`
- [ ] Keep the eMMC in the BIOS boot order as a fallback
