# Forbid a second mounter for non-legacy ZFS datasets on pools imported in
# stage 2, and order zfs-mount.service after the fstab mounts of the rest.
#
# A dataset with a real mountpoint property (not `legacy`) is mounted by
# `zfs mount -a` (zfs-mount.service). A `fileSystems` entry for it
# (`options = [ "zfsutil" ]`) adds a second mounter, a systemd .mount unit:
#
# - On a data pool (imported by zfs-import-<pool>.service in stage 2),
#   nixpkgs makes that .mount unit Require the import unit. Any switch that
#   changes the import unit (a zfs/nixpkgs bump) stops it, which unmounts
#   the whole pool live; sysinit-reactivation.target then starts the mount
#   unit and zfs-mount.service concurrently, `zfs mount -a` wins, the .mount
#   fails with "zfs_mount_at() failed: mountpoint or dataset is busy", and
#   local-fs.target's OnFailure isolates emergency.target. That kept nas
#   dark for two weeks (Nov 2026). So such entries fail evaluation here:
#   import the pool with `boot.zfs.extraPools` and let its mountpoint
#   property mount it, or set the dataset's mountpoint to `legacy`.
# - On the root pool (imported in the initrd, no stage-2 import unit) the
#   non-boot entries disko generates (`/home/grmpf/bigfiles` on amy/som;
#   `/` and `/nix` mount in the initrd) are never stopped by a switch, but
#   at boot nothing ordered the .mount against zfs-mount.service: the same
#   race, at boot. zfs-mount is ordered after them, so `zfs mount -a` finds
#   them mounted and skips them.
#
# Tested by checks.zfs-double-mount (./test.nix).
#
# `legacyOnly` is for a machine whose datasets all have mountpoint=legacy
# (bam): zfs-mount.service mounts nothing there, but local-fs.target, and so
# sshd, waits for it and with it for the pool's import, which has no time
# limit. `nofail` on the mounts doesn't change that. Tested by
# checks.self-heal-root-errors-xfs.
{ config, lib, utils, ... }:
let
  zfsFs = lib.filter (fs: fs.fsType == "zfs") config.system.build.fileSystems;
  pool = fs: lib.head (lib.splitString "/" fs.device);
  rootPools = lib.unique (map pool (lib.filter utils.fsNeededForBoot zfsFs));
  # zfsutil = mount(8) must use the dataset's own (non-legacy) mountpoint.
  nonLegacy = lib.filter (fs: lib.elem "zfsutil" fs.options) zfsFs;
  onDataPool = lib.filter (fs: !(lib.elem (pool fs) rootPools)) nonLegacy;
  onRootPool = lib.filter (fs: lib.elem (pool fs) rootPools && !utils.fsNeededForBoot fs) nonLegacy;
in
{
  # Off only in the VM test that reproduces the old failure.
  options.hyper.zfsMountGuard.enable = lib.mkEnableOption "the ZFS double-mount guard" // {
    default = true;
  };
  options.hyper.zfsMountGuard.legacyOnly = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "Every ZFS dataset here has mountpoint=legacy: drop zfs-mount.service, so that local-fs.target and sshd don't wait for the pool's import. A dataset with a real mountpoint is then not mounted at boot.";
  };

  config = lib.mkIf (config.boot.zfs.enabled && config.hyper.zfsMountGuard.enable) {
    assertions = map (fs: {
      assertion = false;
      message = ''
        fileSystems."${fs.mountPoint}": ZFS dataset ${fs.device} on data pool ${pool fs} is
        mounted twice (zfsutil = non-legacy mountpoint, also mounted by zfs-mount.service).
        A switch that changes zfs-import-${pool fs} then unmounts it and can drop the
        machine into emergency mode. Drop the entry and add "${pool fs}" to
        boot.zfs.extraPools (not with hyper.zfsMountGuard.legacyOnly, which mounts
        nothing by itself), or set the dataset's mountpoint=legacy and drop "zfsutil".
        See modules/nixos/zfs-mount-guard/default.nix.
      '';
    }) onDataPool;

    systemd.services.zfs-mount = {
      enable = lib.mkIf config.hyper.zfsMountGuard.legacyOnly false;
      after = map (fs: "${utils.escapeSystemdPath fs.mountPoint}.mount") onRootPool;
    };
  };
}
