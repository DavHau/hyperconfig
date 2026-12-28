# som's swap: zswap in front of a random-key encrypted swap partition on
# the second NVMe (Samsung 256G), instead of the fleet's zram
# (../../modules/nixos/common.nix). Hot swapped pages stay compressed in
# RAM (zswap); the coldest are written back to the SSD, so RAM is freed
# for real instead of holding everything compressed as zram did (zram at
# memoryPercent 100 could hold 60 GB of pages in ~15-20 GB of RAM).
#
# The partition (GPT `som-swap`, type 8200, 64 GiB from 1 MiB, 4 KiB
# aligned) was created by hand once; NixOS only opens it. The rest of the
# disk (~174G) is left unpartitioned on purpose: 64G keeps RAM + swap at
# ~124G as with zram, so a runaway in an uncapped cgroup still reaches the
# kernel OOM killer after about as much thrash as before instead of
# paging through 238G of SSD; the per-unit caps (MemorySwapMax,
# ./memory-priorities.nix) bound the known big consumers either way.
# Grow it (sgdisk -d 1 -n 1:2048:0 ..., same partlabel) if swap ever
# fills without a runaway.
# Named by model+serial: the kernel names nvme0/nvme1 swap between boots,
# and a by-id path with the serial can never resolve to the root disk
# (WD_BLACK, ./disko.nix). After a disk swap: same layout, new by-id below.
#
# randomEncryption: dm-crypt plain mode with a key from /dev/urandom on
# every boot (mkswap-<dev>.service), so swapped memory (agents' secrets
# included) is unreadable after power-off. No hibernation on som (zfs sets
# `nohibernate`; boot.resumeDevice stays empty): the key dies with the
# boot, so resuming from it could never work anyway.
#
# Verify: `swapon --show`, `cryptsetup status <mapper name>`,
# `grep . /sys/module/zswap/parameters/*`, `grep -i zswap /proc/meminfo`.
{ lib, utils, ... }:
let
  device = "/dev/disk/by-id/nvme-SAMSUNG_MZVLB256HBHQ-000L2_S4DXNF0N102388-part1";
  deviceUnit = "${utils.escapeSystemdPath device}.device";
  # nixpkgs' name for the mapper device and its mkswap unit (swap.nix).
  deviceName = lib.replaceStrings [ "\\" ] [ "" ] (utils.escapeSystemdPath device);
in
{
  # The likely cause of this disk's 30 s standstill on 2026-12-28.
  imports = [ ../../modules/nixos/nvme-dma-map-error ];

  zramSwap.enable = lib.mkForce false;

  swapDevices = [
    {
      inherit device;
      randomEncryption = {
        enable = true;
        # 512-bit XTS key = AES-256 (plain mode's default, 256, would be
        # AES-128); free with AES-NI.
        cipher = "aes-xts-plain64";
        keySize = 512;
        # Swap does page-sized I/O; the partition is 4 KiB aligned.
        sectorSize = 4096;
        # Lets discards reach the SSD (wear, steady write speed). Leaks
        # only which areas are free, never contents: fine for swap.
        allowDiscards = true;
      };
      # once: the whole partition at swapon (the last boot's pages are
      # garbage under a lost key anyway; ~1 s for 64G on this NVMe);
      # pages: freed clusters as they free up.
      discardPolicy = "both";
    }
  ];

  # nixpkgs' mkswap-<dev>.service (cryptsetup plainOpen + mkswap) has no
  # default dependencies and waits only for /dev/disk/by-id to exist: make
  # it wait for the partition itself (and stop with it). If the disk is
  # gone, the swap unit fails and som boots without swap.
  systemd.services."mkswap-${deviceName}" = {
    after = [ deviceUnit ];
    bindsTo = [ deviceUnit ];
  };

  # nixpkgs' module: kernel params for early boot, the same values via
  # sysfs at activation (so a switch applies them live), compressor in the
  # initrd (zstd and zsmalloc are built into som's kernel). zpool is
  # always zsmalloc since 6.18 (no zswap.zpool param any more).
  boot.zswap = {
    enable = true;
    compressor = "zstd";
    # Pool cap: 20 % of 60 GB = 12 GB of compressed pages, ~35-45 GB of
    # swapped memory at zstd's 3-4x. Enough for the warm part of what is
    # swapped; less and hot pages would hit the SSD, more and the pool
    # eats the RAM this change is meant to free (zram could grow to the
    # whole of RAM's worth).
    maxPoolPercent = 20;
    # Writes cold pool pages back to the SSD under memory pressure instead
    # of only when the pool is full.
    shrinkerEnabled = true;
  };
  # swappiness stays at 60 (kernel default): zswap absorbs most swap-outs
  # and swap-ins, and the cold pages are exactly what should go.
  # Thrash protection is unchanged: per-unit caps + oom_score_adj tiers
  # (./memory-priorities.nix), oomd on hermes-camofox.slice, and the
  # fleet-memory-thrash alert on PSI full (../../modules/nixos/
  # monitoring-alerts.nix). Zswap/Zswapped arrive in node_exporter's
  # meminfo (node_memory_Zswap_bytes, node_memory_Zswapped_bytes).
}
