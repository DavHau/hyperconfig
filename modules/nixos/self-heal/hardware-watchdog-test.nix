# VM test of ./hardware-watchdog.nix (check self-heal-hardware-watchdog): a
# virtual i6300esb watchdog. (a) systemd opens it with the fleet's 30 s;
# (b) PID 1 stopped (ptrace-attached, so it can't ping) gets the machine
# reset by the device: qemu runs -no-reboot, so the reset ends the VM and
# the test boots it again and sees a new boot id. (c) A RebootWatchdogSec
# that the device refuses leaves a hanging restart without a watchdog, and
# is reported: `limit` from the device's own limit
# (i6300esb: 2046 s), `silent` (qemu's iTCO, whose driver doesn't tell its
# limit) from the known one and from the log of the last restart. (d) The
# kernel hangs in its own restart, after an orderly shutdown: with
# restartDriver the watchdog ends it, and the next boot reports that.
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "self-heal-hardware-watchdog";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ ./default.nix ];
      hyper.selfHeal = {
        enable = true;
        deployGuard.enable = false;
      };
      virtualisation.qemu.options = [ "-device i6300esb" ];
      boot.kernelModules = [ "i6300esb" ];
      environment.systemPackages = [ pkgs.python3 ];
    };

  nodes.limit = {
    imports = [ ./default.nix ];
    hyper.selfHeal = {
      enable = true;
      deployGuard.enable = false;
      hardwareWatchdog.reboot = "40min";
    };
    virtualisation.qemu.options = [ "-device i6300esb" ];
    boot.kernelModules = [ "i6300esb" ];
    boot.blacklistedKernelModules = [ "iTCO_wdt" ];
    # the last thing systemd-shutdown runs; it would kill it after 90 s
    systemd.shutdown.hang = "/etc/hang";
    environment.etc.hang = {
      mode = "0755";
      text = "#!/bin/sh\n/run/current-system/sw/bin/sleep 85\n";
    };
  };

  nodes.restart =
    { config, pkgs, ... }:
    {
      imports = [ ./default.nix ];
      hyper.selfHeal = {
        enable = true;
        deployGuard.enable = false;
        hardwareWatchdog = {
          reboot = "2min";
          restartDriver = "i6300esb";
        };
      };
      virtualisation.qemu.options = [ "-device i6300esb" ];
      boot.blacklistedKernelModules = [ "iTCO_wdt" ];
      # Loaded by the test: the next restart stands still in the kernel, after
      # every other notifier (the watchdog driver's, too).
      environment.etc."hang_on_restart.ko".source =
        (config.boot.kernelPackages.callPackage (
          { stdenv, kernel }:
          stdenv.mkDerivation {
            name = "hang-on-restart";
            src = pkgs.writeTextDir "hang_on_restart.c" ''
              #include <linux/delay.h>
              #include <linux/limits.h>
              #include <linux/module.h>
              #include <linux/reboot.h>
              static int hang(struct notifier_block *nb, unsigned long code, void *data)
              {
                      pr_emerg("hang_on_restart: standing still\n");
                      for (;;)
                              msleep(1000);
                      return NOTIFY_DONE;
              }
              static struct notifier_block nb = { .notifier_call = hang, .priority = INT_MIN };
              static int __init hang_init(void) { return register_reboot_notifier(&nb); }
              module_init(hang_init);
              MODULE_DESCRIPTION("test: hang in the kernel's restart");
              MODULE_LICENSE("GPL");
            '';
            nativeBuildInputs = kernel.moduleBuildDependencies;
            buildPhase = ''
              echo 'obj-m := hang_on_restart.o' > Makefile
              make -C ${kernel.dev}/lib/modules/${kernel.modDirVersion}/build M=$PWD modules
            '';
            installPhase = "install -D hang_on_restart.ko -t $out";
          }
        ) { })
        + "/hang_on_restart.ko";
    };

  nodes.silent = {
    imports = [ ./default.nix ];
    hyper.selfHeal = {
      enable = true;
      deployGuard.enable = false;
      hardwareWatchdog.reboot = "20min";
    };
    boot.kernelModules = [ "iTCO_wdt" ];
  };

  testScript = ''
    import datetime
    import time

    unit = "selfheal-hardware-watchdog.service"

    def checked(m, result):
        m.wait_until_succeeds(
            f"test $(systemctl show -P ExecMainExitTimestampMonotonic {unit}) -gt 0",
            timeout=datetime.timedelta(seconds=180),
        )
        out = m.succeed(f"journalctl -b -u {unit} -o cat")
        got = m.succeed(f"systemctl show -P Result {unit}").strip()
        assert got == result, f"{got}: {out}"
        return out

    def restart_of(m):
        """Seconds from the request until the next boot answers."""
        old = m.succeed("cat /proc/sys/kernel/random/boot_id").strip()
        began = time.monotonic()
        # a moment later: the restart kills the shell that has to answer
        m.succeed("systemd-run --on-active=2 --timer-property=AccuracySec=100ms systemctl reboot --no-block")
        m.connected = False
        m.wait_until_succeeds(f"test $(cat /proc/sys/kernel/random/boot_id) != {old}", timeout=datetime.timedelta(seconds=240))
        return time.monotonic() - began

    with subtest("a timeout above the device's limit is reported"):
        limit.start(allow_reboot=True)
        out = checked(limit, "exit-code")
        assert "takes at most 2046 s" in out, out

    with subtest("a hanging restart: no reset with the refused timeout, one with an accepted timeout"):
        # the hook hangs for 85 s. Not even the old 30 s are left:
        took = restart_of(limit)
        assert took >= 85, f"back after {took:.0f} s"
        limit.wait_for_unit("multi-user.target")
        limit.succeed("busctl set-property org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager RebootWatchdogUSec t 30000000")
        # corrected in the running system: the old refusal in the log is no fault
        limit.succeed(f"systemctl reset-failed {unit}; systemctl start {unit}")
        limit.wait_until_succeeds(f"systemctl show -P ActiveState {unit} | grep -qx 'inactive\\|failed'", timeout=datetime.timedelta(seconds=150))
        checked(limit, "success")
        took = restart_of(limit)
        # (without a reset: 2 s, the hook's 85 s and a boot)
        assert 30 <= took < 87, f"back after {took:.0f} s"
        limit.shutdown()

    with subtest("a hang in the kernel's restart ends by the watchdog and is reported"):
        restart.start(allow_reboot=True)
        restart.wait_for_unit("selfheal-boot.service")
        # the initrd loads the driver (no timer outlives the reset here, so
        # that it stops one is not tested)
        started = restart.succeed("journalctl -b -o cat")
        assert "Switching root" in started
        assert "i6300ESB timer 0000:" in started.split("Switching root")[0], started
        prom = "cat /run/selfheal/watchdog-reset.prom /run/selfheal/power-loss.prom | grep -v '^#' || true"
        assert restart.succeed(prom) == ""
        took = restart_of(restart)
        assert took < 115, f"a restart without a hang took {took:.0f} s"
        restart.wait_for_unit("selfheal-boot.service")
        assert restart.succeed(prom) == ""
        restart.succeed("insmod /etc/hang_on_restart.ko")
        took = restart_of(restart)
        assert took >= 115, f"back after {took:.0f} s: no hang"
        restart.wait_for_unit("selfheal-boot.service")
        out = restart.succeed(prom)
        assert 'boot_after_watchdog_timestamp_seconds{source="watchdog0"}' in out and "power_loss" not in out, out
        restart.shutdown()

    machine.start()
    machine.wait_for_unit("multi-user.target")

    with subtest("systemd drives the watchdog with 30 s"):
        machine.succeed("test -c /dev/watchdog0")
        machine.wait_until_succeeds(
            "systemctl show -P RuntimeWatchdogUSec | grep -qx 30s",
            timeout=datetime.timedelta(seconds=30),
        )
        machine.succeed("systemctl show -P RebootWatchdogUSec | grep -qx 10min")
        machine.wait_until_succeeds(
            "grep -qx active /sys/class/watchdog/watchdog0/state",
            timeout=datetime.timedelta(seconds=30),
        )
        machine.succeed("grep -qx 30 /sys/class/watchdog/watchdog0/timeout")

    with subtest("accepted timeouts are no fault"):
        checked(machine, "success")

    with subtest("a hung PID 1 gets the machine reset"):
        boot1 = machine.succeed("cat /proc/sys/kernel/random/boot_id").strip()
        # PTRACE_ATTACH stops PID 1; the tracer holds it until the reset.
        machine.succeed(
            "systemd-run --unit=freeze-pid1 python3 -c '"
            "import ctypes, time; "
            "libc = ctypes.CDLL(None, use_errno=True); "
            "assert libc.ptrace(16, 1, None, None) == 0, ctypes.get_errno(); "
            "time.sleep(3600)'"
        )
        machine.wait_until_succeeds(
            "grep -q '^State:.*t (tracing stop)' /proc/1/status",
            timeout=datetime.timedelta(seconds=20),
        )
        machine.connected = False
        frozen = time.monotonic()
        machine.wait_for_shutdown(timeout=datetime.timedelta(seconds=120))
        took = time.monotonic() - frozen
        # pings come every <= 15 s, so the 30 s timer fires 15-30 s after
        # the freeze; an earlier exit is something else (panic=1 also ends
        # the VM), 50 s leaves slack for a slow host
        assert 15 <= took <= 50, f"VM ended {took:.0f} s after the freeze"
        machine.start()
        machine.wait_for_unit("multi-user.target")
        boot2 = machine.succeed("cat /proc/sys/kernel/random/boot_id").strip()
        assert boot1 != boot2, "no reset"
        machine.shutdown()

    with subtest("a refused timeout is reported where the driver doesn't tell its limit"):
        silent.start(allow_reboot=True)
        out = checked(silent, "exit-code")
        assert "takes at most 613 s" in out and "refused" not in out, out
        silent.succeed("grep -qx iTCO_wdt /sys/class/watchdog/watchdog0/identity; grep -qx 0 /sys/class/watchdog/watchdog0/max_timeout")
        silent.reboot()
        out = checked(silent, "exit-code")
        assert "refused RebootWatchdogSec=1200 s at the last restart" in out, out
  '';
}
