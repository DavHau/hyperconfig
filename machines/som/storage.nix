# som's pool guards: what keeps zroot (one 1.8T disk shared by the store,
# the agents' homes and scratch, slots and spaces) from filling up.
# Layout and the 30G emergency reserve: ./disko.nix. Daily store GC:
# ../../modules/nixos/fast-nix-gc. ~/scratch age-out and quotas:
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
  # every service). The free-space GC (../../modules/nixos/fast-nix-gc)
  # collects once the store's free space (the pool's avail: no dataset
  # quota on /nix) drops below freeBelow, until freeTarget is free again.
  # 10/20 GB (../../modules/nixos/nix-gc.nix) left too little room to
  # react. 150 GB avail is about zpool's 88-90 % (2026-12-05: avail 156G
  # at 86-88 %; the 30G reserve and slop sit in between), where the
  # alerts' ratio used/(used+avail) already reads ~94 % (block-cloned data
  # counts once per copy in `used`), just before "Filesystem full" pages
  # at 95 %; the GC starts 50 GB earlier, at 200 GB, so a build burst
  # (up to ~40 GB/h) never reaches that line while it runs (it frees
  # ~190 GB in 7-20 min, 2026-12-17/18). 280 GB as the target, as nix's
  # old max-free 250 left the next run only 50 GB away. It costs unrooted
  # build outputs older than 3 h that the nightly GC would keep for a day.
  # Until 2026-12-18 this was nix's own min-free/max-free 150/250: its
  # per-worker auto-GC hung every build on som for hours (the module's
  # header).
  hyper.fastNixGc = {
    freeBelow = lib.mkForce (200 * 1000 * 1000 * 1000);
    freeTarget = lib.mkForce (280 * 1000 * 1000 * 1000);
  };
}
