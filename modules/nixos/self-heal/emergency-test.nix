# VM test of ./emergency.nix (check self-heal-emergency). qemu runs
# -no-reboot, so a reboot ends the VM: "rebooted" = the VM powered off.
# Node `machine` (direct kernel boot, so extra kernel parameters come from
# QEMU_KERNEL_PARAMS), countdown shortened to 20 s:
#   (a) a mount failing on the running system (what a live switch did to
#       nas): local-fs.target fails -> emergency -> countdown on the serial
#       console -> reboot;
#   (b) a hold (`touch /run/selfheal-hold`): no reboot; `selfheal hold`
#       and `selfheal release` write and remove that file;
#   (c) the root password typed into sulogin on the serial console: the
#       countdown stops for this boot, the shell works;
#   (d) emergency/rescue asked for on the kernel command line
#       (systemd.unit=emergency.target, `single`): no countdown, no reboot.
# Node `initrd` (systemd-boot, so the initrd secret is appended): the
# initrd's emergency shell (rd.systemd.unit=emergency.target) rejects a
# wrong password and accepts root's.
{ pkgs }:
let
  password = "selfheal-test";
  # mkpasswd -m sha-512 -S selfhealtest selfheal-test
  hash = "$6$selfhealtest$IKWggovUNyn56oTGRN32B32EELyFUkELP5W9wFyxOV2KpO0q.MWWnXUyM7OGCP1.wf5OAUy222brNLwPTdGC11";
  hashFile = pkgs.writeText "root-password-hash" hash;
  common =
    { lib, ... }:
    {
      imports = [ ./default.nix ];
      hyper.selfHeal = {
        enable = true;
        anchors = [ ];
        deployGuard.enable = false;
        watchdog.enable = false;
        emergencyReboot.delay = 20;
      };
      # the serial console last = primary (/dev/console): sulogin and
      # systemd's emergency messages go there, where the test reads/types
      virtualisation.qemu.consoles = lib.mkForce [
        "tty0"
        "ttyS0,115200n8"
      ];
      # test-instrumentation gives root an empty password (priority 150)
      users.users.root.hashedPasswordFile = lib.mkForce "${hashFile}";
    };
in
pkgs.testers.runNixOSTest {
  name = "self-heal-emergency";

  nodes.machine = {
    imports = [ common ];
  };

  nodes.initrd = {
    imports = [ common ];
    virtualisation.useBootLoader = true;
    virtualisation.useEFIBoot = true;
    boot.loader.systemd-boot.enable = true;
    boot.loader.efi.canTouchEfiVariables = true;
    # a root-only ESP, as on bam/som/vit: the default turns access on
    virtualisation.fileSystems."/boot".options = [
      "fmask=0077"
      "dmask=0077"
    ];
    # the test's store path stands in for the clan var on the machine
    hyper.selfHeal.initrdEmergencyAccess.hashFile = "${hashFile}";
    boot.kernelParams = [
      "rd.systemd.unit=emergency.target"
      # the boot loader's entry gets the instrumentation's console=tty0
      # last; naming ttyS0 again makes it /dev/console, where sulogin asks
      "console=ttyS0,115200n8"
    ];
    # the instrumentation's boot.panic_on_fail would panic in emergency mode
    boot.initrd.systemd.services.panic-on-fail.enable = false;
  };

  testScript = ''
    import datetime
    import os
    import time

    def sec(n):
        return datetime.timedelta(seconds=n)

    def boot(params=""):
        if params:
            os.environ["QEMU_KERNEL_PARAMS"] = params
        else:
            os.environ.pop("QEMU_KERNEL_PARAMS", None)
        machine.start()

    def fail_a_mount():
        """A mount local-fs.target now requires and that fails at once,
        then local-fs.target started again: its OnFailure= isolates
        emergency.target, which stops the test backdoor too."""
        machine.succeed(
            "mkdir -p /run/systemd/system/local-fs.target.d",
            "printf '[Mount]\\nWhat=/selfheal-missing.img\\nWhere=/mnt/broken\\nType=ext4\\n'"
            " > /run/systemd/system/mnt-broken.mount",
            "printf '[Unit]\\nRequires=mnt-broken.mount\\nAfter=mnt-broken.mount\\n'"
            " > /run/systemd/system/local-fs.target.d/broken.conf",
            "systemctl daemon-reload",
        )
        # From a timer: started directly, it could stop the backdoor before
        # that has answered.
        machine.succeed(
            "systemd-run --on-active=2 --timer-property=AccuracySec=100ms"
            " systemctl start --no-block local-fs.target"
        )
        machine.connected = False

    def stays_up(secs):
        end = time.monotonic() + secs
        while time.monotonic() < end:
            proc = machine.process
            assert proc is not None and proc.poll() is None, "the VM rebooted"
            time.sleep(1)

    def stop():
        machine.crash()

    with subtest("hold: selfheal hold/release, then a touched hold file stops the reboot"):
        boot()
        machine.wait_for_unit("multi-user.target")
        machine.succeed("selfheal hold 5", "grep -qE '^[0-9.]+$' /run/selfheal-hold")
        machine.succeed("selfheal release", "test ! -e /run/selfheal-hold")
        machine.succeed("touch /run/selfheal-hold")
        fail_a_mount()
        machine.wait_for_console_text("held by /run/selfheal-hold", timeout=sec(60))
        stays_up(35)
        stop()

    with subtest("console login cancels the reboot for this boot"):
        boot()
        machine.wait_for_unit("multi-user.target")
        fail_a_mount()
        machine.wait_for_console_text("Enter root password for system maintenance", timeout=sec(60))
        machine.wait_for_console_text("rebooting to the last good system in", timeout=sec(30))
        machine.send_console("${password}\n")
        machine.wait_for_console_text("automatic reboot cancelled for this boot", timeout=sec(15))
        stays_up(30)
        machine.send_console("echo SHELL-$((6*7))\n")
        machine.wait_for_console_text("SHELL-42", timeout=sec(15))
        stop()

    with subtest("a failing mount on the running system: countdown, then reboot"):
        boot()
        machine.wait_for_unit("multi-user.target")
        fail_a_mount()
        machine.wait_for_console_text(
            "rebooting to the last good system in (19|20) s; log in \\(root password\\) to cancel",
            timeout=sec(60),
        )
        start = time.monotonic()
        machine.wait_for_shutdown(timeout=sec(180))
        took = time.monotonic() - start
        # ~20 s; the upper bound leaves room for a loaded build host (a
        # stalled guest clock was seen at 61 s), the lower one proves the wait
        assert 15 <= took <= 150, f"rebooted after {took:.0f} s, want ~20 s"

    for params, target in [("systemd.unit=emergency.target", "emergency"), ("single", "rescue")]:
        with subtest(f"{params} on the kernel command line: no countdown, no reboot"):
            boot(params)
            machine.wait_for_console_text("requested on the kernel command line", timeout=sec(90))
            stays_up(35)
            assert "rebooting to the last good system" not in machine.get_console_log().split(params)[-1]
            stop()
    os.environ.pop("QEMU_KERNEL_PARAMS", None)

    with subtest("initrd emergency shell: root's password from the var"):
        initrd.start()
        initrd.wait_for_console_text("Enter root password", timeout=sec(120))
        initrd.send_console("not-the-password\n")
        initrd.wait_for_console_text("Login incorrect", timeout=sec(30))
        initrd.wait_for_console_text("Enter root password", timeout=sec(30))
        initrd.send_console("${password}\n")
        time.sleep(1)
        initrd.send_console("echo INITRD-$((6*7)) $(cat /proc/1/comm)\n")
        initrd.wait_for_console_text("INITRD-42 systemd", timeout=sec(30))
        initrd.crash()
  '';
}
