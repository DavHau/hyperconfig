# The vault's object storage for som's Webtor (./vault-remote.nix), the
# server's side: a dataset in bam's `vault` pool, exported by the existing
# NFSv4.2 export of /vault (../vault-nfs-server.nix, crossmnt, wg-vault
# /56 only). Off by default.
#
#   - `dataset` (default vault/webtor) at `mountPoint`: recordsize 1M (the
#     films are read sequentially; the 50 MiB parts of ./vault-remote.nix
#     are whole records, so versitygw's final assemble is a block clone:
#     seconds instead of a full copy, and no second copy on the POOL),
#     compression off (video does not compress), xattr=sa (versitygw keeps
#     etags and checksums in xattrs), com.sun:auto-snapshot=false, and a
#     `quota`: the pool is shared with Dave's media and the parquet archive
#     and was 85 % allocated on 2026-12-14 (902G free at dataset level).
#     The quota does count a cloned block once per copy (`used`), so while
#     a film of size S completes the dataset holds its parts AND the object:
#     size the quota as stored films + 2 x the largest film + margin.
#     Not backed up: bam runs no borg, and nothing else copies /vault.
#   - owner uid webtor (1227, ../vault-ids.nix), 0700: no vault principal
#     reads it, and som's container writes as that uid over NFS.
#   - orphan sweep (daily): versitygw leaves a multipart upload whose
#     CompleteMultipartUpload failed half-way (renamed to
#     <uploadId>.<etag>.inprogress, the rename back not done) behind for
#     good, and the vault then starts that film again from part 1 with a
#     new upload id instead of aborting the old one (worker.go, the
#     NoSuchUpload branch): on som on 2026-12-14 66G of such copies filled
#     the dataset. Removed here: .inprogress claims whose rename (the
#     directory's ctime) is older than a day, while a complete takes
#     seconds to minutes; and upload directories nothing was written to
#     for `staleUploadDays` (the vault resumes a live upload within
#     minutes; one this old is abandoned, and if not, the vault starts it
#     again from part 1). It runs as uid webtor, whose files they are.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.webtorVaultServer;
  uid = 1227; # webtor, ../vault-ids.nix
  # A directory that cannot be removed does not keep the others: the sweep
  # goes on and fails at its end.
  sweep = ''
    set -eu
    mp=${lib.escapeShellArg "${cfg.mountPoint}/.sgwtmp/multipart"}
    mountpoint -q ${lib.escapeShellArg cfg.mountPoint}
    [ -d "$mp" ] || exit 0
    failed=0
    remove() { # WHAT DIR
      echo "webtor-vault-sweep: $1 $(du -sh "$2" | cut -f1) ''${2#"$mp"/}"
      if ! rm -rf -- "$2"; then
        echo "webtor-vault-sweep: could not remove $2" >&2
        failed=1
      fi
    }
    # <sha256 of the key>/<uploadId>[.<etag>.inprogress]; uploads come and go
    # meanwhile (-ignore_readdir_race)
    while IFS= read -r -d "" d; do
      remove "orphaned completion" "$d"
    done < <(find "$mp" -ignore_readdir_race -mindepth 2 -maxdepth 2 -type d -name '*.inprogress' -cmin +1440 -print0)
    wait "$!" || failed=1
    while IFS= read -r -d "" d; do
      # newest part inside, not only the directory's own mtime
      if ! new=$(find "$d" -ignore_readdir_race -mindepth 1 -mtime -${toString cfg.staleUploadDays} -print -quit); then
        echo "webtor-vault-sweep: could not look into $d: left" >&2
        failed=1
      elif [ -z "$new" ]; then
        remove "abandoned upload" "$d"
      fi
    done < <(find "$mp" -ignore_readdir_race -mindepth 2 -maxdepth 2 -type d ! -name '*.inprogress' \
      -mtime +${toString cfg.staleUploadDays} -print0)
    wait "$!" || failed=1
    find "$mp" -ignore_readdir_race -mindepth 1 -maxdepth 1 -type d -empty -mmin +60 -delete || failed=1
    exit "$failed"
  '';
in
{
  options.hyper.webtorVaultServer = {
    enable = lib.mkEnableOption "the dataset that holds som's Webtor vault, exported over the vault NFS export";
    dataset = lib.mkOption {
      type = lib.types.str;
      default = "vault/webtor";
      description = "ZFS dataset (created if missing).";
    };
    mountPoint = lib.mkOption {
      type = lib.types.str;
      default = "/vault/webtor";
      description = "Its mountpoint below the exported /vault.";
    };
    quota = lib.mkOption {
      type = lib.types.strMatching "[0-9]+[KMGT]";
      # 181 GB stored on 2026-12-14 + 2 x an 80 GB remux + margin
      default = "500G";
      description = "ZFS quota: the stored films + 2 x the largest film (its parts and the assembled object both count while it completes) + margin. Never below the dataset's use (the unit fails then).";
    };
    staleUploadDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 7;
      description = "Upload directories with no write for this many days are removed by the sweep.";
    };
  };

  config = lib.mkIf cfg.enable {
    # One unit: create the dataset if missing, keep its properties, mount
    # it and set the owner of the mounted root (the empty mountpoint on
    # the XFS root stays root's 0755). Not a fileSystems entry: its
    # creation would have to be ordered before a mount unit that the
    # boot's local-fs pulls in early.
    systemd.services.webtor-vault-dataset = {
      description = "Webtor vault: ZFS dataset ${cfg.dataset} at ${cfg.mountPoint}";
      wantedBy = [ "multi-user.target" ];
      # the pool's import (../../../machines/bam/zfs.nix); a weak dep so a
      # failed import fails this unit, not the boot
      after = [
        "zfs-import-vault.service"
        "zfs-import.target"
        "zfs-mount.service"
      ];
      wants = [ "zfs-import-vault.service" ];
      path = [
        config.boot.zfs.package
        pkgs.coreutils
        pkgs.util-linux
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # nfs-server is ordered after this unit: a hung zfs/mount call must
        # not hold up the export of the pool's other datasets
        TimeoutStartSec = "2min";
      };
      script = ''
        set -eu
        ds=${lib.escapeShellArg cfg.dataset}
        mp=${lib.escapeShellArg cfg.mountPoint}
        if ! zfs list -H -o name "$ds" >/dev/null 2>&1; then
          zfs create -o mountpoint=legacy -o recordsize=1M -o compression=off \
            -o xattr=sa -o atime=off -o setuid=off -o devices=off -o exec=off \
            -o com.sun:auto-snapshot=false -o quota=${cfg.quota} "$ds"
        fi
        want=$(numfmt --from=iec ${cfg.quota})
        [ "$(zfs get -H -p -o value quota "$ds")" = "$want" ] || zfs set quota=${cfg.quota} "$ds"
        [ "$(zfs get -H -o value com.sun:auto-snapshot "$ds")" = false ] || zfs set com.sun:auto-snapshot=false "$ds"
        if ! mountpoint -q "$mp"; then
          install -d -o root -g root -m 0755 "$mp"
          mount -t zfs -o noatime,nosuid,nodev,noexec "$ds" "$mp"
        fi
        chown ${toString uid}:${toString uid} "$mp"
        chmod 0700 "$mp"
      '';
    };

    # nfsd after the dataset, but not bound to it: a failing vault/webtor
    # must not take the export of Dave's other datasets down. While it is
    # not mounted the export shows the empty mountpoint on the XFS root,
    # root's 0755, which uid webtor cannot write to.
    systemd.services.nfs-server = {
      after = [ "webtor-vault-dataset.service" ];
      wants = [ "webtor-vault-dataset.service" ];
    };

    systemd.services.webtor-vault-sweep = {
      description = "Webtor vault: remove orphaned multipart uploads";
      after = [ "webtor-vault-dataset.service" ];
      path = [
        pkgs.findutils
        pkgs.coreutils
        pkgs.util-linux
      ];
      serviceConfig = {
        Type = "oneshot";
        Nice = 19;
        IOSchedulingClass = "idle";
      };
      # not root: every path here is webtor's, a symlink in one would make
      # root delete elsewhere. setpriv, not User=: this host has no such
      # account, and systemd refuses a uid without one.
      script = ''
        exec setpriv --reuid=${toString uid} --regid=${toString uid} --clear-groups --no-new-privs -- \
          ${pkgs.writeShellScript "webtor-vault-sweep" sweep}
      '';
    };
    systemd.timers.webtor-vault-sweep = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "daily";
        RandomizedDelaySec = "1h";
        Persistent = true;
      };
    };
  };
}
