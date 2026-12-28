# The `disk-health` command (./disk-health.py) with the tools it calls.
{
  lib,
  writeShellApplication,
  python3,
  smartmontools,
  util-linux,
  systemd,
  procps,
  # null on machines without ZFS
  zfs ? null,
}:
writeShellApplication {
  name = "disk-health";
  runtimeInputs = [
    smartmontools
    util-linux
    systemd
    procps
  ]
  ++ lib.optional (zfs != null) zfs;
  text = ''
    ${lib.optionalString (zfs != null) "export DISK_HEALTH_ZFS=1"}
    exec ${python3.interpreter} -P ${./disk-health.py} "$@"
  '';
}
