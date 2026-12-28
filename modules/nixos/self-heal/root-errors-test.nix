# VM test of ./root-errors.nix (check self-heal-root-errors). The root is
# ext4 on LUKS, like vit's, over a dm device whose table is swapped for one
# that fails every request. kernel.panic is forced to 0: the watcher has to
# set it.
#   (a) errors on the root disk: the VM restarts, synced data is there and
#       the next boot reports why;
#   (b) again in that boot: no restart before retryAfter, then one;
#   (c) after a boot that ended cleanly it acts at once again;
#   (d) `selfheal hold` keeps the machine up; restart without sysrq (cm-pi's
#       kernel has none), and only after
#       peerWait while the Tang peer is silent.
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "self-heal-root-errors";

  nodes.machine =
    { lib, pkgs, ... }:
    {
      imports = [ ./default.nix ];
      virtualisation = {
        memorySize = 2048;
        cores = 4;
        # efi-pstore keeps the panic across the reboot
        useBootLoader = true;
        useEFIBoot = true;
        # the root below starts empty
        mountHostNixStore = true;
        emptyDiskImages = [ 2048 ];
        fileSystems."/" = lib.mkForce {
          device = "/dev/mapper/root";
          fsType = "ext4";
        };
      };
      boot.loader.systemd-boot.enable = true;
      boot.loader.efi.canTouchEfiVariables = true;
      environment.systemPackages = [ pkgs.lvm2 ];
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
      hyper.selfHeal = {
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
          retryAfter = 150;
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

    waiting = "selfheal: ext4 stopped the root file system; no restart now"
    no_peer = "selfheal: ext4 stopped the root file system; no restart while no Tang peer answers"

    with subtest("(a) root disk returns errors: restart"):
        boot(0)
        machine.succeed("findmnt -no SOURCE,FSTYPE / | grep -q '/dev/mapper/root *ext4'")
        machine.succeed("dumpe2fs -h /dev/mapper/root | grep -q has_journal")
        machine.succeed("echo kept > /var/kept; sync -f /var")
        break_disk()
        restarts(90)

    with subtest("(b) reported; the next boot waits for retryAfter"):
        boot(150)
        assert machine.succeed("cat /var/kept").strip() == "kept"
        machine.wait_for_unit("selfheal-boot.service")
        print(machine.succeed("cat /run/selfheal/panic.prom"))
        machine.succeed("grep -q 'reason=\"root file system stopped after errors\"' /run/selfheal/panic.prom")
        # it can run without the disk: locked in RAM
        machine.succeed("grep -qE 'VmLck:\\s+[1-9]' /proc/$(systemctl show -p MainPID --value selfheal-root-watch)/status")
        started = time.monotonic() - uptime()
        break_disk()
        says(waiting)
        restarts(240)
        up = time.monotonic() - started
        print(f"restart at {up:.0f} s of uptime")
        # 150 + grace + kernel.panic; the VM's own end adds to it
        assert up >= 163, up

    with subtest("(c) a clean end lifts the limit; (d) hold"):
        boot(150)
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
