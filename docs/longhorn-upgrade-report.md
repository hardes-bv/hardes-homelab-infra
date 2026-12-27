# Longhorn 1.13.0 → 1.13.1 Upgrade Incident Report

**Cluster:** desk8s
**Date:** 2026-12-21
**PR:** [#182](https://github.com/hardes-bv/hardes-homelab-infra/pull/182) — chart 1.13.0 → 1.13.1
**Symptoms:** `DiskPressure` on 4/5 nodes, control plane instability, etcd timeouts, Flux controllers crash-looping

---

## Hardware Layout

| Node | eMMC | EPHEMERAL | Longhorn NVMe | Role |
|------|------|-----------|---------------|------|
| desk8s-c1 | **16 GB** | **14 GB** | 2 TB Samsung 970 EVO+ | control-plane |
| desk8s-c2 | **16 GB** | **14 GB** | 2 TB Samsung 970 EVO+ | control-plane |
| desk8s-c3 | 31 GB | 30 GB | 2 TB Samsung 970 EVO+ | control-plane |
| desk8s-w4 | 31 GB | 30 GB | 2 TB Samsung 970 EVO+ | worker |
| desk8s-w5 | 31 GB | 30 GB | 2 TB Samsung 970 EVO+ | worker |

All nodes: 4 CPU, 8 GB RAM, Talos v1.14.8, Kubernetes v1.37.3, ARM64

Longhorn **v2 data engine** (SPDK) on dedicated NVMe partition `/dev/disk/by-partlabel/r-longhorn`
Hugepages: 1024 × 2Mi = 2 Gi per node
Boot disk: eMMC (`/dev/mmcblk0`) — EPHEMERAL partition mounted at `/var` (XFS)

---

## Incident Timeline (UTC, 2026-12-21)

| Time | Event |
|------|-------|
| 07:59:25 | PR #182 merged → Flux applies HelmRelease change |
| 08:02:13 | First new image pull on c1: `longhorn-manager:v1.13.1` (121 MB) |
| 08:04:00 | `longhorn-share-manager:v1.13.1` pulled (118 MB) |
| 08:07:37 | `csi-node-driver-registrar:v2.18.1` pulled (15 MB) |
| 08:08:15 | **etcd timeouts begin**: `leader changed`, `request timed out` |
| 08:08:47 | `longhorn-engine:v1.13.1` pulled (168 MB) |
| 08:08:49 | Helm upgrade action starts (timeout 5m) |
| 08:09:11 | **DiskPressure on c1** — kubelet denies pod admissions (`csi-snapshotter`, `csi-attacher`) |
| 08:10:43 | Helm marks upgrade complete |
| 08:12:03 | API server unresponsive → helm-controller loses leader lease, **crashes** |
| 08:12:10 | `longhorn-instance-manager:v1.13.1` pulled (**416 MB** — largest image) |
| 08:11–08:15 | DiskPressure clears on all nodes (image GC catches up) |
| 08:13:32 | source-controller unreachable (`connection refused`) |
| 08:33–08:39 | etcd timeouts persist → kustomize-controller **crashes** (leader election lost) |
| 08:37:38 | Longhorn disks Ready again — cluster stabilizes |

---

## Image Pulls During Upgrade (node c1)

| Image | Size | Pulled at |
|-------|------|-----------|
| `longhorn-manager:v1.13.1` | 121 MB | 08:02:13 |
| `longhorn-share-manager:v1.13.1` | 118 MB | 08:04:00 |
| `csi-node-driver-registrar:v2.18.1` | 15 MB | 08:07:37 |
| `livenessprobe:v2.20.1` | 15 MB | 08:08:45 |
| `longhorn-engine:v1.13.1` | 168 MB | 08:08:47 |
| `longhorn-instance-manager:v1.13.1` | **416 MB** | 08:12:10 |
| various CSI sidecars | ~200 MB | 08:12–08:39 |
| **Total new images** | **~1.5 GB** | |

Old v1.13.0 images remain on disk until image GC runs → **peak disk usage = old + new simultaneously**.

---

## Root Causes

### 1. DaemonSet `maxUnavailable: 100%` — thundering herd

The `longhorn-manager` and `engine-image` DaemonSets are configured with `maxUnavailable: 100%`, meaning **all pods on all 5 nodes restart simultaneously** during an upgrade. Each node pulls ~1.5 GB of new images at the same time.

Current DaemonSet update strategies:

| DaemonSet | maxUnavailable | maxSurge |
|-----------|---------------|----------|
| `longhorn-manager` | **100%** | 0 |
| `engine-image` | **100%** | 0 |
| `longhorn-csi-plugin` | 1 | 0 |

### 2. Small eMMC on c1/c2 — disk fills up

- c1/c2 have **16 GB eMMC** with only **14 GB EPHEMERAL** partition
- c3/w4/w5 have **31 GB eMMC** with **30 GB EPHEMERAL**
- containerd already used ~7.5 GB on c1 before the upgrade
- Adding ~1.5 GB of new images (while old images still present) crossed the kubelet's **85% image GC threshold** → `DiskPressure`
- kubelet eviction thresholds: `imagefs.available: 15%`, `nodefs.available: 10%`, `imageGCHighThresholdPercent: 85`, `imageGCLowThresholdPercent: 80`

### 3. etcd on the same eMMC — control plane cascade

- etcd data lives on the EPHEMERAL partition (same eMMC as container images)
- Image pull I/O contention + space pressure caused etcd fsync delays
- Result: `etcdserver: leader changed` → `etcdserver: request timed out` → API server unavailability
- Flux controllers (helm-controller, kustomize-controller) lost leader elections and crashed
- **Even at idle**, etcd apply requests take 150–415 ms (expected <100 ms) — eMMC is chronically too slow for etcd

### 4. No image pre-pulling

Spegel is deployed as a distributed registry, but new images are not cached until the first node pulls from upstream. All nodes pull independently and simultaneously from the internet.

### Why c3 was spared

- **30 GB EPHEMERAL** (2× the disk of c1/c2)
- Already had **50 images cached** (vs 28 on c1/c2) — more headroom before hitting GC thresholds

---

## Additional Findings

### Longhorn settings of note

| Setting | Value | Issue |
|---------|-------|-------|
| `allow-instance-manager-automatic-upgrade` | `{"v2":"false"}` | v2 IM should not auto-upgrade, but Helm chart still replaces IM pods |
| `concurrent-automatic-engine-upgrade-per-node-limit` | `"0"` | Automatic engine upgrades disabled |
| `guaranteed-instance-manager-cpu` | `{"v1":"12","v2":"12"}` | **Nodes only have 4 CPUs** — misconfigured |
| `storage-minimal-available-percentage` | `"25"` | Default |
| `storage-over-provisioning-percentage` | `"100"` | Default |
| `default-instance-manager-image` | `longhorn-instance-manager:v1.13.1` | |

### SPDK / v2 data engine observations

- Instance-manager starts SPDK v26.05 with DPDK 26.03.0
- `EAL: No supported IOMMU extensions found!` → **VFIO could not be initialized**, falls back to `aio` driver
- SPDK configured with 2 CPU cores (`-l 0-1`), 2048 MB hugepages (`--mem-size 2048`)
- Kernel modules loaded: `nvme_tcp`, `vfio_pci`, `uio_pci_generic`, `ublk_drv`

### NVMe SMART data (c1)

- Model: Samsung SSD 970 EVO Plus 2TB
- Temperature: 62°C (warm but not critical)
- Unsafe Shutdowns: **78** (out of 82 power cycles) — notably high
- Media Errors: 0
- Health Status: PASSED

---

## Recommendations

### Priority 1 — Prevent recurrence on next upgrade

| # | Fix | Implementation | Status |
|---|-----|----------------|--------|
| 1 | **Patch DaemonSet update strategy** to `maxUnavailable: 1` | Added to `helmrelease.yaml` values: `longhornManager.updateStrategy.rollingUpdate.maxUnavailable: 1` | Done |
| 2 | **Pre-pull images before upgrade** | Create a pre-upgrade Job or Spegel warm-up that pulls new images on all nodes *before* Flux triggers the Helm upgrade | Pending |
| 3 | **Lower kubelet image GC thresholds** | Talos `KubeletConfig` patch: `imageGCHighThresholdPercent: 70`, `imageGCLowThresholdPercent: 60` — more headroom on small disks | Pending |

### Priority 2 — Address chronic etcd slowness

| # | Fix | Implementation | Status |
|---|-----|----------------|--------|
| 4 | **Move etcd off eMMC** | Boot from NVMe — EPHEMERAL (which contains etcd) moves to NVMe automatically. See `docs/nvme-boot-migration-runbook.md` | Patches written |
| 5 | **Upgrade eMMC on c1/c2** | Replace 16 GB eMMC with 31+ GB to match c3/w4/w5, or boot from NVMe entirely | Superseded by #4 |

### Priority 3 — Configuration hygiene

| # | Fix | Implementation | Status |
|---|-----|----------------|--------|
| 6 | **Fix `guaranteed-instance-manager-cpu`** | Set to `{"v1":"2","v2":"2"}` to match actual 4-CPU nodes (currently set to 12) | Pending |
| 7 | **Set `storageReserved` explicitly** | Currently ~600 GB reserved on 2 TB NVMe; make this explicit in Longhorn node config rather than relying on defaults | Pending |
| 8 | **Investigate NVMe unsafe shutdowns** | 78 unsafe shutdowns out of 82 power cycles is unusually high — check power stability or Talos shutdown handling | Pending |

---

## References

- PR #182: https://github.com/hardes-bv/hardes-homelab-infra/pull/182
- Longhorn Talos support: https://longhorn.io/docs/1.12.1/advanced-resources/os-distro-specific/talos-linux-support/
- Talos CSI guide: https://docs.siderolabs.com/kubernetes-guides/csi/longhorn
- Longhorn v2 data engine: https://longhorn.io/docs/1.13.0/advanced-resources/data-integrity/v2-data-engine/
- NVMe migration runbook: `docs/nvme-boot-migration-runbook.md`
