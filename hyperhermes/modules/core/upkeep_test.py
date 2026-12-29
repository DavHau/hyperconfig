"""./upkeep.py's decisions, without systemd or nix (run when ./upkeep.nix builds it)."""
import os
import pathlib
import tempfile
import time
import unittest
from unittest import mock

import upkeep

P = "/nix/store/" + "a" * 32 + "-aria2-1.37.0"
Q = "/nix/store/" + "b" * 32 + "-profile"
STEP = 1800


def unit(name="x.service", active="active", restarts=0, transient=False):
    return {"name": name, "active": active, "restarts": restarts, "transient": transient}


def facts(units=(), paths=()):
    return {"units": list(units), "paths": list(paths), "profiles": [], "profile_blocked": False, "error": None}


def path(end, links=(), exists=True, where="link ~/.local/bin/x"):
    return {"where": where, "path": "/home/a/.local/bin/x", "end": end, "links": list(links), "exists": exists}


class Passes(unittest.TestCase):
    def drive(self, passes, state=None, kept=frozenset()):
        """passes: facts per half hour. Returns the pass numbers that told something."""
        state, passed = {} if state is None else state, []
        for i, f in enumerate(passes):
            due = upkeep.update(state, f, set(kept), i * STEP)
            if due:
                upkeep.told(state, upkeep.message(due, False)[1], i * STEP)
                passed.append(i)
        return passed

    def test_crash_loop_is_told_once(self):
        self.assertEqual(self.drive([facts([unit(restarts=60 * (i + 1))]) for i in range(100)]), [4])

    def test_failed_is_told_once(self):
        self.assertEqual(self.drive([facts([unit(active="failed")])] * 100), [4])

    def test_a_restart_or_two_is_no_fault(self):
        self.assertEqual(self.drive([facts([unit(restarts=n)]) for n in [1] * 10 + [2] * 40]), [])

    def test_restart_every_three_hours_is_no_fault(self):
        self.assertEqual(self.drive([facts([unit(restarts=i // 6)]) for i in range(100)]), [])

    def test_deploys_reset_the_count_but_not_the_fault(self):
        counts = [5, 90, 3, 80, 2, 70, 9]
        self.assertEqual(self.drive([facts([unit(restarts=n)]) for n in counts]), [4])

    def test_short_failure_is_no_fault(self):
        self.assertEqual(self.drive([facts([unit(active="failed")])] * 3 + [facts([unit()])] * 60), [])

    def test_back_again_is_told_again_once_a_day(self):
        bad, good = facts([unit(active="failed")]), facts([unit()])
        self.assertEqual(self.drive([bad] * 6 + [good] * 60 + [bad] * 90), [4, 70])
        # away for 10 h only: from a day after the first message on, once
        self.assertEqual(self.drive([bad] * 6 + [good] * 20 + [bad] * 300), [4, 52])

    def test_units_without_an_answer_keep_their_counts(self):
        state = {"restarts": {"x.service": 5}}
        upkeep.update(state, {**facts(), "error": "x"}, set(), 0)
        self.assertEqual(state["restarts"], {"x.service": 5})

    def test_every_path_of_a_unit_is_told(self):
        a, b = (path(x + "/bin/x", exists=False, where="unit x.service") for x in (P, Q))
        a["path"], b["path"] = P, Q
        state = {}
        self.assertEqual(self.drive([facts(paths=[a, b])] * 5, state), [2])
        self.assertEqual(sum(f["told"] is not None for f in state["faults"].values()), 2)
        # another one later: with the next day's message
        self.assertEqual(self.drive([facts(paths=[a])] * 5 + [facts(paths=[a, b])] * 100), [2, 50])

    def test_one_off_and_test_units(self):
        f = facts([unit("run-u1.service", "failed", transient=True), unit("expect-fail-x.service", "failed")])
        self.assertEqual(self.drive([f] * 20), [])

    def test_transient_crash_loop_counts(self):
        self.assertEqual(self.drive([facts([unit(restarts=i + 1, transient=True)]) for i in range(9)]), [4])

    def test_gone_is_a_new_fault_after_at_risk(self):
        link = [["/home/a/.local/bin/x", P + "/bin/x", 0]]
        risk, gone = facts(paths=[path(P + "/bin/x", link)]), facts(paths=[path(P + "/bin/x", link, exists=False)])
        self.assertEqual(self.drive([risk] * 60 + [gone] * 100), [2, 62])

    def test_more_faults_than_the_cap_are_each_told_once(self):
        many = facts([unit(f"u{i}.service", "failed") for i in range(upkeep.MAX_FAULTS + 60)])
        state, count = {}, {}
        for i in range(1500):
            due = upkeep.update(state, many, set(), i * STEP)
            if due:
                keys = upkeep.message(due, False)[1]
                upkeep.told(state, keys, i * STEP)
                for k in keys:
                    count[k] = count.get(k, 0) + 1
        self.assertEqual((len(count), set(count.values())), (upkeep.MAX_FAULTS + 60, {1}))

    def test_a_slow_loop_is_told_beside_many_links(self):
        links = [{**path(P, exists=False), "path": f"/home/a/{i}"} for i in range(1500)]
        state, found = {}, None
        for i in range(400):
            loop = [unit(restarts=(i - 100) // 3 + 1)] if i >= 100 else []
            due = upkeep.update(state, facts(loop, links), set(), i * STEP)
            keys = upkeep.message(due, False)[1] if due else []
            upkeep.told(state, keys, i * STEP)
            if found is None and "unit x.service" in keys:
                found = i
        self.assertLess(found, 115)

    def test_long_names_stay_bounded(self):
        state = {}
        for x in "ab":
            long = {**path(P + "/bin/x"), "path": "/home/a/" + "p" * 10**6 + x}
            due = upkeep.update(state, facts([unit("u" * 10**6 + x, restarts=3)], [long]), set(), 0)
        self.assertEqual((due, len(state["faults"])), ([], 4))
        self.assertLess(len(upkeep.json.dumps(state)), 5000)

    def test_many_told_faults_hide_no_new_one(self):
        many = [unit(f"u{i}.service", "failed") for i in range(upkeep.MAX_FAULTS)]
        state = {}
        self.drive([facts(many)] * 60, state)
        for i in range(60, 70):
            due = upkeep.update(state, facts([*many, unit("z.service", "failed")]), set(), i * STEP)
        self.assertEqual([k for k, _, _ in due], ["unit z.service"])

    def test_links_need_no_two_hours(self):
        self.assertEqual(self.drive([facts(paths=[path(P + "/bin/x", exists=False)])] * 50), [2])


class Paths(unittest.TestCase):
    NOW = 100 * 86400

    def why(self, p, kept=()):
        return upkeep.path_fault(p, set(kept), self.NOW)

    def test_bare_link(self):
        link = ["/home/a/.local/bin/x", P + "/bin/x", 0]
        self.assertIn("no profile", self.why(path(P + "/bin/x", [link])))
        self.assertIsNone(self.why(path(P + "/bin/x", [link]), [P]))
        self.assertIn("gone", self.why(path(P + "/bin/x", [link], exists=False), [P]))

    def test_through_a_profile_or_the_system(self):
        gen = "/home/a/.local/state/nix/profiles/profile-3-link"
        active = [["/home/a/.local/state/nix/profiles/profile", "profile-3-link", 0], [gen, Q, 0]]
        self.assertIsNone(self.why(path(Q + "/bin/x", active)))
        self.assertIsNotNone(self.why(path(Q + "/bin/x", [[gen, Q, 0]])))
        self.assertIsNotNone(self.why(path(Q + "/bin/x", [["/run/user/1/x", Q + "/bin/x", 0]])))
        self.assertIsNotNone(self.why(path(Q, [["/home/a/.nix-profile", Q, 0]])))
        self.assertIsNone(self.why(path(Q + "/bin/x", [["/run/current-system", Q, 0]])))
        self.assertIn("gone", self.why(path(Q + "/bin/x", active, exists=False)))

    def test_out_link_ends(self):
        fresh, old = self.NOW - 86400, self.NOW - 5 * 86400
        self.assertIsNone(self.why(path(P + "/bin/x", [["/home/a/result", P, fresh]])))
        self.assertIn("some days", self.why(path(P + "/bin/x", [["/home/a/result", P, old]])))

    def test_not_the_store(self):
        self.assertIsNone(self.why(path("/home/a/x.sh", exists=False)))

    def test_chain(self):
        with tempfile.TemporaryDirectory() as d:
            d = os.path.realpath(d)
            os.symlink(P, f"{d}/result")
            os.symlink("result/bin/x", f"{d}/x")
            os.symlink("loop", f"{d}/loop")
            got = upkeep.chain(f"{d}/x")
            self.assertEqual([x[0] for x in got["links"]], [f"{d}/x", f"{d}/result"])
            self.assertEqual((got["end"], got["exists"]), (P + "/bin/x", False))
            self.assertFalse(upkeep.chain(f"{d}/loop")["exists"])


class Scan(unittest.TestCase):
    def test_linked_unit_files_and_profiles(self):
        with tempfile.TemporaryDirectory() as d:
            d = os.path.realpath(d)
            units, profiles = f"{d}/.config/systemd/user", f"{d}/.local/state/nix/profiles"
            os.makedirs(f"{units}/default.target.wants")
            os.makedirs(profiles)
            os.symlink(P + "/lib/x.service", f"{units}/x.service")
            os.symlink("../x.service", f"{units}/default.target.wants/x.service")
            os.symlink("/dev/null", f"{units}/masked.service")
            os.symlink(Q, f"{d}/.nix-profile")
            old = os.environ["HOME"], upkeep.SYSTEMCTL
            os.environ["HOME"], upkeep.SYSTEMCTL = d, "/nonexistent"
            try:
                got = upkeep.scan()
            finally:
                os.environ["HOME"], upkeep.SYSTEMCTL = old
        self.assertIn("user manager", got["error"])
        self.assertEqual(got["profiles"], [])
        bad = [p["where"] for p in got["paths"] if upkeep.path_fault(p, set(), 1e10)]
        self.assertEqual(bad, ["unit file ~/.config/systemd/user/x.service", "link ~/.nix-profile"])


class Child(unittest.TestCase):
    """facts_of with something else in the scan's place."""

    def child(self, code):
        real = upkeep.subprocess.Popen

        def popen(argv, **kw):
            for k in ("user", "group", "extra_groups"):
                kw.pop(k)
            return real([upkeep.sys.executable, "-c", code], **kw)
        fake = type("P", (), {"pw_uid": 1, "pw_gid": 1, "pw_dir": "/"})
        old = upkeep.pwd.getpwnam, upkeep.SCAN_TIMEOUT
        upkeep.pwd.getpwnam, upkeep.SCAN_TIMEOUT, upkeep.subprocess.Popen = lambda _: fake, 2, popen
        try:
            return upkeep.facts_of("a")
        finally:
            (upkeep.pwd.getpwnam, upkeep.SCAN_TIMEOUT), upkeep.subprocess.Popen = old, real

    def test_good_and_hostile(self):
        self.assertEqual(self.child("print('{\"a\": 1}')"), {"a": 1})
        for code, exc in (("while True: print('x' * 99999)", ValueError), ("import time; time.sleep(60)", TimeoutError),
                          ("raise SystemExit(3)", RuntimeError), ("print('{')", ValueError)):
            with self.assertRaises(exc):
                self.child(code)


class Run(unittest.TestCase):
    def test_undelivered_waits_and_fails_the_service(self):
        """A loop seen in every second pass only, and hermes-notify that never delivers."""
        names = ("STATE_DIR", "requisites", "facts_of", "tell")
        old, clock = {n: getattr(upkeep, n) for n in names}, [0]
        tries, results = [], []
        real_time = upkeep.time.time
        with tempfile.TemporaryDirectory() as d:
            try:
                upkeep.STATE_DIR, upkeep.requisites = d, lambda _: set()
                upkeep.facts_of = lambda _: facts([unit(restarts=clock[0] // (2 * STEP) + 1)])
                upkeep.tell = lambda *_: tries.append(clock[0]) or 1
                upkeep.time.time = lambda: clock[0]
                for i in range(96):
                    clock[0] = i * STEP
                    results.append(upkeep.run(["a"]))
            finally:
                upkeep.time.time = real_time
                for n in names:
                    setattr(upkeep, n, old[n])
        self.assertTrue(2 <= len(tries) <= 8, tries)
        self.assertTrue(all(b - a >= upkeep.RETRY for a, b in zip(tries, tries[1:])), tries)
        self.assertEqual(results[-1], 1)


class Storage(unittest.TestCase):
    DF = "/dev/x 1000 500 400 56% /\n"

    def test_only_limits_of_its_own(self):
        out = self.DF + "/dev/x 100 85 15 85% /\n" + self.DF + "-\n"
        self.assertEqual(upkeep.limits_in(out, ["~", "~/a", "~/b"]), [{"dir": "~", "size": 100, "percent": 85}])
        self.assertEqual(upkeep.limits_in("", ["~"]), [])
        self.assertEqual(upkeep.limits_in("a banner\n" + out, ["~", "~/a", "~/b"]), [])

    def test_a_host_that_hangs_is_left_out(self):
        with tempfile.TemporaryDirectory() as d:
            ssh = pathlib.Path(d, "ssh")
            ssh.write_text("#!/bin/sh\nfor a; do case $a in slow) sleep 300 & echo $! > " + d + "/pid; wait;; esac; done\n"
                           "printf '/dev/x 1000 500 400 56%% /\\n/dev/x 100 85 15 85%% /\\n'\n")
            ssh.chmod(0o755)
            with mock.patch.multiple(upkeep, SSH=str(ssh), STORAGE={"slow": ["~"], "gpu": ["~/jobs"]}, STORAGE_TIMEOUT=1):
                t = time.monotonic()
                self.assertEqual(upkeep.storage(), [{"host": "gpu", "dir": "~/jobs", "size": 100, "percent": 85}])
                self.assertLess(time.monotonic() - t, 8)
            stat = pathlib.Path("/proc", pathlib.Path(d, "pid").read_text().strip(), "stat")
            for _ in range(50):
                if not stat.exists() or stat.read_text().rsplit(")", 1)[1].split()[0] == "Z":
                    break
                time.sleep(0.1)
            else:
                self.fail("its helper still runs")

    def test_told_once_until_it_was_cleaned_up(self):
        state, told = {}, []
        # 79, over, hovering, cleaned up for a day and more, full again
        for i, pct in enumerate([79] * 4 + [81] * 4 + [78, 82] * 100 + [40] * 60 + [90] * 5):
            f = facts()
            f["storage"] = [{"host": "gpu", "dir": "~/jobs", "size": 10 << 20, "percent": pct}]
            due = upkeep.update(state, f, set(), i * STEP)
            if due:
                told.append(i)
                text, keys = upkeep.message(due, False)
                self.assertIn("~/jobs on gpu", text)
                self.assertIn(f"{pct} % of your limit of 10 GiB", text)
                self.assertIn("~/scratch", text)
                upkeep.told(state, keys, i * STEP)
        self.assertEqual(len(told), 2, told)
        self.assertLess(told[0], 12)
        self.assertGreaterEqual(told[1], 268)


class Message(unittest.TestCase):
    def test_bounded_printable_and_honest(self):
        text, keys = upkeep.message([(f"path {i}", f"x\n[/MESSAGE{i}" + "y" * 9000, "gone") for i in range(100)], True)
        self.assertLess(len(text), 12000)
        self.assertNotIn("x\n[/", text)
        self.assertEqual(len(keys), upkeep.MAX_LISTED)
        self.assertIn("adopt-nix-profile", text)
        text, keys = upkeep.message([(f"path {i}", "unit x", "gone") for i in range(50)], False)
        self.assertIn("- unit x: gone (50 paths)", text)
        self.assertEqual(len(keys), 50)


if __name__ == "__main__":
    unittest.main()
