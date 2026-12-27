# Node Migration Runbook: eMMC Boot → NVMe Boot

## Overview

This runbook migrates each node from eMMC boot to NVMe boot. After migration:
- **NVMe** becomes the boot disk with a 200 GB EPHEMERAL partition (etcd, containerd images, kubelet)
- **Remaining ~1.8 TB** on NVMe becomes the Longhorn `r-longhorn` partition
- **eMMC** is no longer used

**Time per node:** ~45-80 minutes (including Longhorn replica rebuild)
**Order:** Workers first, then control plane nodes one at a time. Never two CP nodes simultaneously.

---

## Prerequisites

- [ ] Talos patch files committed (see `talos/{desk8s,rack8s}/patches/`)
- [ ] Talos USB/ISO image ready: `factory.talos.dev/image/f8a903f101ce10f686476024898734bb6b36353cc4d41f348514db9004ec0a9d/v1.14.8/metal-arm64.raw.xz`
- [ ] BIOS/UEFI boot order can be changed to boot from USB first, then NVMe
- [ ] Cluster is healthy: `kubectl get nodes` — all `Ready`
- [ ] Longhorn volumes all healthy (see Pre-checks below)

---

## Pre-checks (run before each node)

```bash
# Set cluster context (desk8s or rack8s)
CLUSTER="desk8s"  # or "rack8s"

# 1. All Kubernetes nodes Ready
kubectl --context admin@${CLUSTER} get nodes

# 2. All Longhorn volumes healthy — output must be EMPTY
kubectl --context admin@${CLUSTER} -n longhorn-system get volumes.longhorn.io -o json | \
  jq -r '.items[] | select(.status.robustness != "healthy") | .metadata.name'

# 3. All Longhorn nodes Ready — output must be EMPTY
kubectl --context admin@${CLUSTER} -n longhorn-system get nodes.longhorn.io -o json | \
  jq -r '.items[] | select(.status.conditions[] | select(.type == "Ready" and .status != "True")) | .metadata.name'

# 4. For control plane nodes: etcd health
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes <cp-node-ip> etcd status
```

**Do not proceed if any check fails.**

---

## Worker Node Procedure

Use `desk8s-w5` (172.16.35.9) as the example. Substitute node name and IP for others.

### Step 1: Cordon and drain

```bash
CLUSTER="desk8s"
NODE="desk8s-w5"
NODE_IP="172.16.35.9"

# Cordon — stops new pods from scheduling
kubectl --context admin@${CLUSTER} cordon ${NODE}

# Drain — evict all pods (DaemonSet pods are ignored automatically)
kubectl --context admin@${CLUSTER} drain ${NODE} \
  --ignore-daemonsets \
  --delete-emptydir-data \
  --timeout=120s
```

### Step 2: Remove from Kubernetes

```bash
kubectl --context admin@${CLUSTER} delete node ${NODE}
```

### Step 3: Remove from Longhorn

This ensures Longhorn creates a fresh node object when the node rejoins, rather than trying to reuse the old disk configuration.

```bash
kubectl --context admin@${CLUSTER} -n longhorn-system delete node.longhorn.io ${NODE}
```

### Step 4: Boot into maintenance mode

1. Insert Talos USB into the node
2. Power on / reboot the node
3. Enter BIOS/UEFI boot menu (usually F12, F10, or DEL during POST)
4. Select USB as boot device
5. Wait for Talos maintenance mode to load (console shows `talosctl` instructions)
6. Note the DHCP-assigned IP address shown on screen (or check UniFi controller)

### Step 5: Wipe disks

```bash
# Replace MAINT_IP with the maintenance mode IP from step 4
MAINT_IP="192.168.1.x"  # DHCP address in maintenance mode

# List disks to confirm device names
talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} get disks

# Wipe NVMe (destroys old Longhorn partition)
talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} wipe disk /dev/nvme0n1 --wait

# Wipe eMMC (removes old Talos installation)
talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} wipe disk /dev/mmcblk0 --wait
```

### Step 6: Apply new machine config

```bash
cd talos/${CLUSTER}

talosctl apply-config --nodes ${MAINT_IP} --endpoints ${MAINT_IP} --insecure \
  --file worker.yaml \
  -p @patches/all.yaml \
  -p @patches/all-install-image.yaml \
  -p @patches/all-ephemeral-size.yaml \
  -p @patches/all-network.yaml \
  -p @patches/all-resolver.yaml \
  -p @patches/all-longhorn.yaml \
  -p @patches/all-spegel.yaml \
  -p @patches/w5/hostname.yaml \
  -p @patches/w5/linkaliasconfig.yaml \
  -p @patches/w5/linkconfig.yaml
```

**Note:** Replace `w5` with the correct node directory (`w4`, `c01`, etc.) and adjust the patch list for control plane nodes (see below).

### Step 7: Reboot and verify boot from NVMe

```bash
# Reboot the node — remove USB before it boots
talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} reboot

# Wait for node to come back (uses static IP from config)
# Watch for it to join Kubernetes:
kubectl --context admin@${CLUSTER} get nodes -w
```

### Step 8: Verify node health

```bash
# Node should show Ready
kubectl --context admin@${CLUSTER} get nodes ${NODE}

# Verify boot disk is NVMe
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes ${NODE_IP} get systemdisk

# Verify EPHEMERAL is ~200GB on NVMe
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes ${NODE_IP} get discoveredvolumes | grep -E 'EPHEMERAL|nvme'

# Verify Longhorn node recreated with new disk
kubectl --context admin@${CLUSTER} -n longhorn-system get node.longhorn.io ${NODE} -o yaml | grep -A5 diskStatus
```

### Step 9: Wait for Longhorn replica rebuild

```bash
# Watch replicas being rebuilt on this node
kubectl --context admin@${CLUSTER} -n longhorn-system get replicas.longhorn.io -w

# Verify all volumes return to healthy — output must be EMPTY
kubectl --context admin@${CLUSTER} -n longhorn-system get volumes.longhorn.io -o json | \
  jq -r '.items[] | select(.status.robustness != "healthy") | .metadata.name'
```

**Do not proceed to the next node until all volumes are healthy.**

---

## Control Plane Node Procedure

Use `desk8s-c1` (172.16.35.5) as the example. **Extra steps compared to workers:**

### Step 1: Cordon and drain

```bash
CLUSTER="desk8s"
NODE="desk8s-c1"
NODE_IP="172.16.35.5"

kubectl --context admin@${CLUSTER} cordon ${NODE}
kubectl --context admin@${CLUSTER} drain ${NODE} \
  --ignore-daemonsets \
  --delete-emptydir-data \
  --timeout=120s
```

### Step 2: Remove etcd member

**Critical:** Remove the etcd member BEFORE wiping the node. etcd quorum requires 2/3 members healthy.

```bash
# Verify etcd health first — all 3 members must be healthy
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes 172.16.35.5,172.16.35.6,172.16.35.7 etcd status

# Remove this node's etcd member
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes ${NODE_IP} etcd remove-member

# Verify etcd still has quorum (2 members remaining)
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes 172.16.35.6,172.16.35.7 etcd status
```

### Step 3: Remove from Kubernetes and Longhorn

```bash
kubectl --context admin@${CLUSTER} delete node ${NODE}
kubectl --context admin@${CLUSTER} -n longhorn-system delete node.longhorn.io ${NODE}
```

### Step 4-5: Boot maintenance mode and wipe disks

Same as worker procedure (steps 4-5 above).

### Step 6: Apply new machine config (control plane)

```bash
cd talos/${CLUSTER}

talosctl apply-config --nodes ${MAINT_IP} --endpoints ${MAINT_IP} --insecure \
  --file controlplane.yaml \
  -p @patches/all.yaml \
  -p @patches/all-install-image.yaml \
  -p @patches/all-ephemeral-size.yaml \
  -p @patches/all-network.yaml \
  -p @patches/all-resolver.yaml \
  -p @patches/all-longhorn.yaml \
  -p @patches/all-spegel.yaml \
  -p @patches/all-tuppr.yaml \
  -p @patches/controlplane.yaml \
  -p @patches/c1/hostname.yaml \
  -p @patches/c1/linkaliasconfig.yaml \
  -p @patches/c1/linkconfig.yaml
```

**Note:** Control plane nodes include additional patches: `all-tuppr.yaml`, `controlplane.yaml`, and use the `c1`/`c2`/`c3` node directories.

### Step 7: Reboot and verify

```bash
talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} reboot

# Watch for node to join
kubectl --context admin@${CLUSTER} get nodes -w

# Verify etcd member automatically rejoined (3 members again)
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes 172.16.35.5,172.16.35.6,172.16.35.7 etcd status
```

### Step 8-9: Verify health and Longhorn rebuild

Same as worker procedure (steps 8-9 above). Additionally verify etcd has 3 healthy members before proceeding to the next CP node.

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

---

## Recommended Migration Order

### desk8s (5 nodes)

```
1. desk8s-w5   (worker)
2. desk8s-w4   (worker)
3. desk8s-c3   (control-plane)
4. desk8s-c2   (control-plane)
5. desk8s-c1   (control-plane)
```

### rack8s (9 nodes)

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

If a node fails to rejoin or Longhorn replicas don't rebuild:

1. **Do not proceed to other nodes.** Fix the current node first.
2. Boot from USB again, verify disk partition layout:
   ```bash
   talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} get disks
   talosctl --nodes ${MAINT_IP} --endpoints ${MAINT_IP} get discoveredvolumes
   ```
3. If partitions are wrong, wipe and reapply config.
4. If the node joins but Longhorn doesn't recognize the disk, check:
   ```bash
   kubectl --context admin@${CLUSTER} -n longhorn-system get node.longhorn.io ${NODE} -o yaml
   ```
   The `diskStatus` should show the `r-longhorn` partition. If missing, delete the Longhorn node object and let it recreate.
5. If etcd doesn't rejoin on a CP node, check:
   ```bash
   talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes ${NODE_IP} etcd status
   ```
   The member should appear automatically. If not, the node may need `talosctl etcd add-member`.

---

## Post-Migration Cleanup

After all nodes are migrated:

- [ ] Verify all nodes boot from NVMe: `talosctl get systemdisk` on each node
- [ ] Verify EPHEMERAL is ~200 GB on all nodes
- [ ] Verify Longhorn disks are ~1.8 TB on all nodes
- [ ] Verify etcd performance improved (apply latency should drop from 150-415ms to <10ms)
- [ ] Remove eMMC from BIOS boot order (optional)
- [ ] Physically remove or repurpose eMMC modules (optional)
