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

> **Permanence warning:** Talos honors volume configuration only when a volume is first provisioned. Backing (directory vs. dedicated partition) and sizes cannot be changed afterwards without wiping and reinstalling the node. **Validate the layout on one worker (desk8s-w5) before migrating any other node.**

Longhorn has been uninstalled and Miroir is not yet installed, so there are **no storage replica rebuilds** during this migration.

**Time per node:** ~20–40 minutes. **Order:** workers first, then control-plane nodes one at a time — never two CP nodes simultaneously.

---

## Prerequisites

- [ ] Patch files present: `all-storage.yaml`, `all-miroir.yaml`, `controlplane-storage.yaml` in `talos/{desk8s,rack8s}/patches/`
- [ ] Talos USB image ready (factory image URL in `patches/all-install-image.yaml`)
- [ ] BIOS/UEFI can boot from USB first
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

# 3. Target node has both disks (run against the node, or in maintenance mode)
talosctl --nodes <node-ip> get disks   # expect /dev/mmcblk0 and /dev/nvme0n1
```

**Do not proceed if any check fails.**

---

## Worker Node Procedure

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

### Step 2: Remove from Kubernetes

```bash
kubectl --context admin@${CLUSTER} delete node ${NODE}
```

### Step 3: Boot into maintenance mode

1. Insert the Talos USB into the node
2. Power on / reboot, enter the BIOS/UEFI boot menu, select USB
3. Wait for maintenance mode to load; note the DHCP-assigned IP shown on screen

### Step 4: Wipe disks

```bash
MAINT_IP="192.168.1.x"  # DHCP address from step 3

talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} get disks

# NVMe: removes the old Longhorn r-longhorn partition / previous layout
talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} wipe disk /dev/nvme0n1 --wait

# eMMC: fresh install — the installer recreates the boot partitions
talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} wipe disk /dev/mmcblk0 --wait
```

### Step 5: Apply machine config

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

### Step 6: Reboot

```bash
# Remove the USB before the node boots
talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} reboot

kubectl --context admin@${CLUSTER} get nodes -w
```

### Step 7: Verify the storage layout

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

**First node only (desk8s-w5):** verify sizes and labels exactly match the overview table before migrating any other node. If `r-miroir` took the wrong amount of space (provisioning-order interaction between the fixed-size system volumes and the `grow: true` raw volume), stop here, wipe both disks, adjust `minSize`/`maxSize` in the patches, and retry on this node only.

---

## Control Plane Node Procedure

Example: `desk8s-c1` (172.16.35.5). Extra steps compared to workers:

### Step 1: Cordon and drain

Same as the worker procedure.

### Step 2: Remove the etcd member BEFORE wiping

etcd quorum requires 2/3 healthy members.

```bash
# Verify all 3 members healthy first
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes 172.16.35.5,172.16.35.6,172.16.35.7 etcd status

talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes ${NODE_IP} etcd remove-member

# Verify quorum with the 2 remaining members
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes 172.16.35.6,172.16.35.7 etcd status
```

### Step 3: Remove from Kubernetes

Same as the worker procedure.

### Steps 4–5: Maintenance mode, wipe disks, apply config

Same as the worker procedure, with the control-plane patch list:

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

### Step 6: Reboot and verify

- Node joins Kubernetes: `kubectl --context admin@${CLUSTER} get nodes -w`
- etcd member automatically rejoined — verify 3 healthy members **before** proceeding to the next CP node:
  `talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes <cp-node-ips> etcd status`
- `ETCD` volume (10 GiB) present on the NVMe in `get discoveredvolumes`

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
2. Boot from USB again and inspect the layout:
   ```bash
   talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} get disks
   talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} get discoveredvolumes
   talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} ls /dev/disk/by-partlabel/
   ```
3. Volume backing and sizes **cannot be changed in place** — if the partitions are wrong, wipe both disks and reapply the config.
4. If etcd does not rejoin on a CP node: check `talosctl ... etcd status`; the member may need `talosctl etcd add-member`.

---

## Post-Migration

- [ ] Every node: `get systemdisk` shows `/dev/mmcblk0`; `EPHEMERAL` (≤ 100 GiB), `CRI` (150 GiB) and `r-miroir` (~1.5 TiB) on the NVMe; CP nodes additionally `ETCD` (10 GiB)
- [ ] etcd apply latency improved (was 150–415 ms on eMMC; expect < 10 ms on NVMe)
- [ ] Install Miroir next — requires a factory image with the `siderolabs/drbd` extension, kernel modules `drbd` (`usermode_helper=disabled`) and `drbd_transport_tcp`, and kubelet `shutdownGracePeriod: 120s` / `shutdownGracePeriodCriticalPods: 60s` — see https://miroir.home-operations.com/requirements/
- [ ] MiroirNode pool: `lvmthin` with `device: /dev/disk/by-partlabel/r-miroir`
- [ ] Keep the eMMC in the BIOS boot order as a fallback
