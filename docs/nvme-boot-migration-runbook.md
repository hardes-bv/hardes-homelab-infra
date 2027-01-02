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

These replace the `all-ephemeral-size.yaml` / `all-longhorn.yaml` patches referenced by earlier versions of this runbook, which were never created.

> **Permanence warning:** Talos honors volume configuration only when a volume is first provisioned. Backing (directory vs. dedicated partition) and sizes cannot be changed afterwards without wiping and reinstalling the node. **Validate the layout on one worker per cluster (desk8s-w5, then a rack8s TPM-blade worker) before migrating any other node.**

**Maintenance mode via usbboot:** neither cluster can boot from a USB stick in the firmware boot menu. Instead, each CM4 is put into USB device-boot mode and attached to the Mac, where `rpiboot` ([raspberrypi/usbboot](https://github.com/raspberrypi/usbboot)) exposes the eMMC as a USB mass-storage disk. The eMMC is zeroed and flashed with the Talos base image **from the Mac**; after a standalone reboot the node boots Talos from the eMMC into maintenance mode, where the remaining steps (NVMe wipe, `apply-config`) run **over the LAN**. While attached via usbboot the CM4 runs no OS, so no `talosctl`/`kubectl` command works against it until the standalone reboot. The flashing mechanics differ per cluster and are described in each cluster section below.

Longhorn has been uninstalled and Miroir is not yet installed, so there are **no storage replica rebuilds** during this migration.

**Time per node:** ~30–60 minutes, including ~15–25 minutes of eMMC imaging over USB 2.0. The two clusters differ fundamentally in power and flashing mechanics — **desk8s** (Super6C) shares backplane power, so every window causes full-cluster power cycles; **rack8s** (ComputeBlade) powers blades individually, but flashing requires the single DEV blade, whose own worker node is parked for the whole migration. See the cluster sections below.

---

## desk8s — Super6C shared backplane

The 5 desk8s nodes share the Super6C backplane power, and the nRPIBOOT jumpers (J2) / micro-USB cabling can only be changed with the board powered off. **Every node reprovision therefore causes full-cluster power cycles.**

**Strategy — jumpers on ALL slots during imaging:** to prevent the other four nodes from booting mid-window (which would force a second graceful cluster shutdown and boot storm), J2 jumpers are fitted on **all five slots** for the imaging phase. No node can boot until the jumpers are removed, so the cluster stays down during eMMC imaging instead of running on 4 nodes. In exchange there is only **one** graceful cluster shutdown per window (at the start) and no mid-window boot/shutdown cycle. Each window still needs **two board power cycles**: one with all jumpers fitted (imaging — nothing boots), one with all jumpers removed (the target boots into maintenance mode, the other four rejoin, and provisioning happens over LAN while the cluster runs on 4 nodes).

Trade-off: the cluster is fully down during imaging (~15–25 min) rather than degraded-but-up; total planned outage per window is ~20–30 min.

Flashing mechanics (per DeskPi wiki): fit the `nRPIBOOT` jumper on `J2`, connect the Mac to the slot's micro-USB slave port, power the board on, run `rpiboot` — the eMMC appears as a USB disk. With jumpers on all slots, only the cabled slot is attached to the Mac; the others wait in USB boot mode. The slot's own NVMe (M.2 slot per node) is usually exposed as a second USB disk.

### Pre-checks (before each node)

```bash
CLUSTER="desk8s"

# 1. Expected nodes Ready: 5 between windows; 0 during imaging (all jumpers fitted);
#    4 during provisioning (target in maintenance mode)
kubectl --context admin@${CLUSTER} get nodes

# 2. etcd health — all 3 members healthy (CP windows: 2 remaining after remove-member)
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes <cp-node-ips> etcd status

# 3. Target node has both disks (run against the running node, before starting)
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes <node-ip> get disks   # expect /dev/mmcblk0 and /dev/nvme0n1
```

**Do not proceed if any check fails.**

### Safety rules (shared power)

1. **Never cut board power while any node is running.** Gracefully shut down every running node first and wait until they are unreachable:
   ```bash
   talosctl --talosconfig talos/desk8s/talosconfig --nodes <ip> shutdown
   ```
   Unclean power cuts corrupt XFS filesystems and etcd WAL files — the desk8s NVMe already shows 78 unsafe shutdowns; do not add to that counter. During imaging the target runs the usbboot gadget Linux — only power the board off after `dd` completes and the disk is ejected (Step 8).
2. **Shut down the target BEFORE `kubectl delete node`.** Deleting the Node object while the node still runs prevents the kubelet from completing the graceful shutdown (status updates and pod termination fail against deleted API objects) and the shutdown sequence times out. Correct order: cordon/drain → `talosctl shutdown` target → `kubectl delete node` (API still up via the remaining CPs) → shut down the remaining nodes → board off.
3. **Take an etcd snapshot before every control-plane window**, stored off-cluster (on the Mac), only while quorum is healthy:
   ```bash
   talosctl --talosconfig talos/desk8s/talosconfig --nodes <cp-ip> etcd snapshot ./etcd-backup-$(date +%Y%m%d-%H%M%S).db
   ```
4. **One node out at a time.** For CP nodes: `etcd remove-member` first, and never start the next CP window until `etcd status` shows 3 healthy members again.
5. **Checkpoint after the board power-on that boots the nodes** (worker Step 8) before doing anything else:
   ```bash
   kubectl --context admin@desk8s get nodes                                              # 4 Ready (target in maintenance)
   talosctl --talosconfig talos/desk8s/talosconfig --nodes <cp-ips> etcd status          # quorum intact
   ```
   During the all-jumpered imaging phase no node runs — confirm no node responds before imaging, and never power-cycle the board mid-imaging.
6. **Drain the target first.** During the window the cluster is fully down while imaging and runs on 4 nodes during provisioning — confirm the remaining 4 nodes (4× 8 GB RAM) can carry the workloads.

### Worker node procedure

Example: `desk8s-w5` (172.16.35.9). Substitute node name, IP and patch directory. Jumpers are fitted on **all five slots** for the imaging phase (see the section intro) — no node boots until they are removed.

#### Step 1: Cordon and drain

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

#### Step 2: Shut down the target gracefully

```bash
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes ${NODE_IP} shutdown
```

Wait until the node is unreachable — the command watches the shutdown sequence, and success means the machine powered off. The API is still up via the remaining nodes.

**Do NOT run `kubectl delete node` before this step.** Deleting the Node object while the node still runs prevents the kubelet from completing the graceful shutdown and the shutdown sequence times out ("error running phase … context deadline exceeded"). The delete happens in Step 3, while the API is still up.

#### Step 3: Remove the target from Kubernetes

```bash
kubectl --context admin@${CLUSTER} delete node ${NODE}
```

The target is powered off and the API is still up via the remaining CPs — both ordering constraints are satisfied. If the Node object was already deleted (e.g. after a failed shutdown attempt), skip this step — the node registers fresh on rejoin.

#### Step 4: Shut down the remaining four nodes (the only cluster shutdown of the window)

For the w5 window these are c1, c2, c3, w4 — substitute accordingly:

```bash
for ip in 172.16.35.5 172.16.35.6 172.16.35.7 172.16.35.8; do
  talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes ${ip} shutdown
done
```

Wait until all four are unreachable. The cluster is now fully down (planned outage begins) and stays down through imaging — with jumpers on all slots, no node can boot mid-window.

#### Step 5: Board off → fit jumpers on ALL slots → board on

1. Board power off. Fit the `nRPIBOOT` (J2) jumper on **all five slots**. Connect the Mac to the **target slot's** micro-USB slave port.
2. Board power on. **No node boots** — all five wait in USB boot mode; only the cabled target slot is attached to the Mac. Confirm no node responds (ping / talosctl) before imaging.

#### Step 6: Expose the disks via usbboot (on the Mac)

```bash
sudo rpiboot -d "$(brew --prefix rpiboot)/share/rpiboot/mass-storage-gadget64"
# (plain `sudo rpiboot` also works — it defaults to the installed gadget payload)

diskutil list
# Identify by size and "external, physical": eMMC = 16 or 31 GB, NVMe = 2 TB.
# The 2 TB disk is the target slot's own NVMe — do NOT write to it from the Mac
# (USB 2.0 would take ~18 h to zero; it is wiped in Step 9 from maintenance mode).
# If macOS asks to initialize a disk, click "Ignore".
# Triple-check the identifier before any dd — writing to the wrong disk destroys data on the Mac.
```

#### Step 7: Zero and flash the target eMMC (on the Mac)

```bash
# From `diskutil list`, note the eMMC identifier, e.g. /dev/disk4.
# The raw device node for dd is the same number with "rdisk": /dev/rdisk4.
DISK=/dev/disk4      # <-- replace with the eMMC identifier from diskutil list
RDISK=/dev/rdisk4    # <-- same number, rdisk variant

diskutil unmountDisk ${DISK} 2>/dev/null || true

# Zero the eMMC. This replaces a maintenance-mode eMMC wipe, which is impossible
# once the node boots from the eMMC — and all-install-image.yaml has wipe: false,
# so stale partitions from the previous install must be gone before apply-config.
# ~10 min for 16 GB, ~20 min for 31 GB over USB 2.0. Press Ctrl-T for progress.
sudo dd if=/dev/zero of=${RDISK} bs=16m

# Flash the Talos base image
xz -dc ~/Downloads/metal-arm64.raw.xz | sudo dd of=${RDISK} bs=16m

diskutil eject ${DISK}
```

No nodes are running during imaging (all jumpers fitted) — there is nothing to shut down afterwards. Only power the board off after `dd` completes and the disk is ejected.

#### Step 8: Board off → remove ALL jumpers → board on (power cycle #2)

1. Board power off — nothing is running (all nodes are in USB boot mode). Remove the J2 jumpers from **all five slots** and disconnect the USB cable.
2. Board power on. The target boots the freshly flashed eMMC into **maintenance mode** (note the DHCP-assigned IP from the console or UniFi controller); the other four boot their old installs and rejoin.
3. **Checkpoint:** `kubectl --context admin@desk8s get nodes` (4 Ready) + `etcd status` (healthy; CP windows: quorum of the 2 remaining members).

```bash
MAINT_IP="192.168.1.x"  # DHCP address of the target in maintenance mode
```

#### Step 9: Wipe the target NVMe from maintenance mode

```bash
talosctl get disks --nodes ${MAINT_IP} --endpoints ${MAINT_IP} --insecure

# Removes the old Longhorn r-longhorn partition / previous layout.
# Fast (uses discard) — unlike a USB 2.0 zero from the Mac.
# Bare device name (as shown by `get disks`); the maintenance API requires --insecure.
talosctl wipe disk nvme0n1 --nodes ${MAINT_IP} --endpoints ${MAINT_IP} --insecure
```

The eMMC needs no wipe here — it was zeroed and flashed from the Mac in Step 7.

#### Step 10: Apply machine config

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

#### Step 11: Verify the apply, then wait for the install-driven reboot

The apply prints `Applied configuration without a reboot` — that is expected and not a problem: the default apply mode `auto` never reboots the node by itself, it applies the config live. Two things happen next, both worth checking:

1. **The network config takes effect immediately.** New-style `LinkAliasConfig`/`LinkConfig` documents disable the default DHCP operators, so the node drops `${MAINT_IP}` and should answer on its **static IP** `${NODE_IP}` within seconds — before any reboot. Verify with `ping ${NODE_IP}`. If the node is dark on **both** IPs, the link config did not match the hardware: the MAC in the node's `linkaliasconfig.yaml` patch does not match the actual NIC (compare it with the MAC that held the `${MAINT_IP}` lease in the UniFi controller). Fix the patch and re-apply — no reboot will ever come.
2. **The install requests the reboot itself, but only on success.** The reboot is triggered by the install controller after a *successful* install — with `installer.image` set in `all-install-image.yaml` and `rebootAfterInstall` unset, a completed install reboots the node — not by the apply mode. If the node went dark in step 1, the installer cannot pull its image, the install fails, and the node never reboots. (`talosctl reboot` has no `--insecure` flag, so it cannot reach a maintenance-mode node anyway.)

Once the node returns on its **static IP** `${NODE_IP}` (from the LinkConfig patches), watch it join:

```bash
kubectl --context admin@${CLUSTER} get nodes -w
```

No board power cycle is involved — the board stays powered and the other four nodes are unaffected.

#### Step 12: Verify the storage layout and cluster health

```bash
T="talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes ${NODE_IP}"

# Boot disk must still be the eMMC
$T get systemdisk

# System volumes must be on the NVMe with the expected sizes
$T get discoveredvolumes

# Partition labels — expect r-miroir plus the system volume partitions on the NVMe
$T ls /dev/disk/by-partlabel/

# Cluster re-formed: all 5 nodes back, etcd healthy
kubectl --context admin@${CLUSTER} get nodes
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes <cp-node-ips> etcd status
```

**First node only (desk8s-w5):** verify sizes and labels exactly match the overview table before migrating any other node. If `r-miroir` took the wrong amount of space (provisioning-order interaction between the fixed-size system volumes and the `grow: true` raw volume), stop here, shut the node down and repeat Steps 2–9, adjust `minSize`/`maxSize` in the patches, and retry on this node only.

### Control plane node procedure

Example: `desk8s-c1` (172.16.35.5). Same window structure as the worker procedure, with etcd handling added. During CP windows etcd runs with 2 members after `remove-member`, and with jumpers on all slots **no CP runs during imaging** — the API is down for the whole imaging phase. Both remaining CPs must come up cleanly at the Step 8 power-on (checkpoint), after which the target CP is provisioned and rejoins. Take the snapshot, watch the checkpoint, and run CP windows back-to-back.

#### Step 1: Cordon and drain

Same as worker Step 1.

#### Step 2: Snapshot etcd and remove the member (target still running)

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

#### Steps 3–13: Follow worker Steps 2–12

With two changes:

1. **Step 11 (apply config, = worker Step 10)** uses the control-plane patch list:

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

2. **Step 13 (verify, = worker Step 12)** additionally requires:
   - etcd member automatically rejoined — verify **3 healthy members before starting the next CP window**:
     `talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes <cp-node-ips> etcd status`
   - `ETCD` volume (10 GiB) present on the NVMe in `get discoveredvolumes`

---

## rack8s — ComputeBlade (individual blade power, DEV blade flashing station)

rack8s blades are powered individually (per-blade PoE), so power-cycling one node does not affect the others. However, flashing has a hard constraint: per the [official ComputeBlade docs](https://docs.computeblade.com/blade/getting-started/image), **eMMC can only be imaged on the DEV blade** — it alone has the USB Type-C port, USB switch and `nRPIBOOT` button. TPM blades have no external USB for flashing.

Therefore every flashing session works like this: the target CM4 module is **physically moved from its TPM blade into the DEV blade**, flashed there via the DEV blade's USB-C port, then moved back. One rack8s worker (`rack8s-wXX` — substitute its actual name throughout; `rack8s-wYY` below denotes any TPM-blade target worker) sits on the DEV blade; **it is shut down and its CM4 parked aside for the whole migration**, so the DEV blade is available as the flashing station for all other nodes. Consequences:

- The cluster runs on **8 nodes for the entire rack8s migration** (7 during each target window). Confirm capacity before starting.
- The DEV-blade worker is migrated **last** (its own window below) — until then the DEV blade must stay free as the flashing station.
- The DEV blade's own NVMe SSD stays in its M.2 slot the whole time. When a target CM4 is inserted into the DEV blade, the usbboot gadget can expose **that** NVMe via USB — it holds the parked DEV worker's data. **Never write to any 2 TB disk that appears via USB on rack8s.** The target's own NVMe stays in its TPM blade, is not exposed via USB, and is wiped later from maintenance mode.

Flashing mechanics on the DEV blade (per ComputeBlade docs): set the USB switch to the **USB Type-C** position, start `rpiboot` on the Mac, then **hold the `nRPIBOOT` button** while connecting the USB-C cable — the device reconnects several times and finally appears as a USB disk. After imaging: unplug USB-C, set the switch back to **USB-A**, and power on.

**CM4 handling safety (learned the hard way):** the CM4 board-to-board connectors (Hirose DF40, 0.4 mm pitch) are easily damaged by misaligned or powered insertion — burnt/displaced pins interrupt the PCIe high-speed lanes, which presents as `brcm-pcie: link down` / missing `nvme0n1` while eMMC, power and network keep working (eMMC is on-module). Rules for every CM4 move in this runbook:
1. **Blade powered off** before inserting or removing a CM4 — never mate the connectors under power.
2. Align the module squarely and press evenly until both connectors click; **never force or insert at an angle**.
3. **Inspect the blade's mating connector** (bent pins, debris, burnt plastic) under magnification before inserting a module — a damaged blade connector destroys the next CM4 too.
4. If a node boots but its NVMe is missing after a CM4 move, suspect connector damage first: compare dmesg against a healthy node (`link up, 5.0 GT/s` + endpoint vs `link down`) before assuming a seating issue.

### Preparation — park the DEV-blade worker (once, at migration start)

1. Identify the DEV-blade worker node (substitute its name for `rack8s-wXX` everywhere below) and confirm all 9 nodes are Ready and etcd is healthy.
2. Cordon and drain it:
   ```bash
   CLUSTER="rack8s"
   DEV_NODE="rack8s-wXX"   # <-- the worker on the DEV blade
   DEV_IP="172.16.30.x"    # <-- its IP

   kubectl --context admin@${CLUSTER} cordon ${DEV_NODE}
   kubectl --context admin@${CLUSTER} drain ${DEV_NODE} \
     --ignore-daemonsets --delete-emptydir-data --timeout=120s
   ```
3. Shut it down gracefully and wait until unreachable:
   ```bash
   talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes ${DEV_IP} shutdown
   ```
4. Only now delete its Node object (ordering rule — never while it still runs):
   ```bash
   kubectl --context admin@${CLUSTER} delete node ${DEV_NODE}
   ```
5. Power off the DEV blade, open the chassis, remove its CM4 module and park it in a labeled anti-static bag. The DEV blade is now the flashing station, powered only during flashing sessions with a target CM4 inserted.

### Pre-checks (before each node)

```bash
CLUSTER="rack8s"

# 1. Expected nodes Ready: 8 before a window (DEV worker parked), 7 during a window
kubectl --context admin@${CLUSTER} get nodes

# 2. etcd health — 3 healthy (CP windows: 2 remaining after remove-member)
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes <cp-node-ips> etcd status

# 3. Target node has both disks (run against the running node, before starting)
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes <node-ip> get disks   # expect /dev/mmcblk0 and /dev/nvme0n1
```

**Do not proceed if any check fails.**

### Worker node procedure (TPM-blade target)

Example: `rack8s-wYY` (172.16.30.x) — any TPM-blade worker. Substitute node name, IP and patch directory. The parked DEV worker stays down throughout.

#### Step 1: Cordon and drain

```bash
CLUSTER="rack8s"
NODE="rack8s-wYY"
NODE_IP="172.16.30.x"   # <-- target TPM-blade worker IP

kubectl --context admin@${CLUSTER} cordon ${NODE}
kubectl --context admin@${CLUSTER} drain ${NODE} \
  --ignore-daemonsets \
  --delete-emptydir-data \
  --timeout=120s
```

#### Step 2: Shut down the target gracefully

```bash
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes ${NODE_IP} shutdown
```

Wait until unreachable. Individual blade power — the other nodes are unaffected. **Do NOT run `kubectl delete node` before this step** (same failure mode as on desk8s: the shutdown sequence times out). The Node object is deleted in Step 8.

#### Step 3: Move the target CM4 into the DEV blade

1. Power off the target blade (per-blade PoE power).
2. Open the chassis. Move the target CM4 module from its TPM blade into the **DEV blade** (DEV blade powered off during the move). Handle modules on an anti-static surface.
3. The target's NVMe SSD **stays in its TPM blade** — it is not exposed via USB and is wiped in Step 9 after the CM4 is back.

#### Step 4: Flash via the DEV blade (on the Mac)

1. On the DEV blade, set the USB switch to the **USB Type-C** position.
2. On the Mac, start `sudo rpiboot -d "$(brew --prefix rpiboot)/share/rpiboot/mass-storage-gadget64"` (plain `sudo rpiboot` also works).
3. **Hold the `nRPIBOOT` button** on the DEV blade while connecting the USB-C cable to the Mac. The device reconnects several times; finally the eMMC appears as a USB disk.
4. `diskutil list` — identify the eMMC by size (16 or 31 GB, "external, physical").
   **WARNING:** any 2 TB disk that appears is the **DEV blade's own NVMe** (the parked DEV worker's data) — never write to it. The target's NVMe is not exposed via USB. If macOS asks to initialize a disk, click "Ignore". Triple-check the identifier before any `dd`.

#### Step 5: Zero and flash the target eMMC (on the Mac)

```bash
DISK=/dev/disk4      # <-- replace with the eMMC identifier from diskutil list (16/31 GB!)
RDISK=/dev/rdisk4    # <-- same number, rdisk variant

diskutil unmountDisk ${DISK} 2>/dev/null || true

# Zero the eMMC (all-install-image.yaml has wipe: false, so stale partitions must go).
# ~10 min for 16 GB, ~20 min for 31 GB over USB 2.0. Press Ctrl-T for progress.
sudo dd if=/dev/zero of=${RDISK} bs=16m

# Flash the Talos base image
xz -dc ~/Downloads/metal-arm64.raw.xz | sudo dd of=${RDISK} bs=16m

diskutil eject ${DISK}
```

#### Step 6: Return the CM4 to its own blade

1. Unplug the USB-C cable and set the DEV blade's USB switch back to **USB-A** (per ComputeBlade docs).
2. Power off the DEV blade. Move the target CM4 back into its TPM blade.

#### Step 7: Boot the target into maintenance mode

1. Power on the target blade. It boots the freshly flashed eMMC into **maintenance mode**; note the DHCP-assigned IP (console or UniFi controller):

   ```bash
   MAINT_IP="192.168.1.x"  # DHCP address of the target in maintenance mode
   ```

2. **Checkpoint:** the other rack8s nodes were never powered off — verify they are all still Ready:
   `kubectl --context admin@rack8s get nodes` (7 Ready + target in maintenance).
3. **Verify the target's NVMe is visible before continuing.** PCIe enumerates at boot, so a missing disk means a seating/placement problem — stop and reseat (CM4 connectors, M.2 SSD) rather than proceeding to the wipe in Step 9:

   ```bash
   talosctl get disks -n ${MAINT_IP} -e ${MAINT_IP} -i
   ```

   Expect `nvme0n1` (~2 TB) next to `mmcblk0`. Before any wipe, confirm the disk identity with `talosctl get disks -o yaml -n ${MAINT_IP} -e ${MAINT_IP} -i` (model/serial/WWID) — it must be the **target's own SSD**, never the DEV blade's (see the section intro warning).

#### Step 8: Remove the target from Kubernetes

```bash
kubectl --context admin@${CLUSTER} delete node ${NODE}
```

Safe now — the target is in maintenance mode and not running Kubernetes. Never delete the Node object while the target still runs the cluster (see Step 2). Skip if already deleted — the node registers fresh on rejoin.

#### Step 9: Wipe the target NVMe from maintenance mode

```bash
talosctl get disks --nodes ${MAINT_IP} --endpoints ${MAINT_IP} --insecure

talosctl wipe disk nvme0n1 --nodes ${MAINT_IP} --endpoints ${MAINT_IP} --insecure
```

The target's NVMe is back in its own blade now. Fast (uses discard). The eMMC needed no wipe — it was zeroed and flashed in Step 5.

#### Step 10: Apply machine config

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
  -p @patches/wYY/hostname.yaml \
  -p @patches/wYY/linkaliasconfig.yaml \
  -p @patches/wYY/linkconfig.yaml
```

#### Step 11: Verify the apply, then wait for the install-driven reboot

The apply prints `Applied configuration without a reboot` — that is expected and not a problem: the default apply mode `auto` never reboots the node by itself, it applies the config live. Two things happen next, both worth checking:

1. **The network config takes effect immediately.** New-style `LinkAliasConfig`/`LinkConfig` documents disable the default DHCP operators, so the node drops `${MAINT_IP}` and should answer on its **static IP** `${NODE_IP}` within seconds — before any reboot. Verify with `ping ${NODE_IP}`. If the node is dark on **both** IPs, the link config did not match the hardware: the MAC in the node's `linkaliasconfig.yaml` patch does not match the actual NIC (compare it with the MAC that held the `${MAINT_IP}` lease in the UniFi controller). Fix the patch and re-apply — no reboot will ever come.
2. **The install requests the reboot itself, but only on success.** The reboot is triggered by the install controller after a *successful* install — with `installer.image` set in `all-install-image.yaml` and `rebootAfterInstall` unset, a completed install reboots the node — not by the apply mode. If the node went dark in step 1, the installer cannot pull its image, the install fails, and the node never reboots.

Once the node returns on its **static IP** `${NODE_IP}`, watch it join:

```bash
kubectl --context admin@${CLUSTER} get nodes -w
```

Individual blade — the other nodes are unaffected.

#### Step 12: Verify the storage layout

```bash
T="talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes ${NODE_IP}"

$T get systemdisk          # must still be /dev/mmcblk0
$T get discoveredvolumes   # EPHEMERAL/CRI/r-miroir on the NVMe, expected sizes
$T ls /dev/disk/by-partlabel/

kubectl --context admin@${CLUSTER} get nodes ${NODE}
```

**First rack8s node only:** use a TPM-blade worker (e.g. rack8s-wYY) and verify sizes/labels exactly match the overview table before migrating any other node. On failure, shut the node down and repeat Steps 2–9 after adjusting `minSize`/`maxSize` in the patches.

### Control plane node procedure

Example: `rack8s-c03` (172.16.30.13). Same window structure as the worker procedure, with etcd handling added. The parked DEV worker is a worker, so quorum is unaffected; during CP windows the cluster runs on 7 nodes and etcd has 2 members after `remove-member` — both remaining CPs must stay up (they are never powered off on rack8s).

#### Step 1: Cordon and drain

Same as worker Step 1.

#### Step 2: Snapshot etcd and remove the member (target still running)

```bash
talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes <cp-node-ips> etcd status   # 3 healthy first

talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes <cp-ip> \
  etcd snapshot ./etcd-backup-$(date +%Y%m%d-%H%M%S).db                                  # to the Mac

talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes ${NODE_IP} etcd remove-member

talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes <remaining-cp-ips> etcd status
```

#### Steps 3–13: Follow worker Steps 2–12

With two changes:

1. **Step 11 (apply config, = worker Step 10)** uses the control-plane patch list:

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
  -p @patches/c03/hostname.yaml \
  -p @patches/c03/linkaliasconfig.yaml \
  -p @patches/c03/linkconfig.yaml
```

2. **Step 13 (verify, = worker Step 12)** additionally requires:
   - etcd member rejoined — verify **3 healthy members before starting the next CP window**:
     `talosctl --talosconfig talos/${CLUSTER}/talosconfig --nodes <cp-node-ips> etcd status`
   - `ETCD` volume (10 GiB) present on the NVMe in `get discoveredvolumes`

### DEV-blade worker window (migrate LAST)

The DEV worker's CM4 has been parked since Preparation; its window comes **last** so the DEV blade remains available as the flashing station for all other nodes. Its NVMe SSD has stayed in the DEV blade's M.2 slot the whole time — it was the off-limits 2 TB disk during every other window.

1. Insert the parked DEV CM4 into the DEV blade (blade powered off).
2. Flash its eMMC exactly as in worker Steps 4–5 (USB switch to Type-C, hold `nRPIBOOT` while connecting USB-C, `rpiboot`, zero + flash from the Mac). The 2 TB disk via USB is now **this node's own NVMe** — still do not zero it from the Mac; it is wiped in step 4 below.
3. Unplug USB-C, set the switch back to USB-A, power on the DEV blade → maintenance mode; note `MAINT_IP`.
4. Verify the NVMe is visible and is this node's own SSD, then wipe it from maintenance mode (the maintenance API requires `--insecure`; device names are bare, as shown by `get disks`):
   ```bash
   talosctl get disks --nodes ${MAINT_IP} --endpoints ${MAINT_IP} --insecure
   talosctl wipe disk nvme0n1 --nodes ${MAINT_IP} --endpoints ${MAINT_IP} --insecure
   ```
   (Its Node object was already deleted in Preparation — skip the delete step.)
5. Apply machine config with the DEV worker's own patch list (worker Steps 10 pattern, its node patch directory).
6. The apply prints `Applied configuration without a reboot` (expected — mode `auto` applies the config live and never reboots by itself). The node drops `${MAINT_IP}` and should answer on its static IP within seconds; the install controller then reboots it once the install completes. If it is dark on both IPs, its `linkaliasconfig.yaml` MAC does not match the actual NIC — fix the patch and re-apply. Wait for it to return on its static IP, then verify the layout as in worker Step 12 and confirm `kubectl --context admin@rack8s get nodes` shows **9 nodes Ready**. rack8s migration complete.

---

## Node Reference

### desk8s (Super6C — shared backplane power)

| Node | IP | Type | Patch Dir |
|------|-----|------|-----------|
| desk8s-c1 | 172.16.35.5 | control-plane | `c1/` |
| desk8s-c2 | 172.16.35.6 | control-plane | `c2/` |
| desk8s-c3 | 172.16.35.7 | control-plane | `c3/` |
| desk8s-w4 | 172.16.35.8 | worker | `w4/` |
| desk8s-w5 | 172.16.35.9 | worker | `w5/` |

### rack8s (ComputeBlade — individual blade power)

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

One rack8s worker sits on the **DEV blade** — substitute its actual name for `rack8s-wXX` throughout this runbook. It is parked for the whole migration and migrated **last**. (The 10th blade runs Home Assistant OS directly and is not part of the cluster.)

---

## Recommended Migration Order

### desk8s (each window = two board power cycles; cluster fully down during imaging)

```
1. desk8s-w5   (worker) — validate the layout on this node first
2. desk8s-w4   (worker)
3. desk8s-c3   (control-plane)
4. desk8s-c2   (control-plane)
5. desk8s-c1   (control-plane)
```

### rack8s (DEV-blade worker parked for the whole migration)

Substitute actual node names: every worker except `rack8s-wXX` is on a TPM blade.

```
1. rack8s-wYY   (a TPM-blade worker) — validate the layout on this node first
2. ...all remaining TPM-blade workers (every worker except rack8s-wXX)...
3. rack8s-c03   (control-plane)
4. rack8s-c02   (control-plane)
5. rack8s-c01   (control-plane)
6. rack8s-wXX   (DEV-blade worker) — LAST, see its dedicated window
```

---

## Rollback

1. **Do not proceed to other nodes.** Fix the current node first.
2. Get back into maintenance mode by repeating the target's cluster worker procedure up to the maintenance boot:
   - **desk8s:** worker Steps 2–8 (shut down target, remove from Kubernetes, shut down remaining nodes, fit jumpers on all slots + board on, usbboot expose, zero + flash eMMC, remove all jumpers + board on → maintenance mode). Remember the checkpoint after the final board power-on (Step 8).
   - **rack8s:** Steps 2–7 (shut down target, move CM4 into the DEV blade, flash, move back, standalone boot). The DEV blade is free except during its own (last) window.
3. Inspect the layout (maintenance mode requires `--insecure`, placed after the subcommand; `talosctl ls` has **no** `--insecure` flag, so partition labels are read via `get discoveredvolumes`, which shows `partition_label` per partition; `-o yaml` on `get disks` shows model/serial/WWID for the identity check):
   ```bash
   talosctl get disks --nodes ${MAINT_IP} --endpoints ${MAINT_IP} --insecure -o yaml
   talosctl get discoveredvolumes --nodes ${MAINT_IP} --endpoints ${MAINT_IP} --insecure -o yaml
   ```
4. Volume backing and sizes **cannot be changed in place** — if the partitions are wrong, wipe again (eMMC zeroed + flashed from the Mac, NVMe wiped from maintenance mode) and reapply the config.
5. If etcd does not rejoin on a CP node: check `talosctl ... etcd status`; the member may need `talosctl etcd add-member`.

---

## Post-Migration

- [ ] Every node: `get systemdisk` shows `/dev/mmcblk0`; `EPHEMERAL` (≤ 100 GiB), `CRI` (150 GiB) and `r-miroir` (~1.5 TiB) on the NVMe; CP nodes additionally `ETCD` (10 GiB)
- [ ] desk8s: all 5 nodes Ready; rack8s: all 9 nodes Ready including the DEV-blade worker (reinserted and reprovisioned in its own window)
- [ ] etcd apply latency improved (was 150–415 ms on eMMC; expect < 10 ms on NVMe)
- [ ] Install Miroir next — requires a factory image with the `siderolabs/drbd` extension, kernel modules `drbd` (`usermode_helper=disabled`) and `drbd_transport_tcp`, and kubelet `shutdownGracePeriod: 120s` / `shutdownGracePeriodCriticalPods: 60s` — see https://miroir.home-operations.com/requirements/
- [ ] MiroirNode pool: `lvmthin` with `device: /dev/disk/by-partlabel/r-miroir`
- [ ] Keep the eMMC in the BIOS boot order as a fallback
