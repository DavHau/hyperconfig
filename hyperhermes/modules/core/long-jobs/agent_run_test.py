"""./agent-run.py's records and verdicts with a stubbed systemd (run when ./package.nix builds it)."""
import io
import os
import shutil
import tempfile
import unittest
from unittest import mock

import agent_run as ar


ARM, UNARM = ar.arm, ar.unarm


class Jobs(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.running, self.launched, self.armed, self.stopping, self.now = set(), [], [], False, None
        real = ar.time.time
        for name, value in (("STATE", f"{tmp.name}/state"), ("launch", self.launch),
                            ("alive", lambda n, kind="service": (n if kind == "service" else f"{n}.{kind}") in self.running),
                            ("arm", self.arm), ("unarm", lambda n: self.running.discard(f"agent-run-at-{n}.timer")), ("stopping", lambda: self.stopping),
                            ("time", mock.Mock(wraps=ar.time, time=lambda: self.now or real()))):
            p = mock.patch.object(ar, name, value)
            p.start()
            self.addCleanup(p.stop)

    def launch(self, rec):
        self.launched.append(rec["name"])
        self.running.add(rec["name"])

    def arm(self, rec):
        self.armed.append(rec["name"])
        self.running.add(f"agent-run-at-{rec['name']}.timer")

    def start(self, name, *flags):
        with mock.patch("sys.argv", ["agent-run", "--name", name, *flags, "--", "true"]):
            return ar.main()

    def restart(self):
        self.running.clear()
        self.launched.clear()
        self.armed.clear()
        ar.resume()
        return self.launched

    def end(self, name, manager, **env):
        self.running.discard(name)
        done = mock.Mock(stdout=manager + "\n")
        with mock.patch.dict(os.environ, env), mock.patch.object(ar.subprocess, "run", return_value=done), \
                mock.patch.object(ar, "out_of_memory", return_value=""):
            ar.end(name)

    def log(self, name):
        with open(ar.load(name)["log"]) as f:
            return f.read().splitlines()

    def test_repeats_three_times_then_says_so(self):
        self.start("a", "--repeat")
        for i in range(3):
            self.assertEqual(self.restart(), ["a"])
        self.assertEqual(self.restart(), [])
        self.assertIn("not repeated: started again 3 times", self.log("a")[-1])
        self.assertEqual(self.restart(), [])
        self.assertEqual(len(self.log("a")), 5)

    def test_unmarked_gets_the_line_only(self):
        self.start("a")
        self.assertEqual(self.restart(), [])
        self.assertRegex(self.log("a")[-1], r"^agent-run: cut off by a restart \(noticed .*not marked --repeat$")

    def test_ended_jobs_stay_ended(self):
        cases = {"ok": ("exited", "0", "success", "exit 0"), "bad": ("exited", "3", "exit-code", "exit 3"),
                 "hand": ("killed", "TERM", "success", "stopped"), "oom": ("killed", "KILL", "oom-kill", "oom-kill"),
                 "kill": ("killed", "SEGV", "signal", "killed by SEGV")}
        for name, (how, status, result, text) in cases.items():
            self.start(name, "--repeat")
            self.end(name, "running", EXIT_CODE=how, EXIT_STATUS=status, SERVICE_RESULT=result)
            self.assertEqual(self.log(name)[-1], f"agent-run: ended, {text}")
        self.assertEqual(self.restart(), [])

    def test_stopped_by_the_shutdown_is_cut_off(self):
        self.start("a", "--repeat")
        self.end("a", "stopping", EXIT_CODE="killed", EXIT_STATUS="TERM", SERVICE_RESULT="success")
        self.start("b", "--repeat")
        self.end("b", "stopping", EXIT_CODE="exited", EXIT_STATUS="0", SERVICE_RESULT="success")
        self.start("c")
        self.end("c", "stopping", EXIT_CODE="exited", EXIT_STATUS="0", SERVICE_RESULT="success")
        self.assertEqual(self.restart(), ["a", "b"])
        self.assertIn("cut off by a restart", self.log("c")[-1])

    def test_no_answer_from_the_manager_still_gives_a_line(self):
        self.start("a", "--repeat")
        self.end("a", "", EXIT_CODE="exited", EXIT_STATUS="3", SERVICE_RESULT="exit-code")
        self.assertRegex(self.log("a")[-1], "ended, exit 3 .*did not answer")
        self.assertEqual(self.restart(), [])

    def test_log_directory_gone(self):
        with tempfile.TemporaryDirectory() as d:
            self.start("a", "--repeat", "--log", f"{d}/x/a.log")
            self.start("b", "--log", f"{d}/x/b.log")
            shutil.rmtree(f"{d}/x")
            self.assertEqual(self.restart(), ["a"])
            self.assertIn("cut off by a restart", self.log("b")[-1])
            shutil.rmtree(f"{d}/x")
            with open(f"{d}/x", "w"):   # cannot be made again
                pass
            self.assertEqual(self.restart(), ["a"])
            with open(f"{ar.STATE}/a.log") as f:
                self.assertIn("started again", f.read())

    def test_only_flags_before_the_dashes_count(self):
        with mock.patch("sys.argv", ["agent-run", "--name", "a", "--", "deploy", "--repeat", "--", "x"]):
            ar.main()
        self.assertEqual((ar.load("a")["repeat"], ar.load("a")["argv"]), (False, ["deploy", "--repeat", "--", "x"]))
        for argv in (["--name", "b", "deploy", "--repeat"], ["--name", "b", "--rep", "--", "x"],
                     ["--name", "b", "-p", "Restart=always", "--", "x"]):
            with mock.patch("sys.argv", ["agent-run", *argv]), mock.patch("sys.stderr"), \
                    self.assertRaises(SystemExit):
                ar.main()
        self.assertEqual(self.launched, ["a"])

    def test_running_and_old_jobs(self):
        self.start("a", "--repeat")
        ar.resume()     # a switch may start the unit any time
        self.assertEqual((self.launched, len(self.log("a"))), (["a"], 1))
        rec = ar.load("a")
        ar.save({**rec, "started": rec["started"] - 3 * 86400})
        self.assertEqual(self.restart(), [])
        self.assertIn("older than 2 days", self.log("a")[-1])

    def test_a_broken_record_keeps_nobody_down(self):
        self.start("b", "--repeat")
        for name, text in (("a", "{"), ("a2", '{"name": "a2"}')):
            with open(ar.record_path(name), "w") as f:
                f.write(text)
        self.assertEqual(self.restart(), ["b"])
        self.start("c")

    def test_a_failed_look_is_reported_for_another_try(self):
        self.start("a")
        self.running.clear()
        with mock.patch.object(ar, "alive", side_effect=ar.subprocess.TimeoutExpired("systemctl", 60)):
            self.assertEqual(ar.resume(), 1)
        self.assertEqual(ar.resume(), 0)
        self.assertIn("cut off by a restart", self.log("a")[-1])

    def test_the_system_going_down_counts_too(self):
        self.start("a", "--repeat")
        self.running.clear()
        states = {"--user": "running\n", "--system": "stopping\n"}
        env = dict(EXIT_CODE="exited", EXIT_STATUS="1", SERVICE_RESULT="exit-code")
        with mock.patch.dict(os.environ, env), mock.patch.object(
                ar.subprocess, "run", side_effect=lambda argv, **_: mock.Mock(stdout=states[argv[1]])):
            ar.end("a")
        self.assertEqual(self.restart(), ["a"])

    def test_limits(self):
        self.start("a")
        self.assertEqual(ar.limits(ar.load("a")), ["MemoryMax=24G", "MemorySwapMax=4G", "OOMScoreAdjust=300"])
        self.start("b", "--memory", "30G", "-p", "OOMScoreAdjust=7")
        self.assertEqual((ar.load("b")["properties"], ar.limits(ar.load("b"))),
                         (["OOMScoreAdjust=7", "MemoryMax=30G"], ["MemorySwapMax=4G"]))
        for name, score in (("x-ship", 0), ("x-ship2", 0), ("x-land", 0), ("x-deploy", 0), ("x-shipping", 300), ("ship-x", 300)):
            self.start(name)
            self.assertIn(f"OOMScoreAdjust={score}", ar.limits(ar.load(name)), name)
        self.refused("c", "--memory", "much")
        with mock.patch.object(ar, "MEMORY_MOST", "24G"):
            self.start("d", "--memory", "24G")
            for more in (("--memory", "25G"), ("-p", "MemoryMax=infinity"), ("-p", "MemoryMax=90%")):
                self.refused("e", *more)

    def refused(self, name, *flags):
        with mock.patch("sys.stderr"), self.assertRaises(SystemExit):
            self.start(name, *flags)

    def test_hermes_home_goes_along(self):
        with mock.patch.dict(os.environ, {"HERMES_HOME": "/h", "HERMES_MANAGED_DIR": "/old", "HERMES_RPC_TOKEN": "secret"}):
            self.start("a", "-E", "X=own")
        kept = ar.load("a")["env"]
        self.assertEqual((kept["HERMES_HOME"], kept["X"]), ("/h", "own"))
        self.assertFalse({"HERMES_RPC_TOKEN", "HERMES_MANAGED_DIR"} & kept.keys())
        # the rest as it is when the job starts; what the caller had wins
        seen = {}
        user = ar.pwd.getpwuid(os.getuid()).pw_name
        with tempfile.TemporaryDirectory() as d, mock.patch.object(ar, "AGENT_ENV", d), mock.patch.object(ar.os, "dup2"), \
                mock.patch.object(ar.os, "execvpe", side_effect=lambda f, a, env: seen.update(env)):
            with open(f"{d}/{user}.json", "w") as f:
                f.write('{"HERMES_HOME": "/default", "HERMES_MANAGED_DIR": "/new", "X": "theirs"}')
            ar.run_job("a")
        self.assertEqual((seen["HERMES_HOME"], seen["HERMES_MANAGED_DIR"], seen["X"]), ("/h", "/new", "own"))

    def test_planned_runs_once_at_its_time(self):
        self.now = 1_000_000
        self.start("a", "--in", "1h")
        self.assertEqual((self.armed, self.launched), (["a"], []))
        self.now += 1800
        self.assertEqual(ar.resume("a"), 1)     # the clock was set back: again in a minute
        self.assertEqual((self.restart(), self.armed), ([], ["a"]))
        ar.resume()
        self.assertEqual(self.armed, ["a"])
        self.now += 1800
        ar.resume("a")
        self.assertEqual((self.launched, ar.load("a")["state"]), (["a"], "running"))
        self.running.discard("a")   # the timer's second look says nothing of a restart
        ar.resume("a")
        self.assertEqual(len(self.log("a")), 2)
        self.assertEqual(self.restart(), [])
        self.assertIn("not marked --repeat", self.log("a")[-1])

    def test_planned_time_passed_while_down(self):
        self.now = 1_000_000
        self.start("a", "--in", "1h")
        self.start("b", "--in", "1h", "--no-later-than", "30m")
        self.now += 3 * 86400
        self.assertEqual(self.restart(), ["a"])
        self.assertRegex(self.log("a")[-1], "start .*, late: was planned for ")
        self.assertRegex(self.log("b")[-1], "^agent-run: ended, not started: too late ")
        self.assertEqual(self.restart(), [])

    def test_planned_repeat_counts_from_its_start(self):
        self.now = 1_000_000
        self.start("a", "--in", "9d", "--repeat", "--no-later-than", "1h")
        self.now += 9 * 86400
        self.assertEqual(self.restart(), ["a"])
        self.assertEqual(self.restart(), ["a"])
        self.now += 3601
        self.assertEqual(self.restart(), [])
        self.assertIn("not repeated: was planned for", self.log("a")[-1])

    def test_planned_during_a_shutdown_waits_for_the_restart(self):
        self.now = 1_000_000
        self.start("a", "--in", "1m")
        self.start("b", "--in", "1m")
        self.now += 60
        refused = ar.subprocess.CalledProcessError(1, "systemd-run")
        with mock.patch.object(ar, "stopping", side_effect=[False, True]), mock.patch.object(ar, "launch", side_effect=refused):
            ar.resume("b")
        self.stopping = True
        ar.resume("a")
        self.assertEqual((self.launched, ar.load("a")["state"], ar.load("b")["state"]), ([], "planned", "planned"))
        self.stopping = False
        self.assertEqual(self.restart(), ["a", "b"])

    def test_planned_without_an_answer_from_systemd_run(self):
        self.now = 1_000_000
        for name, runs in (("a", True), ("b", False)):
            self.start(name, "--in", "1m")
            self.now += 60
            if runs:
                self.running.add(name)
            self.stopping = False
            slow = ar.subprocess.TimeoutExpired("systemd-run", 90)
            with mock.patch.object(ar, "stopping", side_effect=[False, True]), mock.patch.object(ar, "launch", side_effect=slow):
                ar.resume(name)     # never planned again: it may have been started
        self.assertEqual(ar.load("a")["state"], "running")
        self.assertRegex(ar.load("b")["state"], "^ended, not started")

    def test_the_timer(self):
        self.now = 1_000_000
        for at, after in ((1_000_060, 65), (999_990, 5)):   # past: only --on-active still comes
            with mock.patch.object(ar.subprocess, "run") as run:
                ARM({"name": "a", "at": at})
            argv = run.call_args[0][0]
            self.assertTrue({"--unit=agent-run-at-a", f"--on-calendar=@{at}", f"--on-active={after}"} <= set(argv), argv)
            self.assertEqual(argv[-3:], [ar.LASTING, "_due", "a"])
        with mock.patch.object(ar.subprocess, "run") as run:
            UNARM("a")
        self.assertEqual(run.call_args[0][0][-2:], ["agent-run-at-a.timer", "agent-run-at-a.service"])
        # its service waits for another try: no second timer
        self.start("a", "--in", "1h")
        self.running = {"agent-run-at-a"}
        ar.resume()
        self.assertEqual(self.armed, ["a"])

    def test_planned_finds_the_programs_of_its_start(self):
        self.now = 1_000_000
        with mock.patch.dict(os.environ, {"PATH": "/then"}):
            self.start("a", "--in", "1m")
            self.start("b")
        seen = []
        with mock.patch.object(ar, "agent_env", return_value={"PATH": "/now"}), mock.patch.object(ar.os, "dup2"), \
                mock.patch.object(ar.os, "execvpe", side_effect=lambda f, a, env: seen.append(env["PATH"])):
            ar.run_job("a")
            ar.run_job("b")
        self.assertEqual(seen, ["/then:/now", "/then"])

    def test_planned_that_cannot_start_says_so(self):
        self.now = 1_000_000
        self.start("a", "--in", "1m")
        self.now += 60
        with mock.patch.object(ar, "launch", side_effect=ar.subprocess.CalledProcessError(1, "systemd-run")):
            ar.resume("a")
        self.assertRegex(self.log("a")[-1], "^agent-run: ended, not started: ")
        self.assertEqual(self.restart(), [])

    def test_cancel_and_names(self):
        self.now = 1_000_000
        self.start("a", "--in", "20d")
        self.now += 15 * 86400
        self.start("other")     # clears old records, not plans
        self.refused("a")
        self.refused("a", "--in", "1h")
        self.assertEqual(ar.cancel("a"), 0)
        self.assertEqual(self.running, {"other"})
        self.now += 6 * 86400
        self.assertEqual((ar.resume("a"), self.restart()), (0, []))
        self.assertRegex(self.log("a")[-1], "^agent-run: ended, not started: cancelled ")
        for name in ("a", "other", "none"):
            with self.assertRaises(SystemExit):
                ar.cancel(name)
        self.start("a", "--in", "1h")

    def test_times(self):
        utc = 1798860600    # 2027-01-02 03:30 UTC
        with mock.patch.dict(os.environ, {"TZ": "XXX-7"}):
            ar.time.tzset()
            for text in ("2027-01-02 10:30", "2027-01-02T10:30:00", "2027-01-02 03:30Z", "2027-01-02 03:30 UTC",
                         "2027-01-02 04:30 +01:00", "2027-01-02 04:30 Europe/Berlin"):
                self.assertEqual(ar.moment(text), utc, text)
            self.assertEqual(ar.stamp(utc), "2027-01-02 10:30:00+07:00")
        ar.time.tzset()
        self.assertEqual([ar.span(t) for t in ("90s", "1h30m", "2d", "", "3", "h", "1m1h")],
                         [90, 5400, 172800, None, None, None, None])
        self.now = utc
        for flags in (["--at", "2027-01-02 03:30Z"], ["--at", "2027-01-03"], ["--at", "tomorrow"], ["--in", "3"], ["--in", "0m"],
                      ["--at", "2027-01-03 10:00 Mars/Base"], ["--at", "2027-01-03 10:00Z UTC"], ["--no-later-than", "1h"],
                      ["--in", "1h", "--at", "2027-01-03 10:00"], ["--in", "1h", "--no-later-than", "2027-01-02 04:00Z"],
                      ["--in", "1h", "--no-later-than", "0m"],
                      ["--in", "99999999d"]):
            self.refused("a", *flags)
        self.assertEqual(self.armed, [])

    def test_memory_reason(self):
        manager = "/user.slice/user-1.slice/user@1.service"
        for events, text in (("oom 2\noom_kill 1\n", "reached its own limit of 16.0G"),
                             ("oom 0\noom_kill 1\n", "used up to 2.0G.*all jobs together"), ("oom 0\noom_kill 0\n", "^$")):
            for below in ("", "/.control"):
                files = {"/proc/self/cgroup": f"0::{manager}/app.slice/a.service{below}\n"}
                # the manager's own figures count every job's: not to be read
                for unit, ev, peak, most in ((f"{manager}/app.slice/a.service", events, 2 << 30, 16 << 30),
                                             (manager, "oom 5\noom_kill 9\n", 30 << 30, "max")):
                    files |= {f"/sys/fs/cgroup{unit}/memory.events": ev, f"/sys/fs/cgroup{unit}/memory.peak": f"{peak}\n",
                              f"/sys/fs/cgroup{unit}/memory.max": f"{most}\n"}
                with mock.patch("builtins.open", side_effect=lambda path, *_: io.StringIO(files[path])):
                    self.assertRegex(ar.out_of_memory("a"), text)
                    self.assertEqual(ar.out_of_memory("other"), "")

    def test_names_and_double_start(self):
        with self.assertRaises(SystemExit):
            self.start("../x")
        self.start("a")
        with self.assertRaises(SystemExit):
            self.start("a")

    def test_line_after_unfinished_output(self):
        self.start("a")
        with open(ar.load("a")["log"], "a") as f:
            f.write("50 %")
        self.restart()
        self.assertEqual(self.log("a")[1], "50 %")


if __name__ == "__main__":
    unittest.main()
