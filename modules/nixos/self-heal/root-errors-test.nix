# VM test of ./root-errors.nix (checks self-heal-root-errors and, with
# rootFs = "xfs", self-heal-root-errors-xfs). The root is ext4 on LUKS, like
# vit's, or XFS without LUKS beside a raidz2 pool `vault`, like bam's, over a
# dm device whose table is swapped for one that fails every request.
# kernel.panic is forced to 0: the watcher has to set it.
#   (a) errors on the root disk: the VM restarts, synced data is there and
#       the next boot reports why;
#   (b) again in that boot: no restart before retryAfter, then one;
#   (c) (ext4 only, like (d)) after a boot that ended cleanly it acts at once again;
#   (d) `selfheal hold` keeps the machine up; restart without sysrq (cm-pi's
#       kernel has none), and only after
#       peerWait while the Tang peer is silent.
# XFS first: the boot doesn't wait for a pool that can't be imported; the
# pool loses one disk, then too many (suspended): no restart; then (a) with
# the pool still suspended, and (b) with one of its disks gone for good.
{
  pkgs,
  rootFs ? "ext4",
}:
let
  xfs = rootFs == "xfs";
  # the import of a pool with a missing disk takes 60 s
  retryAfter = if xfs then 300 else 150;
in
pkgs.testers.runNixOSTest {
  name = "self-heal-root-errors" + pkgs.lib.optionalString xfs "-xfs";

  nodes.machine =
    { lib, pkgs, ... }:
    {
      imports = [ ./default.nix ] ++ lib.optional xfs ../zfs-mount-guard;
      virtualisation = {
        memorySize = 2048;
        cores = 4;
        # efi-pstore keeps the panic across the reboot
        useBootLoader = true;
        useEFIBoot = true;
        # the root below starts empty
        mountHostNixStore = true;
        emptyDiskImages = [ 2048 ] ++ lib.optional xfs 1024;
        fileSystems."/" = lib.mkForce {
          device = "/dev/mapper/root";
          fsType = rootFs;
        };
        # as in machines/bam/zfs.nix
        fileSystems."/vault/data" = lib.mkIf xfs {
          device = "vault/data";
          fsType = "zfs";
          options = [ "nofail" ];
        };
      };
      boot.loader.systemd-boot.enable = true;
      boot.loader.efi.canTouchEfiVariables = true;
      environment.systemPackages = [ pkgs.lvm2 ];
      boot.supportedFilesystems.zfs = xfs;
      boot.zfs.extraPools = lib.optional xfs "vault";
      boot.zfs.requestEncryptionCredentials = [ "vault" ];
      services.openssh.enable = true;
      boot.zfs.devNodes = lib.mkIf xfs "/dev/mapper";
      networking.hostId = "b411ca35";
      systemd.services.zfs-import-vault = lib.mkIf xfs { wantedBy = [ "zfs.target" ]; };
      boot.kernel.sysctl."kernel.panic" = lib.mkForce 0;
      boot.initrd = {
        kernelModules = [
          "dm_mod"
          "dm_crypt"
        ];
        luks.forceLuksSupportInInitrd = true;
        services.lvm.enable = true;
        systemd = {
          extraBin = {
            cryptsetup = "${pkgs.cryptsetup}/bin/cryptsetup";
            dmsetup = "${pkgs.lvm2.bin}/bin/dmsetup";
            blockdev = "${pkgs.util-linux}/bin/blockdev";
            mke2fs = "${pkgs.e2fsprogs}/bin/mke2fs";
            mkfs-xfs = "${pkgs.xfsprogs}/bin/mkfs.xfs";
            blkid = "${pkgs.util-linux}/bin/blkid";
          };
          services.test-root = {
            requiredBy = [ "initrd-root-device.target" ];
            before = [
              "initrd-root-device.target"
              "systemd-fsck-root.service"
              "sysroot.mount"
            ];
            after = [
              "systemd-udevd.service"
              "systemd-modules-load.service"
            ];
            unitConfig.DefaultDependencies = false;
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
            };
            script = ''
              for _ in $(seq 300); do [ -b /dev/vdb ] && break; sleep 0.1; done
              echo "0 $(blockdev --getsz /dev/vdb) linear /dev/vdb 0" | dmsetup create disk
            ''
            + lib.optionalString xfs ''
              for _ in $(seq 300); do [ -b /dev/vdc ] && break; sleep 0.1; done
              for i in 0 1 2 3; do
                echo "0 500000 linear /dev/vdc $((i * 500000))" | dmsetup create v$i
              done
              echo "0 $(blockdev --getsz /dev/vdb) linear /dev/mapper/disk 0" | dmsetup create root
              blkid /dev/mapper/root || mkfs-xfs -q /dev/mapper/root
            ''
            + lib.optionalString (!xfs) ''
              echo -n key > /tmp-key
              new=
              cryptsetup isLuks /dev/mapper/disk || {
                new=1
                cryptsetup luksFormat -q --pbkdf pbkdf2 --pbkdf-force-iterations 1000 /dev/mapper/disk /tmp-key
              }
              cryptsetup open --key-file /tmp-key /dev/mapper/disk root
              [ -z "$new" ] || mke2fs -q -t ext4 -O has_journal -E lazy_itable_init=0,lazy_journal_init=0 /dev/mapper/root
            '';
          };
        };
      };
      # stands in for the peer that unlocks the disk, at a link-local address
      # with an interface like vit's
      systemd.services.tang-peer = {
        wantedBy = [ "multi-user.target" ];
        before = [ "selfheal-root-watch.service" ];
        serviceConfig.ExecStartPre = "${pkgs.iproute2}/bin/ip -6 addr replace fe80::7/64 dev lo nodad";
        serviceConfig.ExecStart = "${pkgs.socat}/bin/socat -d -d TCP6-LISTEN:7654,fork,reuseaddr OPEN:/dev/null";
      };
      hyper = lib.optionalAttrs xfs {
        # as on bam; without it sshd waits for the import
        zfsMountGuard.legacyOnly = true;
      }
      // {
        selfHeal = {
          bootHealth.tangPeers = [
            {
              address = "fe80::7";
              dev = "lo";
            }
          ];
          enable = true;
          deployGuard.enable = false;
          bootCounting.enable = false;
          watchdog.enable = false;
          anchors = [ ];
          rootErrors = {
            grace = 3;
            peerWait = 40;
            inherit retryAfter;
          };
        };
      };
    };

  testScript = ''
    import datetime
    import time

    def sec(n):
        return datetime.timedelta(seconds=n)

    def break_disk():
        """Every request of the root disk fails from here on. No command runs
        in the VM after this: it might need the disk. A service keeps writing,
        with nothing but shell builtins."""
        machine.succeed(
            "mkfifo /run/never",
            "echo \"0 $(blockdev --getsz /dev/vdb) error\" > /run/table",
            "systemd-run --unit=expect-fail-writer bash -c 'exec 3<>/run/never; while :; do echo x > /var/x; read -t 1 -u 3; done'",
            "dmsetup suspend --nolockfs --noflush disk; dmsetup load disk /run/table; dmsetup resume disk",
        )
        return time.monotonic()

    def says(text, within=60):
        machine.wait_for_console_text(text, timeout=sec(within))

    def boot(limit):
        machine.start()
        machine.wait_for_unit("selfheal-root-watch.service")
        env = machine.succeed("cat /run/selfheal/root-watch.env").strip()
        assert env == f"NOT_BEFORE={limit}", env

    def restarts(within):
        machine.connected = False
        machine.wait_for_shutdown(timeout=sec(within))

    def uptime():
        return float(machine.succeed("cat /proc/uptime").split()[0])

    waiting = "selfheal: ${rootFs} stopped the root file system; no restart now"
    no_peer = "selfheal: ${rootFs} stopped the root file system; no restart while no Tang peer answers"

    def fail_pool_disk(i):
        machine.succeed(
            f"echo '0 500000 error' > /run/v{i}",
            f"dmsetup suspend --nolockfs --noflush v{i}; dmsetup load v{i} /run/v{i}; dmsetup resume v{i}",
        )

    if "${rootFs}" == "xfs":
        with subtest("a pool fault doesn't restart a machine whose root is fine"):
            boot(0)
            # no pool yet: its import is still trying
            machine.wait_for_unit("sshd.service", timeout=sec(20))
            state = machine.succeed("systemctl show -p ActiveState --value zfs-import-vault").strip()
            assert state == "activating", state
            machine.wait_until_succeeds("systemctl is-failed zfs-import-vault", timeout=sec(120))
            machine.succeed(
                "head -c 32 /dev/urandom > /var/vault-key",
                "zpool create -o failmode=wait -O encryption=on -O keyformat=raw -O keylocation=file:///var/vault-key -O mountpoint=none vault raidz2 /dev/mapper/v0 /dev/mapper/v1 /dev/mapper/v2 /dev/mapper/v3",
                "zfs create -o mountpoint=legacy vault/data && systemctl start vault-data.mount",
                "echo kept > /vault/data/kept; zpool sync vault",
            )
            boot_id = machine.succeed("cat /proc/sys/kernel/random/boot_id")
            fail_pool_disk(1)
            machine.succeed("echo x > /vault/data/x; zpool sync vault")
            machine.wait_until_succeeds("zpool list -H -o health vault | grep -qx DEGRADED", timeout=sec(60))
            for i in 2, 3:
                fail_pool_disk(i)
            machine.succeed("systemd-run --unit=expect-fail-pool-writer -p Environment=PATH=/run/current-system/sw/bin sh -c 'echo y > /vault/data/y; sync -f /vault/data'")
            machine.wait_until_succeeds("grep -qx SUSPENDED /proc/spl/kstat/zfs/vault/state", timeout=sec(90))
            time.sleep(1)
            machine.succeed("timeout 45 sh -c 'while :; do sleep 1; done' || true")
            print("pool writer:", machine.succeed("ps -eo stat,wchan:30,args | grep '[v]ault/data' || true"))
            # it waits, without an error
            machine.succeed("systemctl is-active expect-fail-pool-writer")
            assert machine.succeed("cat /proc/sys/kernel/random/boot_id") == boot_id
            machine.succeed("echo root-fine > /var/x; sync -f /var; systemctl is-active selfheal-root-watch")
            machine.fail("dmesg | grep 'selfheal: '")
            # one disk doesn't come back after the restart
            machine.succeed("dd if=/dev/zero of=/dev/vdc bs=512 seek=500000 count=500000 oflag=direct")

    with subtest("(a) root disk returns errors: restart"):
        if "${rootFs}" != "xfs":
            boot(0)
        machine.succeed("findmnt -no SOURCE,FSTYPE / | grep -q '/dev/mapper/root *${rootFs}'")
        ${pkgs.lib.optionalString (!xfs) ''machine.succeed("dumpe2fs -h /dev/mapper/root | grep -q has_journal")''}
        machine.succeed("echo kept > /var/kept; sync -f /var")
        break_disk()
        restarts(90)

    with subtest("(b) reported; the next boot waits for retryAfter"):
        boot(${toString retryAfter})
        assert machine.succeed("cat /var/kept").strip() == "kept"
        if "${rootFs}" == "xfs":
            # unattended: the pool comes back too, without the lost disk
            machine.wait_until_succeeds("grep -qx kept /vault/data/kept", timeout=sec(150))
            machine.succeed("zpool list -H -o health vault | grep -qx DEGRADED")
        machine.wait_for_unit("selfheal-boot.service")
        print(machine.succeed("cat /run/selfheal/panic.prom"))
        machine.succeed("grep -q 'reason=\"root file system stopped after errors\"' /run/selfheal/panic.prom")
        # it can run without the disk: locked in RAM
        machine.succeed("grep -qE 'VmLck:\\s+[1-9]' /proc/$(systemctl show -p MainPID --value selfheal-root-watch)/status")
        started = time.monotonic() - uptime()
        break_disk()
        says(waiting)
        restarts(${toString (retryAfter + 90)})
        up = time.monotonic() - started
        print(f"restart at {up:.0f} s of uptime")
        # and grace + kernel.panic; the VM's own end adds to it
        assert up >= ${toString (retryAfter + 13)}, up

  ''
  + pkgs.lib.optionalString (!xfs) ''
    with subtest("(c) a clean end lifts the limit; (d) hold"):
        boot(${toString retryAfter})
        machine.shutdown()
        boot(0)
        asked = "journalctl -b -u tang-peer -o cat | grep -c 'accepting connection'"
        machine.wait_until_succeeds(asked, timeout=sec(30))
        before = int(machine.succeed(asked))
        machine.succeed(
            "mkdir -p /run/systemd/system/selfheal-root-watch.service.d",
            "printf '[Service]\nInaccessiblePaths=/proc/sysrq-trigger\n' > /run/systemd/system/selfheal-root-watch.service.d/t.conf",
            "systemctl daemon-reload && systemctl restart selfheal-root-watch",
            "grep -qx NOT_BEFORE=0 /run/selfheal/root-watch.env",
        )
        # it asks the peer as soon as it runs; from then on the peer is known
        machine.wait_until_succeeds(f"test $({asked}) -gt {before}", timeout=sec(30))
        machine.succeed("systemctl stop tang-peer", "echo $(($(date +%s) + 20)) > /run/selfheal-hold")
        broken = break_disk()
        says(waiting)
        says(no_peer)
        restarts(120)
        took = time.monotonic() - broken
        print(f"restart {took:.0f} s after the failure")
        assert took >= 40, took
  '';
}
