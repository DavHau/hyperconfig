# som's pool guards: what keeps zroot (one 1.8T disk shared by the store,
# the agents' homes and scratch, slots and spaces) from filling up.
# Layout and the 30G emergency reserve: ./disko.nix. Daily store GC:
# ../../modules/nixos/fast-nix-gc. ~/scratch age-out and quotas:
# ../../modules/nixos/entity-storage. Alerts (under 200 GB free:
# digest; under 100 GB, filling fast, or what grew: Telegram):
# ../../modules/nixos/monitoring-alerts.nix.
{ lib, pkgs, ... }:
{
  imports = [ ../../modules/nixos/nix-build-scratch ];

  # /tmp on disk (zroot/root/nobackup/tmp, ./disko.nix), emptied at boot,
  # and a private /tmp and /var/tmp per user: users with ssh access must
  # not see each other's temp files. /var/tmp: zroot/root/nobackup/var-tmp,
  # made and mounted by the module. No limit per user there
  # (hyper.perUserTmp.quota) until Dave decides.
  hyper.zfsEphemeralTmp.dataset = "zroot/root/nobackup/tmp";
  hyper.perUserTmp.enable = true;

  # Build directories: fsyncs of the test programs in nix builds were most of
  # what the pool's log had to write (../../modules/nixos/nix-build-scratch).
  hyper.nixBuildScratch.dataset = "zroot/root/nobackup/nix-builds";

  # Trim at 100 MB/s (about 2 h for 550 GB free) instead of as fast as the
  # disk takes it: the day's longest stall of 2026-12-28, 76 s, fell into the
  # unlimited weekly trim. Every night, not weekly: up to 500 GB a day are
  # freed here, and until a trim the SSD still counts them as in use.
  services.zfs.trim.interval = "daily";
  systemd.services.zpool-trim.serviceConfig.ExecStart = lib.mkForce (
    pkgs.writeShellScript "zpool-trim" ''
      # One still running (by hand, or resumed at boot) is no failure.
      case "$(zpool status -t zroot)" in
        *"% trimmed, started"*) echo "zroot is being trimmed already"; exit 0 ;;
      esac
      exec zpool trim -r 100M zroot
    ''
  );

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
  # - freeBelow 200 GB, freeTarget 250 GB: Dave, 2026-12-28: under 100 GB
  #   is critical, and the setup itself has to keep som above it. At 200 GB
  #   (the warning alert's number) garbage goes while a build burst (up to
  #   ~40 GB/h) still has hours. guest-gcroots follows: below half of it,
  #   100 GB, containers' plain links count for a day, not a week.
  # - minGain 15 GB and the module's backoff: after a run freeing
  #   less the next waits 1 h instead of 30 min, unless 15 GB are gone or
  #   collectable before. The module's 8 h is for a
  #   store whose GC finds nothing for days; here a build burst makes
  #   20-50 GB of garbage within hours, and runs take 1-6 min, rarely 15
  #   (2026-12-26 to 28; 20-90 min a week before). With 8 h the GC slept
  #   while free space fell from 106 to 36 GB (12-26, the next run freed
  #   51 GiB) and from 123 to 32 GB (12-27, 33 GiB).
  # - below the floor (50 GB, a quarter of freeBelow) nothing recent is
  #   spared and the GC waits 2 min at most for the containers' roots: on
  #   2026-12-27 ~75 GB of fresh, unrooted downloads took the pool to 0
  #   while the 3 h window kept them. Not already at 100 GB: where other
  #   data holds the space, that would throw away every new build output
  #   every few minutes for days.
  # It costs unrooted build outputs older than 3 h that the nightly GC
  # would keep for a day. Until 2026-12-18 this was nix's
  # own min-free/max-free 150/250: its per-worker auto-GC hung every
  # build on som for hours (the module's header).
  hyper.fastNixGc = {
    freeBelow = lib.mkForce (200 * 1000 * 1000 * 1000);
    freeTarget = lib.mkForce (250 * 1000 * 1000 * 1000);
    pressureMinGain = 15 * 1000 * 1000 * 1000;
    pressureMinInterval = 30 * 60;
    pressureMaxInterval = 60 * 60;
    pressureFloorKeepRecent = "0h";
  };
}
