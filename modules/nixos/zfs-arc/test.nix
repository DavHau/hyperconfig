# The ZFS cache keeps its floor (./default.nix) under a job that takes more
# memory than the machine has, in each of three rounds, and the job still ends
# by itself, swapped, not killed. Each round starts without the floor: there
# the same job must push the cache far below it at least once (how far varies
# a lot), else the other half would prove nothing.
{ pkgs }:
let
  py = "${pkgs.python3}/bin/python3";
  floor = 384;
  # Fills <MiB> with pages that don't compress, then goes over them twice.
  job = pkgs.writeText "job.py" ''
    import os, sys
    parts = [bytearray(os.urandom(1 << 20)) for _ in range(int(sys.argv[1]))]
    for _ in range(2):
        for b in parts:
            for i in range(0, len(b), 4096):
                b[i] = (b[i] + 1) & 255
    open("/run/job-done", "w").write("done")
  '';
in
pkgs.testers.runNixOSTest {
  name = "zfs-arc";
  globalTimeout = 1800;

  nodes.machine =
    { lib, ... }:
    {
      imports = [ ./default.nix ];
      networking.hostId = "9a3c51e8";
      boot.supportedFilesystems = [ "zfs" ];
      boot.kernel.sysctl = {
        # The test VM panics on any OOM by default.
        "vm.panic_on_oom" = lib.mkForce 0;
        # The kernel asks the caches first, swap last: the hardest case for
        # the floor, and without it the cache falls every time. At 60 it
        # depends on the moment which of the two gives.
        "vm.swappiness" = lib.mkForce 1;
      };
      hyper.zfsArcMax = 768 * 1024 * 1024;
      hyper.zfsArcMin = floor * 1024 * 1024;
      virtualisation = {
        memorySize = 2048;
        cores = 2;
        emptyDiskImages = [
          2048
          {
            size = 3072;
            driveConfig.deviceExtraOpts.serial = "swap";
          }
        ];
      };
    };

  testScript = ''
    import time

    PARAM = "/sys/module/zfs/parameters/zfs_arc_min"
    SWAP = "/dev/disk/by-id/virtio-swap"
    FLOOR = ${toString floor} << 20

    def arc(key):
        return int(machine.succeed(f"awk '$1 == \"{key}\" {{print $3}}' /proc/spl/kstat/zfs/arcstats"))

    def ooms():
        return int(machine.succeed("awk '$1 == \"oom_kill\" {print $2}' /proc/vmstat"))

    def lowest_under_the_job(name):
        # every run starts alike: nothing in swap, the cache full
        machine.succeed(f"swapoff -a; swapon {SWAP}")
        deadline = time.monotonic() + 120
        while arc("size") < 1.5 * FLOOR:
            assert time.monotonic() < deadline, f"the cache did not fill: {arc('size') >> 20} MiB"
            machine.succeed("cat /tank/store > /dev/null")
        before = ooms()
        machine.succeed("rm -f /run/job-done; systemd-run --collect --unit=job ${py} ${job} 1900")
        low = arc("size")
        deadline = time.monotonic() + 300
        while machine.execute("systemctl is-active -q job")[0] == 0:
            assert time.monotonic() < deadline, "the job does not end"
            low = min(low, arc("size"))
            time.sleep(0.2)
        machine.succeed("test -e /run/job-done")
        assert ooms() == before, "something was killed for memory"
        print(f"RESULT {name}: lowest cache {low >> 20} MiB, floor {FLOOR >> 20} MiB")
        return low

    machine.wait_for_unit("multi-user.target")
    machine.succeed(
        f"mkswap {SWAP} && swapon {SWAP}",
        "zpool create -O compression=off tank /dev/vdb",
        "dd if=/dev/urandom of=/tank/store bs=1M count=700",
        "sync",
    )

    with subtest("both bounds are in force"):
        machine.succeed("systemctl is-active zfs-arc")
        assert (arc("c_min"), arc("c_max")) == (FLOOR, 768 << 20), (arc("c_min"), arc("c_max"))

    without = []
    for i in (1, 2, 3):
        with subtest(f"round {i}: the job without the floor"):
            machine.succeed(f"echo {64 << 20} > {PARAM}")
            assert arc("c_min") == 64 << 20
            without.append(lowest_under_the_job(f"without {i}"))

        with subtest(f"round {i}: with it, back by a restart of the unit (a switch), the cache stays"):
            machine.succeed("systemctl restart zfs-arc")
            assert arc("c_min") == FLOOR
            # a little below: the size swings around its target
            assert lowest_under_the_job(f"with {i}") > 0.9 * FLOOR

    with subtest("without the floor the job empties the cache"):
        assert min(without) < 0.6 * FLOOR, without

    with subtest("a bound that ZFS ignores fails the unit"):
        # its script with a min above max
        machine.succeed(
            "systemctl cat zfs-arc | sed -n 's/^ExecStart=//p' | xargs cat | sed 's/${toString (floor * 1024 * 1024)}/${toString (900 * 1024 * 1024)}/g' > /run/bad"
        )
        out = machine.fail("bash -e /run/bad 2>&1")
        assert "ZFS did not take c_min" in out, out
        assert arc("c_min") == FLOOR
  '';
}
