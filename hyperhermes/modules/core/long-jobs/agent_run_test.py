"""./agent-run.py's records and verdicts with a stubbed systemd (run when ./package.nix builds it)."""
import os
import shutil
import tempfile
import unittest
from unittest import mock

import agent_run as ar


class Jobs(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.running, self.launched = set(), []
        for name, value in (("STATE", f"{tmp.name}/state"), ("alive", lambda n: n in self.running),
                            ("launch", self.launch)):
            p = mock.patch.object(ar, name, value)
            p.start()
            self.addCleanup(p.stop)

    def launch(self, rec):
        self.launched.append(rec["name"])
        self.running.add(rec["name"])

    def start(self, name, *flags):
        with mock.patch("sys.argv", ["agent-run", "--name", name, *flags, "--", "true"]):
            return ar.main()

    def restart(self):
        self.running.clear()
        self.launched.clear()
        ar.resume()
        return self.launched

    def end(self, name, manager, **env):
        self.running.discard(name)
        done = mock.Mock(stdout=manager + "\n")
        with mock.patch.dict(os.environ, env), mock.patch.object(ar.subprocess, "run", return_value=done):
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
