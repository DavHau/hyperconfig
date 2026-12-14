# Memory limits never stall the host (../../modules/container-slots.nix
# header). A slot with a memoryMax guard and the declared pressure kill,
# a batch cgroup inside it (as a project's own job slice) and a hog of 8
# processes that keep touching 64M each. A host probe (fixed work + short
# sleeps, in system.slice) measures latency, /proc/stat the host's system
# time. Each scenario prints a RESULT line:
#   baseline    no hog;
#   high-none   memory.high 256M on the batch cgroup, oomd off: the stall
#               (no kill, ever);
#   high-idle   the same with cpu.idle (weight only);
#   max-nooomd  memory.max 256M with swap allowed, oomd off: reclaim into
#               swap for as long as swap takes pages;
#   max-noswap  memory.max 256M + memory.swap.max 0: killed at once;
#   guard       (asserted) a guard above the working set: no swap while
#               the host has free RAM, system time as baseline;
#   max-oomd    (asserted) memory.max 256M with swap allowed and the
#               slot's pressure kill: oomd kills the batch cgroup within
#               ~30 s, the slot keeps running;
#   high-oomd   memory.high 256M with the pressure kill;
#   host-press  (asserted) host-wide pressure from outside the slot: the
#               slot's idle anon is swapped (not pinned by its limits).
{ pkgs, self }:
let
  inherit (pkgs) lib;
  common = import ../slots/common.nix { inherit pkgs; };
  py = "${pkgs.python3}/bin/python3";
  # <MiB per process> <processes> [idle: touch once, then sleep]
  hog = pkgs.writeText "hog.py" ''
    import os, sys, time
    n = int(sys.argv[1]) << 20
    for _ in range(int(sys.argv[2]) - 1):
        if os.fork() == 0:
            break
    b = bytearray(os.urandom(1024) * (n // 1024))
    while True:
        if len(sys.argv) > 3:
            time.sleep(3600)
        for i in range(0, n, 4096):
            b[i] = (b[i] + 1) & 255
  '';
  # p50/p99/max in ms of a fixed piece of work, repeated with short sleeps
  probe = pkgs.writeText "probe.py" ''
    import sys, time
    end = time.monotonic() + float(sys.argv[1])
    lat = []
    while time.monotonic() < end:
        t = time.monotonic()
        sum(range(20000))
        lat.append((time.monotonic() - t) * 1000)
        time.sleep(0.02)
    lat.sort()
    print(f"p50={lat[len(lat)//2]:.2f} p99={lat[int(len(lat)*0.99)]:.2f} max={lat[-1]:.2f} n={len(lat)}")
  '';
in
pkgs.testers.runNixOSTest {
  name = "hyperhermes-container-slots-memory";
  globalTimeout = 1500;

  nodes.host =
    { config, ... }:
    {
      imports = [
        common.slotHost
        self.nixosModules.container-slots
      ];
      virtualisation.memorySize = 3072;
      virtualisation.cores = 4;
      virtualisation.vlans = [ 1 ];
      # a swap disk (the test VM drops swapDevices), enabled in the script
      virtualisation.emptyDiskImages = [
        {
          size = 1024;
          driveConfig.deviceExtraOpts.serial = "swap";
        }
      ];
      # the test VM panics on any OOM (also a cgroup's) by default
      boot.kernel.sysctl."vm.panic_on_oom" = lib.mkForce 0;
      # as on som: zswap in front of the swap device
      boot.kernelParams = [ "zswap.enabled=1" ];
      networking.interfaces.eth1.ipv4.addresses = lib.mkForce [ ];
      networking.interfaces.eth1.ipv6.addresses = lib.mkForce [ ];
      systemd.network.networks."40-br0".address = [ "192.0.2.2/24" ];
      services.container-slots = {
        enable = true;
        uplink = "eth1";
        uplinkMac = common.uplinkMacOf config;
        lanIPv4 = "192.0.2.0/24";
        ipv6Prefix = "2001:db8:1:2";
        deployKeys = [ common.adminKey ];
        slots.hog = {
          id = 7;
          mode = "isolated";
          memoryMax = "1536M";
        };
      };
    };

  testScript = ''
    import time

    slot = "/sys/fs/cgroup/machine.slice/container@hog.service"
    batch = f"{slot}/payload/batch"
    results = []

    def stat():
        f = [int(x) for x in host.succeed("head -1 /proc/stat").split()[1:]]
        return f[2] + f[5] + f[6], sum(f)

    def hog_alive():
        return host.succeed(f"cat {batch}/cgroup.procs").strip() != ""

    def start_hog(mb=64, procs=8, idle=""):
        # as a project's job slice: cpu and memory controllers delegated
        host.succeed(f"echo '+cpu +memory' > {slot}/payload/cgroup.subtree_control")
        host.succeed(f"mkdir -p {batch}")
        host.succeed(
            f"setsid sh -c 'echo $$ > {batch}/cgroup.procs; exec ${py} ${hog} {mb} {procs} {idle}' >/dev/null 2>&1 &"
        )
        host.wait_until_succeeds(f"test $(wc -l < {batch}/cgroup.procs) -ge {procs}", timeout=30)

    def stop_hog():
        host.succeed(f"echo 1 > {batch}/cgroup.kill")
        host.wait_until_succeeds(f"test -z \"$(cat {batch}/cgroup.procs)\"", timeout=60)
        host.wait_until_succeeds(f"rmdir {batch}", timeout=30)

    def measure(name, secs=20):
        s0, t0 = stat()
        lat = host.succeed(f"${py} ${probe} {secs}").strip()
        s1, t1 = stat()
        sys_pct = 100.0 * (s1 - s0) / max(1, t1 - t0)
        swap = host.succeed(f"cat {batch}/memory.swap.peak 2>/dev/null || echo 0").strip()
        diag = host.execute(
            f"cat {batch}/memory.stat {batch}/memory.events 2>/dev/null; sed 's/^/slot_/' {slot}/memory.pressure"
            " | grep -E '^(anon|zswap|zswapped|pgscan|pgsteal|high|max|oom_kill|slot_full) ' | paste -sd' '"
        )[1].strip()
        print(f"DIAG {name}: {diag}")
        line = f"RESULT {name}: {lat} sys={sys_pct:.0f}% swap_peak={int(swap) >> 20}M"
        print(line)
        results.append(line)
        return lat, sys_pct, int(swap)

    def p99(lat):
        return float(lat.split("p99=")[1].split()[0])

    start_all()
    host.wait_for_unit("multi-user.target")
    host.wait_for_unit("container@hog.service")
    host.wait_for_unit("systemd-oomd.service")
    host.succeed("mkswap /dev/disk/by-id/virtio-swap && swapon /dev/disk/by-id/virtio-swap")
    print(host.succeed("swapon --show; free -m; cat /sys/module/zswap/parameters/enabled"))

    with subtest("the slot gets a guard, a CPU weight and oomd's pressure kill, no soft cap or quota"):
        props = host.succeed(
            "systemctl show container@hog.service -p MemoryMax -p MemoryHigh -p CPUWeight -p CPUQuotaPerSecUSec"
            " -p ManagedOOMMemoryPressure -p ManagedOOMMemoryPressureLimit"
        )
        for want in ["MemoryMax=1610612736", "MemoryHigh=infinity", "CPUWeight=50",
                     "CPUQuotaPerSecUSec=infinity", "ManagedOOMMemoryPressure=kill",
                     # 50 % of 2^32, as systemctl shows it
                     "ManagedOOMMemoryPressureLimit=2147483648"]:
            assert want in props, props
        assert "container@hog.service" in host.succeed("oomctl"), host.succeed("oomctl")
        host.succeed(f"grep -qw memory {slot}/payload/cgroup.subtree_control")

    with subtest("baseline"):
        base, base_sys, _ = measure("baseline")

    # the comparisons without oomd: the slot's pressure kill off at runtime
    host.succeed("systemctl set-property --runtime container@hog.service ManagedOOMMemoryPressure=auto")

    with subtest("memory.high below the working set: the stall mechanism"):
        start_hog()
        host.succeed(f"echo 256M > {batch}/memory.high")
        time.sleep(5)
        high_none = measure("high-none")
        stop_hog()

    with subtest("the same with cpu.idle on the batch cgroup (weight only)"):
        start_hog()
        host.succeed(f"echo 1 > {batch}/cpu.idle")
        host.succeed(f"echo 256M > {batch}/memory.high")
        time.sleep(5)
        high_idle = measure("high-idle")
        stop_hog()

    def until_dead(name, limit):
        # seconds until the batch cgroup is empty, or None (still alive)
        t = time.monotonic()
        while hog_alive():
            if time.monotonic() - t > limit:
                line = f"RESULT {name}: alive after {limit}s"
                print(line)
                results.append(line)
                return None
            time.sleep(1)
        d = time.monotonic() - t
        line = f"RESULT {name}: dead after {d:.0f}s"
        print(line)
        results.append(line)
        return d

    with subtest("at memory.max with swap allowed, no oomd: how long it thrashes"):
        start_hog()
        host.succeed(f"echo 1 > {batch}/memory.oom.group")
        host.succeed(f"echo 256M > {batch}/memory.max")
        time.sleep(5)
        if hog_alive():
            measure("max-nooomd", secs=15)
        until_dead("max-nooomd", 40)
        stop_hog()

    with subtest("at memory.max with memory.swap.max 0: killed at once"):
        host.succeed(f"mkdir -p {batch}")
        host.succeed(f"echo 0 > {batch}/memory.swap.max")
        host.succeed(f"echo 1 > {batch}/memory.oom.group")
        host.succeed(f"echo 256M > {batch}/memory.max")
        host.succeed(
            f"setsid sh -c 'echo $$ > {batch}/cgroup.procs; exec ${py} ${hog} 64 8' >/dev/null 2>&1 &"
        )
        until_dead("max-noswap", 30)
        stop_hog()

    # the slot's declared pressure kill again
    host.succeed("systemctl set-property --runtime container@hog.service ManagedOOMMemoryPressure=kill")
    host.wait_until_succeeds("oomctl | grep -q container@hog.service", timeout=30)

    with subtest("a guard above the working set: no swap while the host has RAM free"):
        start_hog()
        host.succeed(f"echo 1G > {batch}/memory.max")
        time.sleep(5)
        lat, sys_pct, swap = measure("guard")
        assert swap == 0, f"the guarded slot swapped {swap} bytes with the host's RAM free"
        assert hog_alive(), "the guarded hog was killed"
        assert sys_pct < base_sys + 15, (sys_pct, base_sys)
        stop_hog()

    with subtest("at its own memory.max with swap allowed: oomd kills it within ~30 s"):
        start_hog()
        host.succeed(f"echo 1 > {batch}/memory.oom.group")
        t = time.monotonic()
        host.succeed(f"echo 256M > {batch}/memory.max")
        lat, _, _ = measure("max-oomd", secs=15)
        until_dead("max-oomd (after the probe)", 45)
        d = time.monotonic() - t
        line = f"RESULT max-oomd: dead {d:.0f}s after reaching its max"
        print(line)
        results.append(line)
        assert not hog_alive(), "oomd did not kill the hog at its own max"
        assert d < 60, d
        # (the probe's latency barely moves on 4 vCPUs even at 96 % system
        # time; printed, not asserted: the bound is the kill)
        assert "container@hog.service/payload/batch" in host.succeed("journalctl -u systemd-oomd -o cat"), "oomd did not log the kill"
        host.succeed("systemctl is-active container@hog.service")
        stop_hog()

    with subtest("memory.high stall with the pressure kill (measured, not asserted)"):
        start_hog()
        host.succeed(f"echo 256M > {batch}/memory.high")
        until_dead("high-oomd", 60)
        stop_hog()

    with subtest("host-wide pressure: the slot's idle anon is swapped, not pinned"):
        start_hog(mb=64, procs=8, idle="idle")
        host.succeed(f"echo 1G > {batch}/memory.max")
        time.sleep(3)
        host.succeed("systemd-run --unit=host-hog ${py} ${hog} 256 8")
        host.wait_until_succeeds(f"test $(cat {batch}/memory.swap.current) -gt $((64 << 20))", timeout=90)
        swapped = int(host.succeed(f"cat {batch}/memory.swap.current").strip())
        line = f"RESULT host-press: slot swap {swapped >> 20}M under host pressure"
        print(line)
        results.append(line)
        host.succeed("systemctl stop host-hog")
        stop_hog()

    print("\n".join(results))
  '';
}
