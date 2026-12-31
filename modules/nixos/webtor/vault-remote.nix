# The vault's object storage on another host (bam's `vault` pool, Dave
# 2026-12-14: "webtors downloaded stuff should go to /vault on bam"), som's
# side. Off by default: nothing changes until `enable` is set, and the
# cutover is a runbook step (docs/webtor-vault-storage.md).
#
# What it does when on:
#   - mounts `server`:`export` (NFSv4.2 over the wg-vault WireGuard star,
#     the same transport as som's /vault) at `mountPoint`, a plain mount
#     (not the 10-minute automount of /vault: the container binds it for
#     its whole life), `nofail` so som boots and Webtor starts without bam;
#   - `soft` (unlike som's /vault, which is `hard`): with bam or the tunnel
#     down, a call on the share fails after ~`timeo`*(`retrans`+1) instead
#     of hanging versitygw, which also serves the posters, thumbnails and
#     .torrent files Webtor needs to play anything. A write that times out
#     surfaces as an error at the part's close (NFS flushes on close,
#     versitygw checks it) and the vault uploads that part again; nothing
#     re-reads the stored bytes afterwards (the vault's piece-hash check,
#     VAULT_VERIFY_INTEGRITY, hashes the stream it sends), so the runbook
#     checks the moved films' sha256. A failed read is a vault stream that
#     stops; the torrent itself still plays;
#   - binds it over the container's /storage/vault (the `vault` bucket of
#     versitygw's posix store, upload temp .sgwtmp included), `rslave`:
#     a mount that arrives after the container started shows up inside
#     (./restart-test.nix);
#   - a share that is mounted but dead when Webtor starts is detached first
#     (webtor-vault-mountpoint): podman does not start on it;
#   - outside `stateDataset`: no snapshots, no borg (the films are
#     re-downloadable torrents, 6-80 GB each; nothing ships them to nas);
#   - while the share is not mounted the mountpoint is root's 0755, so
#     the container (uid webtor on the host) cannot write there: the vault
#     fails its stores instead of silently filling som's disk again;
#   - the mountpoint is beside webtor's home, not in it: root's install,
#     mount, umount and stat follow a symlink that webtor could put in its
#     place there (default.nix asserts it);
#   - a timer retries the mount every minute while it is missing;
#   - parts of 50 MiB (AWS_UPLOAD_PART_SIZE) instead of the vault's
#     50,000,000 B: aligned to the 1M records, so versitygw's final
#     assemble (copy_file_range, NFS COPY) is a ZFS block clone on the
#     server: seconds, and no second copy of the film on the pool (the
#     dataset's quota still counts both, ./vault-server.nix). Changing
#     it aborts an upload still in flight (vault worker.go: "part size
#     changed, restarting upload"): switch on after the queue is empty.
{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  cfg = config.hyper.webtor.vaultRemote;
  mountUnit = "${utils.escapeSystemdPath cfg.mountPoint}.mount";
  # Something is mounted at mountPoint: field 5 of the kernel's table.
  # mountpoint(1) asks the server, which may be dead.
  isMounted = "${lib.getExe pkgs.gawk} -v mp=${lib.escapeShellArg cfg.mountPoint} '$5 == mp { found = 1 } END { exit !found }' /proc/self/mountinfo";
in
{
  options.hyper.webtor.vaultRemote = {
    enable = lib.mkEnableOption "the vault's object storage (the `vault` bucket) on an NFS share instead of the state dataset";
    server = lib.mkOption {
      type = lib.types.str;
      default = "bam.wg-vault";
      description = "NFS server (its wg-vault name).";
    };
    export = lib.mkOption {
      type = lib.types.str;
      default = "/vault/webtor";
      description = "Path on the server: the dataset of ./vault-server.nix (owner uid webtor, 0700).";
    };
    mountPoint = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/webtor-vault";
      description = "Where som mounts it: every parent root's (root creates, mounts and unmounts it), and outside the state dataset so neither snapshots nor borg see it.";
    };
    partSize = lib.mkOption {
      type = lib.types.ints.positive;
      default = 52428800;
      description = "The vault's multipart part size in bytes (AWS_UPLOAD_PART_SIZE): a multiple of the server dataset's recordsize, so the final assemble is a block clone.";
    };
    fileSystem = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      readOnly = true;
      internal = true;
      description = "The mount's fileSystems entry (the VM test hands it to virtualisation.fileSystems, which replaces fileSystems there).";
      default = {
        device = "${cfg.server}:${cfg.export}";
        fsType = "nfs";
        options = [
          "nfsvers=4.2"
          "rsize=1048576"
          "wsize=1048576"
          "nconnect=4"
          "soft"
          "timeo=50" # 5 s
          "retrans=2"
          "noatime"
          # the server's own mount flags do not hold here
          "nosuid"
          "nodev"
          "nofail"
          "_netdev"
          "x-systemd.mount-timeout=30s"
        ];
      };
    };
    unit = lib.mkOption {
      type = lib.types.str;
      default = mountUnit;
      readOnly = true;
      description = "The mount's unit (for ./default.nix's ordering).";
    };
  };

  config = lib.mkIf cfg.enable {
    boot.supportedFilesystems.nfs = true;

    fileSystems.${cfg.mountPoint} = cfg.fileSystem;

    # Before the container binds it: an unmounted mountpoint is root's,
    # 0755, on som's own disk, so nothing in the container writes there.
    systemd.services.webtor-vault-mountpoint = {
      description = "Webtor vault: no dead share, and no writes while unmounted";
      after = [ mountUnit ];
      path = [
        pkgs.util-linux
        pkgs.coreutils
      ];
      # not RemainAfterExit: again before each start of Webtor
      serviceConfig.Type = "oneshot";
      # Webtor waits for this unit. Only the stat below asks the server (45 s
      # at most); the rest is local, slow at most on a busy boot.
      serviceConfig.TimeoutStartSec = "5min";
      # stopped by a switch it would take Webtor down for the whole switch
      stopIfChanged = false;
      # bam went away while its share was mounted: podman asks each volume for
      # its mount flags (statfs), gets an I/O error and does not start (som
      # 2026-12-31: 402 failed starts in 2 h, and what is ordered after Webtor
      # waited as long). webtor-vault-remount brings the share back.
      script = ''
        if ${isMounted} &&
          ! timeout -k 5 40 stat -f ${lib.escapeShellArg cfg.mountPoint} >/dev/null; then
          echo "webtor-vault: ${cfg.server}:${cfg.export} does not answer: detached until it does" >&2
          # a failure here must not hold Webtor back: podman tries for itself
          umount -l ${lib.escapeShellArg cfg.mountPoint} || true
        fi
        if ${isMounted}; then
          echo "webtor-vault: ${cfg.server}:${cfg.export} is mounted at ${cfg.mountPoint}"
        else
          install -d -o root -g root -m 0755 ${lib.escapeShellArg cfg.mountPoint} || true
          echo "webtor-vault: ${cfg.mountPoint} is NOT mounted; the vault cannot store or serve until it is" >&2
        fi
      '';
    };

    # bam was down at boot or went away: mount again once it answers.
    systemd.services.webtor-vault-remount = {
      description = "Webtor vault: mount the share again if it is missing";
      # not between that unit's look and its install, which would then change
      # the owner of the share itself
      after = [ "webtor-vault-mountpoint.service" ];
      path = [ config.systemd.package ];
      serviceConfig.Type = "oneshot";
      # the mount gives up after 30 s by itself (x-systemd.mount-timeout);
      # soon after a boot its job may first wait for the network
      serviceConfig.TimeoutStartSec = "15min";
      script = ''
        ${isMounted} || systemctl start ${lib.escapeShellArg mountUnit} || true
      '';
    };
    systemd.timers.webtor-vault-remount = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitInactiveSec = "1min";
      };
    };
  };
}
