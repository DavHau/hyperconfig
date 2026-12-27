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
  # The Agave instances' are service data: snapshotted (spaces/agave).
  hyper.spacesHomeDataset = "zroot/root/nobackup/spaces";

  # som builds for the whole fleet and its agents: the store swings by
  # 100-250 GB a day between the nightly GCs (2026-11/12), and on 11-16 a
  # build burst took the pool from 208 GiB to 0 free in 5.5 h (ENOSPC for
  # every service). The free-space GC (../../modules/nixos/fast-nix-gc)
  # collects once the store's free space drops below freeBelow. That is
  # the POOL's avail (no dataset quota on /nix), and the store is a
  # minority of the pool (2026-12-19: store 202G, scratch 342G, slots
  # 229G, homes 157G; garbage in the store only ~14G of narSize, daily
  # runs freeing ~0.1G): most of the time a GC can't free what fills it.
  # So:
  # - freeBelow 130 GB: the pool's "Filesystem full" page fires at 95 %
  #   of used+avail, ~125 GB avail; a GC that can free something runs
  #   just before it. Below that line the pool needs a person (scratch,
  #   slots), not repeated store GCs. A build burst (up to ~40 GB/h)
  #   during som's slowest GC (~90 min) still leaves ~70 GB.
  # - freeTarget 200 GB: frees up to 70 GB of garbage when there is that
  #   much (it was ~190 GB on 12-17/18), ~2 h of a burst before the next.
  # - minGain 15 GB and the module's backoff: a run freeing less (today's
  #   case) waits 30 min, 1 h, ... up to 8 h before the next, unless that
  #   much left the 3 h keep-recent window meanwhile; never more often
  #   than every 30 min (a full GC holds gc.lock for 20-90 min here,
  #   blocking infra-space-gcroot).
  # - below the floor (32.5 GB) nothing recent is spared: on 2026-12-27
  #   ~75 GB of fresh, unrooted downloads took the pool to 0 while the
  #   3 h window kept them.
  # It costs unrooted build outputs older than 3 h that the nightly GC
  # would keep for a day. 200/280 GB (2026-12-19, never deployed) was
  # unreachable: a full GC every hour. Until 2026-12-18 this was nix's
  # own min-free/max-free 150/250: its per-worker auto-GC hung every
  # build on som for hours (the module's header).
  hyper.fastNixGc = {
    freeBelow = lib.mkForce (130 * 1000 * 1000 * 1000);
    freeTarget = lib.mkForce (200 * 1000 * 1000 * 1000);
    pressureMinGain = 15 * 1000 * 1000 * 1000;
    pressureMinInterval = 30 * 60;
    pressureFloorKeepRecent = "0h";
  };
}
