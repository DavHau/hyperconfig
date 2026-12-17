# som's pool guards: what keeps zroot (one 1.8T disk shared by the store,
# the agents' homes and scratch, slots and spaces) from filling up.
# Layout and the 30G emergency reserve: ./disko.nix. Daily store GC:
# ../../modules/nixos/fast-nix-gc.nix. ~/scratch age-out and quotas:
# ../../modules/nixos/entity-storage. Alerts (pool >= 85 % digest,
# >= 95 % or predicted full within 6 h: Telegram):
# ../../modules/nixos/monitoring-alerts.nix.
{ lib, ... }:
{
  # /tmp on disk (zroot/root/nobackup/tmp, ./disko.nix), emptied at boot,
  # and a private /tmp and /var/tmp per user: users with ssh access must
  # not see each other's temp files.
  hyper.zfsEphemeralTmp.dataset = "zroot/root/nobackup/tmp";
  hyper.perUserTmp.enable = true;

  # Space homes are agent workspaces (clones, omp worktrees): scratch,
  # one dataset each, no snapshots, no backup (docs/storage-layout.md).
  # agave-fleet's is the Agave service's data: stays snapshotted.
  hyper.spacesHomeDataset = "zroot/root/nobackup/spaces";
  hyper.spaces.agave-fleet.scratchHome = false;

  # som builds for the whole fleet and its agents: the store swings by
  # 100-250 GB a day between the nightly GCs (2026-11/12), and on 11-16 a
  # build burst took the pool from 208 GiB to 0 free in 5.5 h (ENOSPC for
  # every service). nix-daemon collects garbage itself while it builds
  # once the store's free space (the pool's avail: no dataset quota on
  # /nix) drops below min-free, until max-free is free again. 10/20 GB
  # (../../modules/nixos/nix-gc.nix) left too little room to react. 150 GB
  # avail is about zpool's 88-90 % (2026-12-05: avail 156G at 86-88 %; the
  # 30G reserve and slop sit in between), where the alerts' ratio
  # used/(used+avail) already reads ~94 % (block-cloned data counts once
  # per copy in `used`), just before "Filesystem full" pages at 95 %. It
  # costs unrooted build outputs the nightly GC would keep for a day.
  # Forced over nix-gc.nix's plain fleet value.
  nix.settings = {
    min-free = lib.mkForce (150 * 1000 * 1000 * 1000);
    max-free = lib.mkForce (250 * 1000 * 1000 * 1000);
  };
}
