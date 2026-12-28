/*
  Nix' build directories on a ZFS dataset of their own where fsync costs
  nothing (sync=disabled).

  Why: on som the test programs inside nix builds (databases, git, whole VMs)
  fsync all the time, and on ZFS all fsyncs of a pool share one disk with
  those of the services. 2026-12-29: 79 % of the pool's fsync commits since
  boot came from the dataset with the store and the build directories; of the
  waiting tasks below nix-daemon 51 of 55 were builders, 4 nix itself.
  A build that a crash interrupts starts again from nothing, so its files
  need no fsync. What nix writes to the store is not on this dataset and is
  synced as before.

  The path differs from nix' default on purpose: builds that run during the
  switch keep their directory, nothing is mounted over them, and no reboot is
  needed. If the dataset is missing, nix makes the directory on the store's
  dataset: slower, but builds go on. ../nix-daemon-reaper cleans both paths.

  The price: `cp` between a build and the store copies the data; within one
  dataset it could share the blocks.

  Not covered: what a builder writes to its output, and sync(2), which waits
  for the whole pool. Test: ./test.nix.
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.nixBuildScratch;
  create = pkgs.writeShellApplication {
    name = "nix-build-scratch";
    runtimeInputs = [
      config.boot.zfs.package
      pkgs.coreutils
      pkgs.util-linux
    ];
    text = ''
      dataset=${lib.escapeShellArg cfg.dataset}
      dir=${lib.escapeShellArg cfg.directory}
      if ! zfs list -H -o name "$dataset" >/dev/null 2>&1; then
        zfs create -o mountpoint=legacy -o sync=disabled \
          -o devices=off -o setuid=off -o compression=zstd-1 -o com.sun:auto-snapshot=false "$dataset"
      fi
      # Also for one that was made by hand.
      [ "$(zfs get -H -o value sync "$dataset")" = disabled ] || zfs set sync=disabled "$dataset"
      if [ "$(findmnt -n -o SOURCE --mountpoint "$dir")" != "$dataset" ]; then
        mkdir -p "$dir"
        # Builds that started without it would lose their files under it.
        if [ -n "$(ls -A "$dir")" ]; then
          echo "$dir is in use without $dataset; it is mounted at the next start that finds it empty" >&2
          exit 1
        fi
        mount -t zfs "$dataset" "$dir"
      fi
      # nix refuses a build directory others can write to.
      chown root:root "$dir"
      chmod 0755 "$dir"
    '';
  };
in
{
  options.hyper.nixBuildScratch = {
    dataset = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "zroot/root/nobackup/nix-builds";
      description = "ZFS dataset for nix' build directories, created if missing; its parent must exist. null: they stay where nix puts them.";
    };
    directory = lib.mkOption {
      type = lib.types.str;
      default = "/nix/var/nix/builds-scratch";
      description = "Where it is mounted (nix' build-dir).";
    };
  };

  config = lib.mkIf (cfg.dataset != null) {
    nix.settings.build-dir = cfg.directory;

    # Not mounted because something was in the directory: tried again after
    # each cleaning, a failed one too. One that nix kept (--keep-failed)
    # holds it up for a week. Nothing happens while the unit is active.
    systemd.services.nix-build-dirs-clean.serviceConfig.ExecStopPost =
      "${config.systemd.package}/bin/systemctl start --no-block nix-build-scratch.service";

    systemd.services.nix-build-scratch = {
      description = "Mount ${cfg.dataset} for nix builds";
      # Wanted, not required: without it builds are slower, not broken.
      wantedBy = [
        "multi-user.target"
        "nix-daemon.service"
      ];
      before = [ "nix-daemon.service" ];
      after = [
        "zfs-import.target"
        "local-fs.target"
      ];
      unitConfig.RequiresMountsFor = "/nix/var";
      # Never unmounted under running builds.
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.getExe create;
        TimeoutStartSec = "2min";
      };
    };
  };
}
