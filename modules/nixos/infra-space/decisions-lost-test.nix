# ./decisions.nix on a real systemd: the morning brief and the curation lose
# no start to a shutdown (./agent-job-lost.nix), and no brief goes out twice.
# hermes, its gateway unit and the sending are stubs, `decision` is real. A
# start is held in the queue by the gateway unit it is ordered after
# (/var/lib/gate-closed). Covered: nothing is started at the first look; a
# start a shutdown dropped is made up for once; a brief cut off while it
# collects goes out after the boot, one cut off while it is sent never again,
# whoever starts the unit; the retry of a refused one survives a shutdown; no
# note of the send, no send; a curation cut off half way starts over.
{ pkgs }:
let
  inherit (pkgs) lib;
  state = "/var/lib/job-test";
  hold = file: "while [ -e ${state}/${file} ]; do ${pkgs.coreutils}/bin/sleep 0.2; done";
in
pkgs.testers.runNixOSTest {
  name = "decisions-lost";
  globalTimeout = 2400;

  nodes.machine = {
    imports = [ ./decisions.nix ];
    options.infraSpace = lib.genAttrs [ "agentJobs" "lostRuns" ] (
      _:
      lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = { };
      }
    );
    config = {
      space.decisions = {
        digestCommand = null;
        recurringCommand = ''
          echo x >> ${state}/collected
          ${hold "hold-collect"}
          echo '{"tasks": [{"task": "x", "fresh": true}]}'
        '';
        sendCommand = ''
          [ ! -e ${state}/refuse ] || exit 1
          echo "$1" >> ${state}/sent
          [ ! -e ${state}/die ] || kill -9 $$
          ${hold "hold-send"}
        '';
      };
      users.users.infra = {
        isNormalUser = true;
        group = "infra";
      };
      users.groups.infra = { };
      systemd.tmpfiles.rules = [
        "d ${state} 0755 infra infra -"
        "f ${state}/runs 0666 infra infra -"
        "f ${state}/sent 0666 infra infra -"
        "f ${state}/collected 0666 infra infra -"
      ];
      # never by themselves; `fire` below makes the real timers fire
      systemd.timers = lib.genAttrs [ "decisions-brief" "decisions-curate" ] (_: {
        timerConfig = {
          OnCalendar = lib.mkForce "2099-01-01 00:00:00 UTC";
          AccuracySec = "1s";
        };
      });
      systemd.services.hermes-agent-infra = {
        restartIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          TimeoutStartSec = "infinity";
          ExecStart = pkgs.writeShellScript "gate" "while [ -e /var/lib/gate-closed ]; do ${pkgs.coreutils}/bin/sleep 0.2; done";
        };
      };
      environment.systemPackages = [
        (pkgs.writeShellScriptBin "hermes" ''
          [ "$1" = chat ] || exit 0
          echo run >> ${state}/runs
          ${hold "hold-run"}
          echo "DECISIONS-CURATE: done"
        '')
      ];
      specialisation.other.configuration.environment.etc."other".text = "x";
    };
  };

  testScript = ''
    machine.wait_for_unit("multi-user.target")
    UNITS = ("decisions-brief", "decisions-curate")

    def lines(name):
        return int(machine.succeed(f"wc -l < ${state}/{name}").strip())

    def queued(unit):
        return machine.succeed(f"systemctl show -p Job --value {unit}.service").strip() not in ("", "0")

    def settled():
        # every look of the boot or the switch is over, and what it started
        for unit in UNITS:
            machine.wait_until_succeeds(f"systemctl show -p ActiveState --value {unit}-resume.service | grep -qx inactive", timeout=120)
            machine.wait_until_succeeds(f"systemctl show -p ActiveState --value {unit}.service | grep -qxE 'inactive|failed' && "
                                        f"! systemctl show -p Job --value {unit}.service | grep -q '[1-9]'", timeout=120)

    def boot():
        machine.shutdown()
        machine.start()
        machine.wait_for_unit("multi-user.target")

    def same_morning():
        # the next steps must not cross 09:00 in Bangkok (02:00 UTC)
        machine.succeed("s=$(( (93600 - $(date +%s) % 86400) % 86400 )); [ $s -gt 300 ] || sleep $((s + 1))")

    def next_morning():
        machine.succeed("rm -f /home/infra/decisions-brief/.sent")

    def fire(unit):
        # the unit's own timer, once, in 2 s
        machine.succeed(
            f"mkdir -p /run/systemd/system/{unit}.timer.d",
            f"printf '[Timer]\\nOnCalendar=%s\\n' \"$(date -u -d '+2 seconds' '+%F %T UTC')\" > /run/systemd/system/{unit}.timer.d/now.conf",
            "touch /run/before && sleep 1",
            f"systemctl reset-failed {unit}.service 2>/dev/null || true",
            f"systemctl daemon-reload && systemctl restart {unit}.timer")
        machine.wait_until_succeeds(f"test /var/lib/systemd/timers/stamp-{unit}.timer -nt /run/before", timeout=30)
        machine.succeed(f"rm /run/systemd/system/{unit}.timer.d/now.conf && systemctl daemon-reload")

    def fire_dropped(unit):
        machine.succeed("touch /var/lib/gate-closed && systemctl stop hermes-agent-infra.service")
        fire(unit)
        assert queued(unit), "the start should wait for the gateway"
        machine.shutdown()
        machine.start()
        machine.succeed("rm -f /var/lib/gate-closed")
        machine.wait_for_unit("multi-user.target")

    def nothing_more():
        before = (lines("sent"), lines("runs"))
        boot()
        settled()
        machine.succeed("/run/current-system/specialisation/other/bin/switch-to-configuration test")
        settled()
        assert (lines("sent"), lines("runs")) == before, (before, lines("sent"), lines("runs"))

    with subtest("seen for the first time: nothing is started"):
        settled()
        assert lines("sent") == 0 and lines("runs") == 0

    with subtest("a brief whose start a shutdown dropped goes out once"):
        fire_dropped("decisions-brief")
        machine.wait_until_succeeds("test $(wc -l < ${state}/sent) = 1", timeout=120)
        settled()
        nothing_more()

    with subtest("a curation whose start a shutdown dropped runs once"):
        fire_dropped("decisions-curate")
        machine.wait_until_succeeds("test $(wc -l < ${state}/runs) = 1", timeout=120)
        settled()
        nothing_more()

    with subtest("a brief that went out is not sent again by whoever starts it"):
        same_morning()
        next_morning()
        machine.succeed("systemctl start decisions-brief.service")
        assert lines("sent") == 2, lines("sent")
        machine.succeed("systemctl start decisions-brief.service")
        fire("decisions-brief")
        settled()
        assert lines("sent") == 2, lines("sent")

    with subtest("a brief cut off while it is sent is never sent again"):
        same_morning()
        next_morning()
        machine.succeed("touch ${state}/hold-send")
        fire("decisions-brief")
        # the message is out, the answer is not back
        machine.wait_until_succeeds("test $(wc -l < ${state}/sent) = 3", timeout=60)
        boot()
        machine.succeed("rm ${state}/hold-send")
        settled()
        machine.fail("runuser -u infra -- decisions-brief-lost")
        assert lines("sent") == 3, lines("sent")
        # nor by hand: it may have arrived
        machine.fail("systemctl start decisions-brief.service")
        assert machine.succeed("systemctl show -p ExecMainStatus --value decisions-brief.service").strip() == "3"
        assert lines("sent") == 3, lines("sent")
        nothing_more()

    with subtest("a brief cut off before it is sent goes out after the boot, once"):
        next_morning()
        n = lines("collected")
        machine.succeed("touch ${state}/hold-collect")
        fire("decisions-brief")
        machine.wait_until_succeeds(f"test $(wc -l < ${state}/collected) = {n + 1}", timeout=60)
        assert lines("sent") == 3
        boot()
        machine.succeed("rm ${state}/hold-collect")
        machine.wait_until_succeeds("test $(wc -l < ${state}/sent) = 4", timeout=120)
        settled()
        nothing_more()

    with subtest("a refused brief whose retry a shutdown dropped goes out once"):
        next_morning()
        machine.succeed("touch ${state}/refuse")
        fire("decisions-brief")
        machine.wait_until_succeeds("systemctl show -p SubState --value decisions-brief.service | grep -qx auto-restart", timeout=60)
        assert lines("sent") == 4
        # its retry is 10 min away: the shutdown drops it
        machine.succeed("rm ${state}/refuse")
        boot()
        machine.wait_until_succeeds("test $(wc -l < ${state}/sent) = 5", timeout=120)
        settled()
        nothing_more()

    with subtest("no note of the send, no send"):
        next_morning()
        machine.succeed("runuser -u infra -- mkdir /home/infra/decisions-brief/.sent.tmp")
        fire("decisions-brief")
        machine.wait_until_succeeds("systemctl show -p SubState --value decisions-brief.service | grep -qx auto-restart", timeout=60)
        assert lines("sent") == 5, lines("sent")
        machine.succeed("rmdir /home/infra/decisions-brief/.sent.tmp && systemctl stop decisions-brief.service")
        machine.succeed("systemctl restart decisions-brief-resume.service")
        machine.wait_until_succeeds("test $(wc -l < ${state}/sent) = 6", timeout=120)
        settled()
        nothing_more()

    with subtest("a send killed after the message went out is not repeated"):
        next_morning()
        machine.succeed("touch ${state}/die")
        fire("decisions-brief")
        machine.wait_until_succeeds("systemctl show -p SubState --value decisions-brief.service | grep -qxE 'failed|auto-restart'", timeout=60)
        assert machine.succeed("systemctl show -p SubState --value decisions-brief.service").strip() == "failed", "it would be sent again"
        assert machine.succeed("systemctl show -p ExecMainStatus --value decisions-brief.service").strip() == "3"
        machine.succeed("rm ${state}/die")
        assert lines("sent") == 7, lines("sent")
        nothing_more()

    with subtest("a curation cut off half way starts over, once"):
        n = lines("runs")
        machine.succeed("touch ${state}/hold-run")
        fire("decisions-curate")
        machine.wait_until_succeeds(f"test $(wc -l < ${state}/runs) = {n + 1}", timeout=60)
        boot()
        machine.succeed("rm ${state}/hold-run")
        machine.wait_until_succeeds(f"test $(wc -l < ${state}/runs) = {n + 2}", timeout=120)
        settled()
        nothing_more()
  '';
}
