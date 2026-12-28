# Kernel fix: an NVMe request whose DMA mapping failed must not reach the disk.
#
# On 2026-12-28 at 19:46 the controller of som's swap disk was reset after 30 s
# in which nothing could be swapped. The kernel log: memory exhausted, 70 ms
# later the disk used an address the IOMMU had no page for, 30 s later the
# request timed out, and unmapping it found nothing mapped. That is what
# Linux 6.17 to 6.18 do when the IOMMU gets no memory for its table: the block
# layer loses the error (blk_rq_dma_map_iova) and sends the request anyway.
# With the fix it is tried again. Likely the cause, not proven: the failed
# allocation itself is not in the log. The disk (SMART, PCIe link) is clean.
#
# Fixed in 6.19.6 and 7.0, not in 6.18.71. From 6.19 on this does nothing
# (6.19.0 to 6.19.5 have the fault too; don't run those). If
# 6.18 gets the fix, the patch no longer applies and the kernel build says so:
# delete this module then. Cost: the machine's kernel is built here, not
# fetched from the cache, for every 6.18 release.
#
# For machines with NVMe and translated DMA (AMD's default;
# /sys/class/nvme/*/device/iommu_group/type starts with DMA). `identity`
# (bam's iommu=pt, vit) never gets into this code. Test: ./test.nix.
{ config, lib, ... }:
{
  boot.kernelPatches = lib.optional (lib.versionOlder config.boot.kernelPackages.kernel.version "6.19") {
    name = "blk-mq-dma-map-error";
    patch = ./dma-map-error.patch;
  };
}
