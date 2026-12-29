# ./agent-job.nix on a real systemd: a run whose timer fired but which never
# started (./agent-job-lost.sh). hermes, its gateway unit and `decision` are
# stubs. The start is held in the queue by the gateway unit it is ordered
# after (/var/lib/gate-closed). Covered: a queued start survives
# daemon-reload, daemon-reexec and a switch, and runs once; a shutdown
# drops it, the timer's stamp says done, and it is caught up once after the
# boot, also when that start is dropped again; a start cancelled in the
# running system is caught up by the next switch; a run cut off half way
# goes on once; a timer that fires during a run means that run; a job seen
# for the first time is not started; a clock set back repeats nothing; a job
# another unit starts (.requested) is made up for the same way.
{ pkgs }:
let
  inherit (pkgs) lib;
  state = "/var/lib/job-test";
in
pkgs.testers.runNixOSTest {
  name = "agent-job-lost";
  globalTimeout = 1500;

  nodes.machine =
    { config, ... }:
    {
      imports = [
        (import ./agent-job.nix {
          inherit config lib pkgs;
          inputs.hyperhermes.lib.lockedHermesHome = _: state;
        } {
          name = "job";
          description = "Test job";
          # never by itself; `fire` below makes the real timer fire
          calendar = "2099-01-01 00:00:00 UTC";
          prompt = "go";
          verdictTag = "JOB";
          okVerdicts = [ "done" ];
          waitTimeout = 5;
        })
        # started by another unit, no timer (./patch-watch.nix)
        (import ./agent-job.nix {
          inherit config lib pkgs;
          inputs.hyperhermes.lib.lockedHermesHome = _: state;
        } {
          name = "alarm";
          description = "Test job without a timer";
          calendar = null;
          prompt = "go";
          verdictTag = "JOB";
          okVerdicts = [ "done" ];
          waitTimeout = 5;
        })
      ];
      options.infraSpace.agentJobs = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = { };
      };
      config = {
        users.users.infra = {
          isNormalUser = true;
          group = "infra";
        };
        users.groups.infra = { };
        systemd.tmpfiles.rules = [
          "d ${state} 0755 infra infra -"
          # written by the stubs, as infra and as root
          "f ${state}/runs 0666 infra infra -"
          "f ${state}/notices 0666 infra infra -"
        ];
        systemd.timers.job.timerConfig = {
          RandomizedDelaySec = lib.mkForce 0;
          AccuracySec = "1s";
        };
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
          pkgs.sqlite
          (pkgs.writeShellScriptBin "hermes" ''
            [ "$1" = chat ] || exit 0
            echo run >> ${state}/runs
            while [ -e ${state}/hold ]; do ${pkgs.coreutils}/bin/sleep 0.2; done
            echo "JOB: done"
          '')
          (pkgs.writeShellScriptBin "decision" ''echo "$*" >> ${state}/notices'')
        ];
        specialisation.other.configuration.environment.etc."other".text = "x";
      };
    };

  testScript = ''
    machine.wait_for_unit("multi-user.target")
    machine.succeed("runuser -u infra -- sqlite3 ${state}/state.db 'create table sessions (id text, source text, cwd text, parent_session_id text, started_at real, end_reason text); create table messages (id integer primary key, session_id text, timestamp real);'")

    def lines(name):
        return int(machine.succeed(f"touch ${state}/{name}; wc -l < ${state}/{name}").strip())

    def show(prop):
        return machine.succeed(f"systemctl show -p {prop} --value job.service").strip()

    def queued():
        return show("Job") not in ("", "0")

    def resumed():
        # the boot's or the switch's look is over
        machine.wait_until_succeeds("systemctl show -p ActiveState --value job-resume.service | grep -qx inactive", timeout=120)

    def boot():
        machine.shutdown()
        machine.start()
        machine.wait_for_unit("multi-user.target")

    def fire():
        # the job's own timer, once, in 2 s
        machine.succeed(
            "mkdir -p /run/systemd/system/job.timer.d",
            "printf '[Timer]\\nOnCalendar=%s\\n' \"$(date -u -d '+2 seconds' '+%F %T UTC')\" > /run/systemd/system/job.timer.d/now.conf",
            "touch /run/before && sleep 1",
            "systemctl daemon-reload && systemctl restart job.timer")
        machine.wait_until_succeeds("test /var/lib/systemd/timers/stamp-job.timer -nt /run/before", timeout=30)
        machine.succeed("rm /run/systemd/system/job.timer.d/now.conf && systemctl daemon-reload")

    def fire_queued():
        machine.succeed("touch /var/lib/gate-closed && systemctl stop hermes-agent-infra.service")
        fire()
        assert queued(), "the start should wait for the gateway"

    def done(n):
        machine.wait_until_succeeds(f"test $(cat ${state}/runs | wc -l) = {n}", timeout=120)
        machine.wait_until_succeeds("systemctl show -p ActiveState --value job.service | grep -qx inactive", timeout=60)

    def switch(system):
        machine.succeed(f"{system}/bin/switch-to-configuration test")

    base = machine.succeed("readlink -f /run/current-system").strip()

    with subtest("a job seen for the first time is not started"):
        resumed()
        assert lines("runs") == 0 and not queued()
        # nor is it before the repository is there; then the first look
        machine.fail("runuser -u infra -- job-lost")
        machine.succeed("test ! -e /home/infra/job")
        # not by tmpfiles: a switch would make it again (see below)
        machine.succeed("runuser -u infra -- mkdir /home/infra/hyperconfig")
        machine.fail("runuser -u infra -- job-lost")
        machine.succeed("test -e /home/infra/job/.started")

    with subtest("reload, reexec and a switch keep a queued start: it runs once"):
        fire_queued()
        machine.succeed("systemctl daemon-reload")
        assert queued()
        machine.succeed("systemctl daemon-reexec")
        assert queued()
        switch(f"{base}/specialisation/other")
        resumed()
        assert queued() and lines("runs") == 0
        machine.succeed("rm /var/lib/gate-closed")
        done(1)
        switch(base)
        resumed()
        assert lines("runs") == 1 and not queued()
        assert lines("notices") == 0

    with subtest("a shutdown drops a queued start; it is caught up once after the boot"):
        fire_queued()
        boot()
        # the timer takes it for done
        assert machine.succeed("systemctl show -p LastTriggerUSec --value job.timer").strip() not in ("", "n/a")
        machine.wait_until_succeeds("systemctl show -p Job --value job.service | grep -q '[1-9]'", timeout=60)
        # and the catch-up itself dropped again
        assert lines("runs") == 1
        boot()
        machine.succeed("rm /var/lib/gate-closed")
        done(2)
        assert "never started" in machine.succeed("cat ${state}/notices")

    with subtest("never twice: another boot and a switch start nothing"):
        boot()
        resumed()
        switch(f"{base}/specialisation/other")
        resumed()
        machine.succeed("sleep 1")
        assert lines("runs") == 2 and not queued(), lines("runs")

    with subtest("a start cancelled in the running system: the next switch"):
        notices = lines("notices")
        fire_queued()
        machine.succeed("systemctl cancel $(systemctl show -p Job --value job.service)")
        assert not queued()
        assert machine.succeed("runuser -u infra -- job-lost").strip().isdigit()
        # without the repository the unit would be skipped: not yet
        machine.succeed("mv /home/infra/hyperconfig /home/infra/away")
        machine.fail("runuser -u infra -- job-lost")
        switch(f"{base}/specialisation/other")
        resumed()
        assert lines("runs") == 2 and lines("notices") == notices
        machine.succeed("mv -T /home/infra/away /home/infra/hyperconfig")
        machine.succeed("rm /var/lib/gate-closed")
        switch(base)
        done(3)
        machine.fail("runuser -u infra -- job-lost")

    with subtest("a timer that fires during a run means that run"):
        machine.succeed("touch ${state}/hold && systemctl start --no-block job.service")
        machine.wait_until_succeeds("test $(cat ${state}/runs | wc -l) = 4", timeout=60)
        fire()
        machine.succeed("rm ${state}/hold")
        done(4)
        switch(f"{base}/specialisation/other")
        resumed()
        assert lines("runs") == 4 and not queued()

    with subtest("a run cut off half way goes on once, and is not lost as well"):
        notices = lines("notices")
        machine.succeed("touch ${state}/hold && systemctl start --no-block job.service")
        machine.wait_until_succeeds("test $(cat ${state}/runs | wc -l) = 5", timeout=60)
        boot()
        machine.succeed("rm ${state}/hold")
        done(6)
        switch(base)
        resumed()
        assert lines("runs") == 6 and lines("notices") == notices

    with subtest("the clock was set back after the timer fired: one run, not one per switch"):
        machine.succeed("touch -d '+2 hours' /var/lib/systemd/timers/stamp-job.timer")
        machine.succeed("systemctl start job.service")
        assert lines("runs") == 7
        machine.fail("runuser -u infra -- job-lost")
        switch(f"{base}/specialisation/other")
        resumed()
        assert lines("runs") == 7 and not queued()

    with subtest("a job another unit starts: a shutdown drops its start, it is made up for once"):
        n = lines("runs")
        machine.succeed("touch /var/lib/gate-closed && systemctl stop hermes-agent-infra.service")
        # as the triggers do: note the request, then start
        machine.succeed("runuser -u infra -- mkdir -p /home/infra/alarm && runuser -u infra -- touch /home/infra/alarm/.requested && systemctl start --no-block alarm.service")
        machine.shutdown()
        machine.start()
        machine.succeed("rm /var/lib/gate-closed")
        machine.wait_for_unit("multi-user.target")
        done(n + 1)
        machine.wait_until_succeeds("systemctl show -p ActiveState --value alarm.service | grep -qx inactive", timeout=60)
        machine.fail("runuser -u infra -- alarm-lost")
        boot()
        machine.wait_until_succeeds("systemctl show -p ActiveState --value alarm-resume.service | grep -qx inactive", timeout=120)
        assert lines("runs") == n + 1, lines("runs")
  '';
}
