# Who holds what in a ZFS pool, for the alert that names what fills it (./rule.nix).
#
# Per dataset what it holds itself (`referenced`), and for the root
# filesystem, which many services and agents share without a dataset quota,
# how much of it each owner (uid) holds; both from 1 GB up. `zfs userspace`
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
  # service runs. Only the header where / is not ZFS.
  owners = pkgs.writeShellScript "zfs-root-owners" ''
    set -euo pipefail
    echo "# TYPE zfs_root_owner_used_bytes gauge"
    read -r type ds < <(findmnt -n -o FSTYPE,SOURCE /)
    [ "$type" = zfs ] || exit 0
    zfs userspace -Hpn -o name,used "$ds" | while IFS=$'\t' read -r uid used; do
      if ! [[ $uid =~ ^[0-9]+$ && $used =~ ^[0-9]+$ ]] || ((used < 1000000000)); then continue; fi
      name=
      if ((uid < 61184 || uid > 65519)); then name=$(getent passwd "$uid" | cut -d: -f1 || true); fi
      printf 'zfs_root_owner_used_bytes{dataset="%s",owner="%s"} %s\n' "$ds" "''${name:-$uid}" "$used"
    done
  '';
in
{
  imports = [ ../textfile-metrics.nix ];

  config = lib.mkIf config.boot.zfs.enabled {
    hyper.textfileMetrics.zfs-growth = {
      unit = "zfs-growth-metrics";
      interval = "2min";
      keep = "zfs_dataset_referenced_bytes|zfs_root_owner_used_bytes";
      service = {
        description = "Write what each ZFS dataset and owner holds for Alloy";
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
