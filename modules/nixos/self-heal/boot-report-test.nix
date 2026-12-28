# VM test of ./boot-report.nix (check self-heal-boot-report): a machine
# without EFI variables, like sgp and cm-pi. The restarts happen inside one
# qemu process, whose RAM stays as it is.
#   (a) planned restarts: silent, and they show that the RAM keeps a record;
#   (b) the root disk fails and the watcher restarts the VM, with a panic and
#       (cm-pi's kernel has no sysrq) without one: both are reported;
#   (c) a reset without a shutdown: a power cut, by that name;
#   (d) a machine that lost the record: "unknown".
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "self-heal-boot-report";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ ./default.nix ];
      virtualisation.memorySize = 1024;
      environment.systemPackages = [ pkgs.e2fsprogs ];
      hyper.selfHeal = {
        enable = true;
        deployGuard.enable = false;
        bootCounting.enable = false;
        watchdog.enable = false;
        anchors = [ ];
        rootErrors.grace = 1;
      };
    };

  testScript = ''
    import datetime

    def back(old):
        machine.connected = False
        machine.wait_until_succeeds(f"test $(cat /proc/sys/kernel/random/boot_id) != {old}", timeout=datetime.timedelta(seconds=180))
        machine.wait_for_unit("selfheal-boot.service")
        machine.wait_for_unit("selfheal-root-watch.service")
        out = machine.succeed("cat /run/selfheal/panic.prom /run/selfheal/power-loss.prom")
        print(out)
        return "\\n".join(x for x in out.splitlines() if not x.startswith("#"))

    def boot_id():
        return machine.succeed("cat /proc/sys/kernel/random/boot_id").strip()

    def planned():
        old = boot_id()
        machine.succeed("systemctl reboot --no-block")
        return back(old)

    def root_fails(setup="true"):
        """ext4 stops as after a disk error (the shutdown ioctl)."""
        old = boot_id()
        machine.succeed(setup)
        # the last boot ended uncleanly: lift the limit of part 9
        machine.succeed("systemctl stop selfheal-root-watch; rm -f /var/lib/selfheal/root-watch.json; systemctl start selfheal-root-watch; sync")
        machine.execute("${pkgs.xfsprogs}/bin/xfs_io -x -c 'shutdown' / >/dev/null 2>&1 &", check_return=False)
        return back(old)

    machine.start(allow_reboot=True)
    machine.wait_for_unit("selfheal-boot.service")

    with subtest("(a) planned restarts are silent"):
        assert planned() == ""
        assert planned() == ""

    with subtest("(b) the root failed: reported, once"):
        out = root_fails()
        assert 'panic_timestamp_seconds{reason="root file system stopped after errors"}' in out and "power_loss" not in out, out
        assert planned() == ""
        out = root_fails(
            "mkdir -p /run/systemd/system/selfheal-root-watch.service.d;"
            " printf '[Service]\\nInaccessiblePaths=/proc/sysrq-trigger\\n' > /run/systemd/system/selfheal-root-watch.service.d/t.conf;"
            " systemctl daemon-reload"
        )
        assert 'panic_timestamp_seconds{reason="root file system stopped after errors"}' in out and "power_loss" not in out, out

    with subtest("(c) a power cut is called one"):
        assert planned() == ""
        machine.succeed("grep -q '\"traceWorks\": true' /var/lib/selfheal/running.json")
        machine.succeed("sync")
        old = boot_id()
        machine.send_monitor_command("system_reset")
        out = back(old)
        assert 'power_loss_timestamp_seconds{trace="works"}' in out and "panic_timestamp" not in out, out
        assert planned() == ""

    with subtest("(d) no record is known to survive"):
        machine.succeed("sed -i 's/\"traceWorks\": true/\"traceWorks\": false/' /var/lib/selfheal/running.json; sync")
        old = boot_id()
        machine.send_monitor_command("system_reset")
        out = back(old)
        assert 'power_loss_timestamp_seconds{trace="unknown"}' in out, out
  '';
}
