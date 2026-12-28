# VM test of ./hang.nix (check self-heal-hang). The data disk writes 4 MB/s
# (qemu throttle) and is encrypted, like vit's. Scaled down: 60 s limit,
# 16 MiB of unwritten data (vit: 600 s, 512 MiB).
#   (a) tuned's 40 % of the RAM doesn't replace the bound;
#   (b) a sync behind busy writers ends well below the limit;
#   (c) a disk that answers nothing: panic, and the next boot reports it,
#       the one after that doesn't.
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "self-heal-hang";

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
        emptyDiskImages = [
          {
            size = 4096;
            driveConfig.driveExtraOpts."throttling.bps-write" = "4000000";
          }
        ];
      };
      boot.loader.systemd-boot.enable = true;
      boot.loader.efi.canTouchEfiVariables = true;
      environment.systemPackages = [
        pkgs.cryptsetup
        pkgs.lvm2
      ];
      services.tuned.enable = true;
      hyper.selfHeal = {
        enable = true;
        deployGuard.enable = false;
        bootCounting.enable = false;
        anchors = [ ];
        hang = {
          enable = true;
          timeout = 60;
          dirtyBytes = 16 * 1024 * 1024;
        };
      };
      # over the test instrumentation's own limit
      boot.kernel.sysctl."kernel.hung_task_timeout_secs" = lib.mkForce 60;
    };

  testScript = ''
    import datetime
    import time

    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("tuned.service")

    with subtest("tuned keeps the bound"):
        machine.succeed("tuned-adm profile throughput-performance")
        machine.succeed("tuned-adm active | grep -q throughput-performance")
        # the shipped profile is still in force below ours
        assert machine.succeed("sysctl -n vm.swappiness").strip() == "10"
        dirty = machine.succeed("sysctl -n vm.dirty_bytes vm.dirty_background_bytes").split()
        assert dirty == ["16777216", "4194304"], dirty

    machine.succeed(
        "echo -n key > /tmp/key",
        "cryptsetup luksFormat -q --pbkdf pbkdf2 --pbkdf-force-iterations 1000 /dev/vdb /tmp/key",
        "cryptsetup open --key-file /tmp/key /dev/vdb data",
        "mkfs.ext4 -q -E lazy_itable_init=0,lazy_journal_init=0 /dev/mapper/data",
        "mkdir -p /data && mount /dev/mapper/data /data",
    )
    boot1 = machine.succeed("cat /proc/sys/kernel/random/boot_id").strip()

    with subtest("a sync on a slow, busy disk is no hang"):
        for n in "w1", "w2":
            machine.succeed(f"systemd-run --unit={n} dd if=/dev/zero of=/data/{n} bs=1M count=1800")
        time.sleep(10)
        start = time.monotonic()
        machine.succeed("sync -f /data", timeout=datetime.timedelta(seconds=300))
        took = time.monotonic() - start
        print(f"sync took {took:.1f} s")
        assert machine.succeed("cat /proc/sys/kernel/random/boot_id").strip() == boot1
        machine.succeed("systemctl is-active w1 w2")
        assert took < 40, f"{took:.1f} s of a limit of 60 s"
        machine.succeed("systemctl stop w1 w2")

    with subtest("a disk that answers nothing: panic"):
        machine.succeed("dmsetup suspend --noflush --nolockfs data")
        machine.succeed("systemd-run --unit=expect-hang sh -c 'echo x > /data/x; sync -f /data'")
        machine.connected = False
        machine.wait_for_shutdown(timeout=datetime.timedelta(seconds=240))

    with subtest("the next boot reports it"):
        machine.start()
        machine.wait_for_unit("selfheal-boot.service")
        print(machine.succeed("cat /run/selfheal/panic.prom"))
        machine.succeed(
            "grep -q '^selfheal_boot_after_panic_timestamp_seconds{reason=\"hung_task: blocked tasks\"} ' /run/selfheal/panic.prom"
        )
        machine.shutdown()
        machine.start()
        machine.wait_for_unit("selfheal-boot.service")
        machine.succeed("test -s /run/selfheal/panic.prom")
        machine.fail("grep -q reason= /run/selfheal/panic.prom")
  '';
}
