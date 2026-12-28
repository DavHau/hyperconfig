# Who holds what in a ZFS pool, for the alert that names what fills it (./rule.nix).
#
# Per dataset what it holds itself (`referenced`), and for the root
# filesystem, which many services and agents share without a dataset quota,
# and the other shared ones (`hyper.zfsGrowth.ownerDatasets`: /var/tmp), how
# much of it each owner (uid) holds; both from 1 GB up. `zfs userspace`
# reads ZFS' own accounting, no scan. Not in here: space that only snapshots
# or zvols hold.
#
# A unit of its own, not part of ../monitoring-zfs-pools.nix: if this fails,
# the pools' capacity metrics must go on.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # A uid without a name on this host (a container's) stays a number, and
  # so does systemd's DynamicUser range: those have a name only while their
  # service runs. / only where it is ZFS; a dataset that is missing (not
  # created yet) is left out, and so is one that can't be read: the alert then
  # names it as a dataset, the others are still written, and the unit fails.
  owners = pkgs.writeShellScript "zfs-root-owners" ''
    set -euo pipefail
    rm -f /run/zfs-growth/unreadable
    echo "# TYPE zfs_root_owner_used_bytes gauge"
    datasets=(${lib.escapeShellArgs config.hyper.zfsGrowth.ownerDatasets})
    read -r type root < <(findmnt -n -o FSTYPE,SOURCE /)
    [ "$type" != zfs ] || datasets+=("$root")
    for ds in "''${datasets[@]}"; do
      zfs list -H -o name "$ds" >/dev/null 2>&1 || continue
      # Not mounted: nobody writes there, and ZFS refuses to read one that was never written to.
      [ "$(zfs get -H -o value mounted "$ds")" != no ] || continue
      zfs userspace -Hpn -o name,used "$ds" | while IFS=$'\t' read -r uid used; do
        if ! [[ $uid =~ ^[0-9]+$ && $used =~ ^[0-9]+$ ]] || ((used < 1000000000)); then continue; fi
        name=
        if ((uid < 61184 || uid > 65519)); then name=$(getent passwd "$uid" | cut -d: -f1 || true); fi
        printf 'zfs_root_owner_used_bytes{dataset="%s",owner="%s"} %s\n' "$ds" "''${name:-$uid}" "$used"
      done || echo "$ds" >>/run/zfs-growth/unreadable
    done
  '';
in
{
  imports = [ ../textfile-metrics.nix ];

  options.hyper.zfsGrowth.ownerDatasets = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    description = "Datasets that many users share, besides the root filesystem: measured, and named by the alert, per owner.";
  };

  config = lib.mkIf config.boot.zfs.enabled {
    hyper.textfileMetrics.zfs-growth = {
      unit = "zfs-growth-metrics";
      interval = "2min";
      keep = "zfs_dataset_referenced_bytes|zfs_root_owner_used_bytes";
      service = {
        description = "Write what each ZFS dataset and owner holds for Alloy";
        # After the files are in place, so only the failure alert is added.
        serviceConfig.ExecStartPost = pkgs.writeShellScript "zfs-growth-unreadable" ''
          [ ! -e /run/zfs-growth/unreadable ] || {
            echo "zfs userspace failed for: $(</run/zfs-growth/unreadable)" >&2
            exit 1
          }
        '';
        path = [
          config.boot.zfs.package
          pkgs.gawk
          pkgs.getent
          pkgs.util-linux
        ];
      };
      files = [
        {
          file = "referenced.prom";
          command = ''
            zfs list -Hp -t filesystem -o name,referenced | awk -F'\t' '
              BEGIN { print "# TYPE zfs_dataset_referenced_bytes gauge" }
              $2 >= 1e9 { printf "zfs_dataset_referenced_bytes{dataset=\"%s\"} %s\n", $1, $2 }'
          '';
        }
        {
          file = "owners.prom";
          command = "${owners}";
        }
      ];
    };
  };
}
