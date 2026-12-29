/*
  Bounds of the ZFS cache (ARC), which lives outside the page cache and in no
  cgroup.

  zfsArcMax: unbounded it grows to nearly all of RAM and gives it back only
  under pressure, which shows up as "used" memory and squeezes everything
  else.

  zfsArcMin: below it the cache gives nothing back. Without it (ZFS' own
  floor is 1/32 of RAM) one job that takes memory fast empties the cache
  within a minute, for every service of the host: they read the same records
  from disk again and again until it has grown back. The floor holds against
  every consumer (agents' jobs, containers, nix builds); what doesn't fit
  goes to swap. It is not free: that much RAM is never there for programs, so
  keep it well below what they leave at their peak, and have swap.

  The kernel parameters set both at module load (every boot). The oneshot
  writes the same values into the loaded module, so a switch applies new ones
  without a reboot (they are in the unit's script, so a changed value changes
  the unit and the switch restarts it). ZFS takes a value as it is or ignores
  it (min above max, max above RAM) with a line in the kernel log only, hence
  the order and the look at what took effect. Back to null: the running
  module keeps the old value until the next boot. Test: ./test.nix.
*/
{
  config,
  lib,
  ...
}:
let
  max = config.hyper.zfsArcMax;
  min = config.hyper.zfsArcMin;
  params = "/sys/module/zfs/parameters";
  bytes = lib.types.nullOr lib.types.ints.positive;
  want = lib.optional (max != null) "c_max ${toString max}" ++ lib.optional (min != null) "c_min ${toString min}";
in
{
  options.hyper.zfsArcMax = lib.mkOption {
    type = bytes;
    default = null;
    example = 8589934592;
    description = "zfs_arc_max in bytes, at boot and on the running system.";
  };
  options.hyper.zfsArcMin = lib.mkOption {
    type = bytes;
    default = null;
    example = 4294967296;
    description = "zfs_arc_min in bytes (what the cache keeps under memory pressure), at boot and on the running system.";
  };

  config = lib.mkIf (max != null || min != null) {
    assertions = [
      {
        assertion = min == null || (max != null && min < max);
        message = "hyper.zfsArcMin needs a larger hyper.zfsArcMax (ZFS would ignore it).";
      }
    ];

    boot.kernelParams =
      lib.optional (max != null) "zfs.zfs_arc_max=${toString max}"
      ++ lib.optional (min != null) "zfs.zfs_arc_min=${toString min}";

    systemd.services.zfs-arc = {
      description = "Set the bounds of the ZFS cache";
      wantedBy = [ "multi-user.target" ];
      after = [ "zfs-import.target" ];
      unitConfig.ConditionPathExists = "${params}/zfs_arc_max";
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script =
        lib.optionalString (max != null) ''
          echo ${toString max} > ${params}/zfs_arc_max
        ''
        + lib.optionalString (min != null) ''
          echo ${toString min} > ${params}/zfs_arc_min
        ''
        + ''
          found=" "
          while read -r key _ value; do
            found="$found$key $value "
          done < /proc/spl/kstat/zfs/arcstats
          for want in ${lib.escapeShellArgs want}; do
            case $found in
              *" $want "*) ;;
              *) echo "ZFS did not take $want (see the kernel log)" >&2; exit 1 ;;
            esac
          done
        '';
    };
  };
}
