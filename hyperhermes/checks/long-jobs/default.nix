# agent-run (../../modules/core/long-jobs) in a VM, for a lingering user,
# across a clean reboot and a power cut: a job marked --repeat runs again
# with its arguments, directory and environment, one not marked gets the
# "cut off by a restart" line, one that ended before or was stopped by hand
# stays ended. Planned jobs (--at, --in) start at their time, also after a
# reboot or a power cut, late if it passed meanwhile, once. Without hermes, so it builds quickly.
{ pkgs, self }:
pkgs.testers.runNixOSTest {
  name = "hyperhermes-long-jobs";

  nodes.machine = {
    imports = [ (self.outPath + "/modules/core/long-jobs/unit.nix") ];
    users.users.alice = {
      isNormalUser = true;
      uid = 1001;
      linger = true;
    };
  };

  testScript = ''
    import json
    import re
    import shlex
    import time
    from datetime import datetime

    def alice(cmd):
        return machine.succeed("runuser -u alice -- env HOME=/home/alice XDG_RUNTIME_DIR=/run/user/1001 "
                               "PATH=/run/current-system/sw/bin bash -c " + shlex.quote(cmd))

    def job_log(name):
        return machine.succeed(f"cat /home/alice/.local/state/agent-run/{name}.log").splitlines()

    def wait_log(name, text):
        machine.wait_until_succeeds(f"grep -q {shlex.quote(text)} /home/alice/.local/state/agent-run/{name}.log", timeout=240)

    def plan(name, *flags):
        """A planned job that notes each of its runs; its planned time."""
        alice(f"agent-run --name {name} {' '.join(flags)} -- bash -c 'date +%s >> ~/ran-{name}'")
        return json.loads(alice(f"cat ~/.local/state/agent-run/{name}.json"))["at"]

    def runs(name):
        return [int(t) for t in alice(f"cat ~/ran-{name} 2>/dev/null || true").split()]

    SLOW = "echo \"$1|$PWD|$X\"; sleep 600"

    machine.start()
    machine.wait_for_unit("user@1001.service")

    with subtest("jobs start and end with a verdict"):
        alice("agent-run --name good --repeat -- true")
        alice("agent-run --name bad --repeat -- bash -c 'echo out; exit 3'")
        alice("agent-run --name missing -- no-such-program")
        # on a host the user manager may not lower the OOM score: it runs all the same
        alice("agent-run --name some-ship -- true")
        alice("agent-run --name byhand --repeat -- sleep 600; systemctl --user stop byhand")
        for name, end in (("good", "exit 0"), ("some-ship", "exit 0"), ("bad", "exit 3"), ("missing", "exit 127"), ("byhand", "stopped")):
            wait_log(name, f"^agent-run: ended, {end}$")
        assert "out" in job_log("bad"), job_log("bad")
        alice("cd /tmp; agent-run --name again --repeat -E X='a b' -- bash -c " + shlex.quote(SLOW) + " _ '$HOME %h \"q\"'")
        alice("agent-run --name polite -- bash -c 'trap \"exit 0\" TERM; echo began; while :; do sleep 0.2; done'")
        wait_log("polite", "began")
        alice("agent-run --name once -- bash -c 'echo began; sleep 600'")
        wait_log("again", "|/tmp|")
        wait_log("once", "began")

    want = '$HOME %h "q"|/tmp|a b'

    with subtest("a clean reboot"):
        machine.shutdown()
        machine.start()
        wait_log("once", "cut off by a restart")
        assert job_log("once")[-1].endswith("not repeated: not marked --repeat"), job_log("once")
        wait_log("polite", "cut off by a restart")
        assert not any("ended" in line for line in job_log("polite")), job_log("polite")
        wait_log("again", "started again .* (1 of 3)")
        machine.wait_until_succeeds("[ $(grep -c '|/tmp|' /home/alice/.local/state/agent-run/again.log) = 2 ]", timeout=60)
        assert job_log("again").count(want) == 2, job_log("again")

    with subtest("a power cut"):
        machine.succeed("sync")
        machine.crash()
        machine.start()
        wait_log("again", "started again .* (2 of 3)")
        machine.wait_until_succeeds("[ $(grep -c '|/tmp|' /home/alice/.local/state/agent-run/again.log) = 3 ]", timeout=60)
        alice("systemctl --user is-active again")

    with subtest("what had ended was left alone"):
        for name in ("good", "bad", "missing", "byhand"):
            assert job_log(name)[-1].startswith("agent-run: ended, "), job_log(name)
        assert sum("cut off" in line for line in job_log("once")) == 1, job_log("once")
        print(alice("agent-run --list"))

    with subtest("planned jobs: at their time, after a reboot too, late if it passed meanwhile, once"):
        soon = plan("soon", "--in 5s")
        wait_log("soon", "ended, exit 0")
        assert len(runs("soon")) == 1 and 0 <= runs("soon")[0] - soon <= 10, (soon, runs("soon"))
        # the same name again at once, while the first one's timer is still there
        plan("soon", "--in 2d")
        alice("agent-run --cancel soon")
        now = int(machine.succeed("date +%s"))
        later = plan("later", f"--at \"$(date -d @{now + 300} '+%F %T')\"", "--repeat")
        assert later == now + 300, (now, later)
        plan("dropped", "--in 90s")
        late = plan("late", "--in 60s")
        plan("toolate", "--in 60s", "--no-later-than 1m")
        alice("agent-run --cancel dropped")
        alice("! agent-run --name later -- true")
        listed = alice("agent-run --list")
        print(listed)
        shown = re.search(r"^later  planned for (\S+ [0-9:]+\+00:00) ", listed, re.M)
        assert shown and datetime.fromisoformat(shown[1]).timestamp() == later, listed
        machine.shutdown()
        time.sleep(max(0, late + 75 - time.time()))
        machine.start()
        booted = int(machine.succeed("date +%s")) - float(machine.succeed("cut -d' ' -f1 /proc/uptime"))
        assert booted > late + 30, (booted, late)
        wait_log("late", "ended, exit 0")
        assert len(runs("late")) == 1 and runs("late")[0] >= booted, (late, booted, runs("late"))
        assert any(re.search("^agent-run: start .*, late: was planned for", line) for line in job_log("late")), job_log("late")
        wait_log("toolate", "ended, not started: too late")
        assert "later  planned for" in alice("agent-run --list") and not runs("later")
        machine.wait_until_succeeds("grep -q 'ended, exit 0' /home/alice/.local/state/agent-run/later.log", timeout=400)
        assert len(runs("later")) == 1 and 0 <= runs("later")[0] - later <= 10, (later, runs("later"))

    with subtest("a planned job survives a power cut right after it was planned, and runs once"):
        done = plan("done", "--in 1s")
        wait_log("done", "ended, exit 0")
        machine.succeed("sync")
        plan("cut", "--in 20s")
        machine.crash()
        machine.start()
        wait_log("cut", "ended, exit 0")
        # all others had their turn with it: nothing ran a second time
        alice("systemctl --user start agent-run-resume.service")
        machine.sleep(8)
        print(alice("agent-run --list"))
        assert len(runs("cut")) == 1 and len(runs("done")) == 1, (runs("cut"), runs("done"))
        assert not alice("systemctl --user list-units --all --no-legend 'agent-run-at-*'").strip()
        for name in ("dropped", "toolate"):
            assert not runs(name), name
  '';
}
