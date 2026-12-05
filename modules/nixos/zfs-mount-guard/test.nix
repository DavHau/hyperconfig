# A data pool whose datasets have real (non-legacy) mountpoints, imported
# at boot by zfs-import-tank.service and mounted by zfs-mount.service, as
# nas' pool11. A switch that changes the ZFS units (a zfs/nixpkgs bump) and
# a sysinit unit (restarts sysinit-reactivation.target):
#   - `old`: with nas' former duplicate `fileSystems."/tank"` (zfsutil)
#     entry, the switch unmounts the pool and drops the live machine into
#     emergency.target (nas, Nov 2026);
#   - `fixed`: the pool only in boot.zfs.extraPools (./default.nix's rule)
#     survives the same switch with everything mounted, no emergency;
#   - migrating `old` -> fixed config with a LIVE switch stops tank.mount,
#     i.e. unmounts the pool (why nas must take the fix with `boot` +
#     reboot); booting the fixed config is the `fixed` node.
# The guard's assertion itself is checked by the flake's eval of the
# machines (the old nas config fails evaluation).
{ pkgs }:
let
  lib = pkgs.lib;

  common =
    { config, ... }:
    {
      options.test = {
        duplicateMount = lib.mkEnableOption "nas' former duplicate fileSystems entry";
        bumped = lib.mkEnableOption "a zfs bump: changed ZFS units and a changed sysinit unit";
      };
      imports = [ ./default.nix ];
      config = lib.mkMerge [
        {
          virtualisation.memorySize = 1024;
          virtualisation.emptyDiskImages = [ 512 ];
          boot.supportedFilesystems = [ "zfs" ];
          networking.hostId = "9a3c51e7";
          boot.zfs.devNodes = "/dev";
          boot.zfs.extraPools = [ "tank" ];

          # The pool, made once before its first import (as nas' pool11:
          # non-legacy mountpoints, a child dataset below).
          systemd.services.make-tank = {
            requiredBy = [ "zfs-import-tank.service" ];
            before = [ "zfs-import-tank.service" ];
            requires = [ "dev-vdb.device" ];
            after = [ "dev-vdb.device" ];
            unitConfig.DefaultDependencies = false;
            unitConfig.ConditionPathExists = "!/var/lib/tank-made";
            serviceConfig.Type = "oneshot";
            path = [ config.boot.zfs.package ];
            script = ''
              zpool create -O mountpoint=/tank tank /dev/vdb
              zfs create tank/data
              zfs create tank/data/deep
              zpool export tank
              mkdir -p /var/lib && touch /var/lib/tank-made
            '';
          };

          # A sysinit unit like systemd-tmpfiles-resetup: changed by the bump,
          # so the switch restarts sysinit-reactivation.target.
          systemd.services.sysinit-probe = {
            wantedBy = [ "sysinit.target" "sysinit-reactivation.target" ];
            before = [ "sysinit.target" "sysinit-reactivation.target" "shutdown.target" ];
            conflicts = [ "shutdown.target" ];
            unitConfig.DefaultDependencies = false;
            serviceConfig.Type = "oneshot";
            serviceConfig.RemainAfterExit = true;
            script = "echo sysinit-probe ${if config.test.bumped then "bumped" else "base"}";
          };

          specialisation.bumped.configuration.test.bumped = true;
        }
        (lib.mkIf config.test.bumped {
          systemd.services.zfs-import-tank.environment.BUMP = "1";
          systemd.services.zfs-mount.environment.BUMP = "1";
        })
        (lib.mkIf config.test.duplicateMount {
          # What nas had: a second mounter for a non-legacy dataset.
          # (qemu-vm.nix replaces fileSystems with virtualisation.fileSystems.)
          hyper.zfsMountGuard.enable = false;
          virtualisation.fileSystems."/tank" = {
            device = "tank";
            fsType = "zfs";
            options = [ "zfsutil" ];
          };
          specialisation.fixed.configuration = {
            test.duplicateMount = lib.mkForce false;
          };
        })
        (lib.mkIf config.test.bumped {
          # tank.mount and zfs-mount.service start together after the import
          # and race for /tank. On nas, `zfs mount -a` held the dataset while
          # pool11.mount ran: "zfs_mount_at() failed: mountpoint or dataset is
          # busy", exit 2, before /pool11 showed up in mountinfo, so systemd
          # failed the unit. In the VM the race is real (the busy error shows
          # up) but zfs's mount lands before systemd reaps the helper, and
          # systemd then counts the unit as mounted. To get nas' order every
          # time: mount(8)'s zfs helper (`zfs mount -a` uses libzfs, never
          # this) fails as on nas once zfs-mount.service runs, and that
          # service waits until an fstab tank.mount is under way. Only in the
          # bumped systems (the boots stay as on nas), on both nodes: without
          # an fstab entry (`fixed`) all of it is a no-op.
          systemd.services.zfs-mount.serviceConfig.ExecStartPre = pkgs.writeShellScript "wait-tank-mount" ''
            export PATH=${lib.makeBinPath [ config.systemd.package pkgs.coreutils pkgs.util-linux ]}
            systemctl cat tank.mount >/dev/null 2>&1 || exit 0
            timeout 30 ${pkgs.runtimeShell} -c 'until [ "$(systemctl show -P ActiveState tank.mount)" = activating ] || findmnt /tank >/dev/null; do sleep 0.1; done' || true
          '';
          environment.systemPackages = [
            (lib.hiPrio (
              pkgs.writeShellScriptBin "mount.zfs" ''
                for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
                  case $(${config.systemd.package}/bin/systemctl show -P ActiveState zfs-mount.service) in
                    activating|active)
                      echo "zfs_mount_at() failed: mountpoint or dataset is busy (zfs-mount.service holds it, as on nas)" >&2
                      exit 2 ;;
                  esac
                  ${pkgs.coreutils}/bin/sleep 0.1
                done
                exec ${config.boot.zfs.package}/bin/mount.zfs "$@"
              ''
            ))
          ];
        })
      ];
    };
in
pkgs.testers.runNixOSTest {
  name = "zfs-double-mount";

  nodes.old = {
    imports = [ common ];
    test.duplicateMount = true;
  };
  nodes.fixed = {
    imports = [ common ];
  };

  testScript = ''
    def boot_ok(m):
        m.wait_for_unit("multi-user.target")
        m.wait_for_unit("zfs-mount.service")
        m.succeed("findmnt -n -o SOURCE /tank | grep -qx tank")
        m.succeed("findmnt -n -o SOURCE /tank/data/deep | grep -qx tank/data/deep")

    def switch(m, spec):
        path = "/run/booted-system" + (f"/specialisation/{spec}" if spec else "")
        rc, out = m.execute(f"{path}/bin/switch-to-configuration switch 2>&1")
        print(out)
        return rc, out

    def emergency(m):
        return m.execute("systemctl is-active emergency.target")[0] == 0

    start_all()

    with subtest("fixed config: a bump switch keeps the pool mounted, no emergency"):
        boot_ok(fixed)
        fixed.succeed("touch /tank/data/deep/keep")
        rc, out = switch(fixed, "bumped")
        assert rc == 0, f"switch failed: {rc}"
        assert "zfs-import-tank.service" in out, "the bump must restart the import unit"
        assert "sysinit-reactivation.target" in out
        fixed.sleep(1)  # let OnFailure jobs queue, if any
        assert not emergency(fixed), "fixed config entered emergency mode"
        fixed.succeed("systemctl is-active multi-user.target local-fs.target")
        fixed.succeed("findmnt -n -o SOURCE /tank | grep -qx tank")
        fixed.succeed("test -e /tank/data/deep/keep")
        fixed.fail("journalctl -b | grep -q 'zfs_mount_at() failed'")
        fixed.succeed("test -z \"$(systemctl show -P FragmentPath tank.mount)\"")
        fixed.fail("test -e /etc/fstab && grep -q ' /tank ' /etc/fstab")

    with subtest("old config (duplicate fileSystems entry): the same switch unmounts and enters emergency"):
        boot_ok(old)
        old.succeed("systemctl show -P Requires tank.mount | grep -q zfs-import-tank.service")
        # As clan runs it: in its own unit. Emergency mode stops the test
        # driver's shell too (it hangs off sysinit.target), so watch the console.
        old.succeed(
            "systemd-run --no-block --unit=bump-switch"
            " /run/booted-system/specialisation/bumped/bin/switch-to-configuration switch"
        )
        old.wait_for_console_text("zfs_mount_at\\(\\) failed: mountpoint or dataset is busy", timeout=120)
        old.wait_for_console_text("Dependency failed for Local File Systems", timeout=60)
        old.wait_for_console_text("Reached target Emergency Mode", timeout=60)

    with subtest("migration old -> fixed by a live switch unmounts the pool"):
        old.crash()
        old.start()
        old.wait_for_console_text("Reached target Multi-User System", timeout=300)
        boot_ok(old)
        rc, out = old.execute("/run/booted-system/specialisation/fixed/bin/switch-to-configuration dry-activate 2>&1")
        print(out)
        assert "tank.mount" in out, "dry-activate must name tank.mount"
        rc, out = switch(old, "fixed")
        old.fail("findmnt /tank")
        assert not emergency(old)
        # What a live switch would need afterwards on nas.
        old.succeed("zfs mount -a")
        old.succeed("findmnt -n -o SOURCE /tank/data/deep | grep -qx tank/data/deep")
  '';
}
