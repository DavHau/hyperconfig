# Mount bam's vault pool below /vault over NFSv4.2, via the wg-vault kernel
# WireGuard star (bam.wg-vault comes from the instance's /etc/hosts entries).
#
# /vault is a directory of this host and every dataset a mount of its own,
# never one NFS mount of bam's /vault with the datasets as submounts: systemd
# opens every mount point by path when it sets up a unit's mount namespace
# (ProtectSystem= and the like), and a path that leads through an NFS
# directory asks the server for permission once the attribute cache is out.
# With bam down no sandboxed unit of som could start (2026-12-31). Directly
# below a local directory the open sends nothing, hung server or not; a
# bindfs share of such a mount is no trouble either.
#
# Automount + nofail: boots and logins never hang while bam is down; a
# dataset is mounted on first access and idles away after 10 min.
# Default `hard` semantics are kept deliberately - `soft` trades hangs for
# silent write corruption. Without a start limit: some failed attempts in a
# row would otherwise fail the automount for good.
#
# The uids denied on bam's /vault (./vault-ids.nix) are denied on this
# host's /vault: bam's own directory is no longer on the path to a dataset.
{
  config,
  lib,
  ...
}:
let
  cfg = config.hyper.vaultNfsClient;
  denied = lib.mapAttrsToList (_: uid: "u:${toString uid}:---") config.hyper.vaultIds.deniedUsers;
in
{
  imports = [ ./vault-ids.nix ];

  options.hyper.vaultNfsClient = {
    datasets = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      # machines/bam/zfs.nix and ./webtor/vault-server.nix
      default = [
        "media"
        "misc"
        "parquet"
        "photos"
        "webtor"
      ];
      description = "Datasets of bam's pool, each mounted at /vault/<name>.";
    };
    extraOptions = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "softerr" ];
      description = "More NFS mount options for every dataset.";
    };
    mountTimeout = lib.mkOption {
      type = lib.types.str;
      default = "90s";
      description = "How long one mount attempt may take; whoever triggered it waits that long.";
    };
  };

  config = {
    users.users.dave.extraGroups = [ "vault" ];

    boot.supportedFilesystems.nfs = true;

    systemd.tmpfiles.rules = [
      "d /vault 0755 root root -"
      # The mask by hand: tmpfiles would derive an empty one from the denies,
      # and the kernel does not look at the ACL of a directory whose group
      # bits (the mask) are all off.
      "a /vault - - - - ${lib.concatStringsSep "," (denied ++ [ "m::rx" ])}"
    ];

    systemd.mounts = map (name: {
      what = "bam.wg-vault:/vault/${name}";
      where = "/vault/${name}";
      type = "nfs";
      options = lib.concatStringsSep "," (
        [
          "nfsvers=4.2"
          # Match the vault datasets' 1M recordsize.
          "rsize=1048576"
          "wsize=1048576"
          "nconnect=4"
          "nofail"
        ]
        ++ cfg.extraOptions
      );
      unitConfig.StartLimitIntervalSec = 0;
      mountConfig.TimeoutSec = cfg.mountTimeout;
    }) cfg.datasets;

    systemd.automounts = map (name: {
      where = "/vault/${name}";
      wantedBy = [ "multi-user.target" ];
      automountConfig.TimeoutIdleSec = 600;
    }) cfg.datasets;
  };
}
