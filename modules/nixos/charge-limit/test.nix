# checks.x86_64-linux.charge-limit: ./default.nix in a VM with a stand-in for
# framework_tool (the EC is a file) and a made-up /sys/class/power_supply.
# The limit is there after boot, comes back after a resume that lost it and
# within the timer; an EC that ignores or refuses it fails the unit; the
# one-time full charge needs no password and ends by itself.
{ pkgs }:
let
  # What framework_tool 0.6.7 prints on amy. /ec/limit is the EC's memory.
  fakeTool = pkgs.writeShellScriptBin "framework_tool" ''
    [ "$1" = --charge-limit ] || exit 64
    [ -e /ec/hangs ] && exec sleep 1000
    [ -e /ec/dead ] && { echo "Error: EcError(DeviceError)"; exit 1; }
    if [ $# = 2 ]; then
      [ -e /ec/ignores ] || echo "$2" > /ec/limit
      echo "$2" >> /ec/writes
    else
      echo "Minimum 0%, Maximum $(cat /ec/limit)%"
    fi
  '';
in
pkgs.testers.runNixOSTest {
  name = "charge-limit";
  nodes.machine =
    { pkgs, lib, ... }:
    {
      imports = [ ./default.nix ];
      hyper.chargeLimit = {
        percent = 80;
        package = fakeTool;
      };
      users.users.dave = {
        isNormalUser = true;
        extraGroups = [ "wheel" ];
      };
      users.users.eve.isNormalUser = true;
      systemd.tmpfiles.rules = [
        "d /ec 0755 root root"
        "f /ec/limit 0644 root root - 100"
        "d /supplies/ACAD 0755 root root"
        "f /supplies/ACAD/type 0644 root root - Mains"
        "f /supplies/ACAD/online 0644 root root - 1"
        "d /supplies/BAT1 0755 root root"
        "f /supplies/BAT1/type 0644 root root - Battery"
        "f /supplies/BAT1/status 0644 root root - Charging"
        "f /supplies/BAT1/capacity 0644 root root - 60"
      ];
      systemd.services =
        lib.genAttrs [ "charge-limit" "charge-limit-full" "charge-limit-normal" ] (_: {
          environment.SUPPLIES = "/supplies";
        })
        // {
          # suspend.target without the suspend: "resumes" at once.
          systemd-suspend.serviceConfig.ExecStart = [
            ""
            "${pkgs.coreutils}/bin/true"
          ];
        };
    };

  testScript = ''
    def limit():
        return machine.succeed("cat /ec/limit").strip()

    def apply():
        machine.succeed("systemctl start charge-limit.service")

    def sysfs(path, value):
        machine.succeed(f"echo {value} > /supplies/{path}")

    machine.wait_for_unit("multi-user.target")

    with subtest("set at boot and read back"):
        machine.wait_until_succeeds("journalctl -u charge-limit | grep -q 'the EC reads back 80 %'", timeout=60)
        assert limit() == "80", limit()

    with subtest("no write while the value is right"):
        before = machine.succeed("wc -l < /ec/writes")
        apply()
        assert machine.succeed("wc -l < /ec/writes") == before

    with subtest("a resume with a forgetful EC"):
        machine.succeed("echo 100 > /ec/limit")
        machine.succeed("systemctl start suspend.target")
        machine.wait_until_succeeds("grep -qx 80 /ec/limit", timeout=60)

    with subtest("the timer runs it too"):
        out = machine.succeed("systemctl show charge-limit.timer -p ActiveState -p TimersMonotonic")
        assert "ActiveState=active" in out and "OnUnitActiveUSec=5min" in out, out
        # the same timer, faster
        drop = "/run/systemd/system/charge-limit.timer.d"
        machine.succeed(f"mkdir -p {drop} && printf '[Timer]\nOnUnitActiveSec=2s\nAccuracySec=1s\n' > {drop}/fast.conf")
        machine.succeed("systemctl daemon-reload && systemctl restart charge-limit.timer")
        machine.succeed("echo 100 > /ec/limit")
        machine.wait_until_succeeds("grep -qx 80 /ec/limit", timeout=60)
        machine.succeed(f"rm -r {drop} && systemctl daemon-reload && systemctl restart charge-limit.timer")

    with subtest("an EC that ignores the value, is mute or hangs fails the unit"):
        for fault, reads in [("ignores", "55"), ("dead", "nothing"), ("hangs", "nothing")]:
            machine.succeed(f"echo 55 > /ec/limit; touch /ec/{fault}")
            machine.fail("systemctl start charge-limit.service")
            assert machine.succeed("systemctl show charge-limit -p ActiveState --value").strip() == "failed"
            journal = machine.succeed("journalctl -u charge-limit -o cat _SYSTEMD_INVOCATION_ID=$(systemctl show charge-limit -p InvocationID --value)")
            assert f"did not take the charge limit: wanted 80 %, reads back {reads}" in journal, journal
            machine.fail("charge-full status")
            # the wish is noted, the CLI says it did not work, and only
            # charge-limit.service is left failed
            machine.fail("charge-full")
            assert "charge-limit-full" not in machine.succeed("systemctl list-units --failed --plain --no-legend")
            machine.succeed("systemctl start charge-limit-normal.service")
            machine.succeed(f"rm /ec/{fault}")
            apply()
            assert limit() == "80", limit()
            machine.succeed("charge-full status | grep -q 'now: 80 %'")

    with subtest("full charge: wheel without a password, nobody else"):
        machine.fail("su - eve -c 'charge-full' < /dev/null")
        assert limit() == "80"
        machine.succeed("su - dave -c 'charge-full' < /dev/null")
        assert limit() == "100"
        machine.succeed("su - dave -c 'charge-full status' | grep 'to 100 % once' >/dev/null")

    with subtest("it survives a resume and unplugging before it is full"):
        machine.succeed("echo 80 > /ec/limit; systemctl start suspend.target")
        machine.wait_until_succeeds("grep -qx 100 /ec/limit", timeout=60)
        sysfs("ACAD/online", 0)
        apply()
        assert limit() == "100"

    with subtest("full, still plugged in: stays; unplugged, also while asleep: over"):
        sysfs("ACAD/online", 1)
        sysfs("BAT1/capacity", 100)
        apply()
        assert limit() == "100"
        sysfs("ACAD/online", 0)
        sysfs("BAT1/capacity", 97)
        apply()
        assert limit() == "80"
        # asked for while nearly full on battery: says no
        machine.fail("charge-full")
        assert limit() == "80"
        sysfs("ACAD/online", 1)
        apply()
        assert limit() == "80"

    with subtest("over after 24 h, on request, and at shutdown"):
        sysfs("BAT1/capacity", 60)
        machine.succeed("charge-full")
        machine.succeed("echo $(( $(date +%s) - 86300 )) > /run/charge-limit/full-since")
        apply()
        assert limit() == "100"
        machine.succeed("echo $(( $(date +%s) - 86401 )) > /run/charge-limit/full-since")
        apply()
        assert limit() == "80"
        machine.succeed("charge-full")
        assert limit() == "100"
        machine.succeed("su - dave -c 'charge-full off' < /dev/null")
        assert limit() == "80"

    with subtest("a shutdown ends it before the machine is off"):
        machine.succeed("charge-full && sync")
        assert limit() == "100"
        machine.shutdown()
        machine.start()
        machine.wait_until_succeeds("journalctl -b -u charge-limit -o cat | grep -qx 'charge limit is 80 %'", timeout=120)
        journal = machine.succeed("journalctl -b -u charge-limit -o cat")
        assert "setting" not in journal, journal
        assert limit() == "80"
  '';
}
