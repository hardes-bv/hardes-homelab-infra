# Free thoughts on configuring the Talos storage

- Should I keep boot on the eMMC and move more actively used partitions to the NVMe?
- Talos allows to [split of ETCD and IMAGECACHE](https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/storage-and-disk-management/disk-management/system#dedicated-system-volumes-etcd-cri-kubelet-log) on separate volumes. Should I put these on the NVMe?
- Should I use [RegistryMirrorConfig](https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/images-container-runtime/image-cache-registry-mirror) and [ImageCache](https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/images-container-runtime/image-cache) in combination with Spegel? What does this solve?
  - https://github.com/search?q=repo%3Aonedr0p%2Fhome-ops+RegistryMirrorConfig&type=code
- How to use RawVolumeConfig with miroir? Should I still use [Talos LVM configs](https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/storage-and-disk-management/lvm)?
