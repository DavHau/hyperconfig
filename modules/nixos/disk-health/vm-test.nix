# checks.x86_64-linux.disk-health-vm: a raidz pool of three disks and an NVMe
# disk outside it, the real units. One pool disk is taken offline, another
# pulled, the NVMe disk reset by the kernel and then pulled: the metrics must
# name each by its serial, and a scrub's result must arrive. SMART comes from
# QEMU's NVMe disk (it answers smartctl); SAS and SATA: ./test.nix.
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "disk-health";

  nodes.machine =
    { lib, ... }:
    {
      imports = [ ./default.nix ];
      networking.hostId = "9a3c51e8";
      boot.supportedFilesystems = [ "zfs" ];
      environment.systemPackages = [ pkgs.prometheus.cli ];
      virtualisation = {
        memorySize = 1536;
        emptyDiskImages = map (serial: {
          size = 256;
          driveConfig.deviceExtraOpts = { inherit serial; };
        }) [ "POOL1" "POOL2" "POOL3" ];
        qemu.options = [
          "-drive if=none,id=nv,format=raw,file=nvme.img"
          "-device nvme,serial=NVME1,drive=nv"
        ];
      };
      # The test starts the units itself.
      systemd.timers = lib.genAttrs [ "disk-health" "disk-health-smart" "disk-health-selftest" ] (_: {
        enable = false;
      });
    };

  testScript = ''
    import os, re

    def metrics(unit, file):
        machine.succeed(f"systemctl start {unit}.service")
        text = machine.succeed(f"cat /run/{unit}/{file}")
        machine.succeed(f"promtool check metrics < /run/{unit}/{file} || [ $? = 3 ]")  # 3 = style
        return text

    def fast():
        return metrics("disk-health", "disks.prom")

    def smart():
        return metrics("disk-health-smart", "smart.prom")

    def has(text, pattern):
        assert re.search("^" + pattern + "$", text, re.M), f"{pattern} not in\n{text}"

    with open(os.path.join(machine.state_dir, "nvme.img"), "wb") as f:
        f.truncate(256 << 20)
    machine.wait_for_unit("multi-user.target")
    machine.succeed(
        "udevadm settle",
        "zpool create tank raidz /dev/disk/by-id/virtio-POOL{1,2,3}",
        "dd if=/dev/urandom of=/tank/f bs=1M count=50",
    )

    with subtest("healthy"):
        s = smart()
        has(s, r'disk_smart_passed{serial="NVME1"} 1')
        has(s, r'disk_uncorrected_errors{serial="NVME1"} 0')
        f = fast()
        for i in (1, 2, 3):
            has(f, rf'zfs_vdev_state_code{{pool="tank",serial="POOL{i}",.*}} 0')
            has(f, rf'disk_info{{serial="POOL{i}",.*pool="tank"}} 1')
            has(f, rf'disk_io_reads_total{{serial="POOL{i}",pool="tank",type="virtual"}} [1-9]\d*')
        has(f, r'disk_present{serial="NVME1"} 1')
        has(f, r'disk_resets_24h{serial="NVME1"} 0')

    with subtest("disk that stops answering"):
        # The second write has to wait 33 s for the limit; the kernel aborts
        # it after 5 s and resets the disk after 10. QEMU stands still in that
        # reset until the limit lets the write through: no lower rate.
        machine.send_monitor_command("block_set_io_throttle nv 0 0 8000 0 0 0")
        machine.succeed(
            "echo 5000 > /sys/block/nvme0n1/queue/io_timeout",
            "systemd-run --unit=slow-write -p RemainAfterExit=yes"
            " dd if=/dev/zero of=/dev/nvme0n1 bs=256k count=4 oflag=direct",
        )
        machine.wait_until_succeeds("journalctl -k -g 'nvme0: .*reset controller'", timeout=120)
        machine.send_monitor_command("block_set_io_throttle nv 0 0 0 0 0 0")
        machine.wait_until_succeeds("systemctl show -p SubState slow-write | grep -x SubState=exited", timeout=60)
        f = fast()
        has(f, r'disk_resets_24h{serial="NVME1"} [1-9]\d*')
        has(f, r'disk_present{serial="NVME1"} 1')

    with subtest("scrub result"):
        machine.succeed("zpool scrub -w tank")
        f = fast()
        has(f, r'zfs_scrub_errors{pool="tank"} 0')
        ends = re.findall(r'zfs_scrub_last_end_timestamp_seconds{pool="tank"} (\d+)', f)
        assert len(ends) == 1, f
        end = int(ends[0])
        assert abs(end - int(machine.succeed("date +%s"))) < 120, end

    with subtest("disk taken offline"):
        machine.succeed("zpool offline tank virtio-POOL2")
        f = fast()
        has(f, r'zfs_vdev_state_code{pool="tank",serial="POOL2",.*} 3')
        has(f, r'zfs_vdev_state_code{pool="tank",serial="POOL1",.*} 0')
        machine.succeed("zpool online tank virtio-POOL2", "zpool wait -t resilver tank")
        has(fast(), r'zfs_vdev_state_code{pool="tank",serial="POOL2",.*} 0')

    with subtest("disks pulled"):
        dev = machine.succeed("basename $(realpath /dev/disk/by-id/virtio-POOL3)").strip()
        machine.succeed(
            f"echo 1 > $(realpath /sys/block/{dev}/device/..)/remove",
            "echo 1 > /sys/class/nvme/nvme0/device/remove",
            "udevadm settle",
        )
        machine.execute("dd if=/dev/urandom of=/tank/g bs=1M count=20; zpool sync tank")
        f = fast()
        has(f, r'zfs_vdev_state_code{pool="tank",serial="POOL3",.*} [2-5]')
        has(f, r'disk_present{serial="POOL3"} 0')
        has(f, r'disk_present{serial="NVME1"} 0')
        smart()
        has(fast(), r'disk_present{serial="NVME1"} 0')
        machine.succeed("disk-health forget NVME1")
        assert "NVME1" not in fast()

    with subtest("self-test scheduler"):
        # Neither disk type here supports self-tests: it must cope.
        machine.succeed("systemctl start disk-health-selftest.service")
  '';
}
