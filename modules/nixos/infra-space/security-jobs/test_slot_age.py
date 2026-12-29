"""Unit tests of ./slot_age.py (run at build, ./slot-age.nix)."""

import datetime
import os
import subprocess
import tempfile
import unittest

import slot_age

HASH = "0" * 32
TODAY = datetime.date(2026, 12, 29)
CONFIG = {
    "machines": ["som", "nas", "amy"],
    "owners": {"som": {"web": "carol", "db": "carol", "alice": "alice"}, "nas": {"bob": "bob"}},
}


def system(version, name="nixos"):
    return f"{HASH}-nixos-system-{name}-{version}"


OLD, OLDER, NEW = "26.11.20261110.bbbbbbb", "26.11.20260901.ccccccc", "27.05.20261220.ddddddd"


class SlotAge(unittest.TestCase):
    def go(self, som, state=None, nas="end\n", file=None):
        self.filed = []
        answers = {"som": None if som is None else "".join(f"{n} {s}\n" for n, s in som.items()) + "end\n", "nas": nas}
        return slot_age.run(
            CONFIG, state or {}, TODAY, ask=answers.get, file=file or (lambda t: self.filed.append(t) or True)
        )

    def test_told_once_until_it_changes(self):
        state, *_ = self.go({"alice": system(OLD)})
        self.assertEqual(len(self.filed), 1)
        self.assertIn("alice (alice, nixpkgs of 10 Nov 2026)", self.filed[0])
        self.assertIn("updates nixpkgs", self.filed[0])
        # rebuilt with the same nixpkgs: another path, no news
        state, *_ = self.go({"alice": "1" * 32 + system(OLD)[32:]}, state)
        self.assertEqual(self.filed, [])
        # moved, still too old
        state, *_ = self.go({"alice": system("26.11.20261120.aaaaaaa")}, state)
        self.assertEqual(len(self.filed), 1)
        # current: forgotten, so it is told of again when that is old
        state, *_ = self.go({"alice": system(NEW)}, state)
        self.assertEqual((self.filed, state), ([], {}))

    def test_thirty_days(self):
        self.go({"alice": system("26.11.20261129.aaaaaaa")})
        self.assertEqual(self.filed, [])
        self.go({"alice": system("26.11.20261128.aaaaaaa")})
        self.assertEqual(len(self.filed), 1)

    def test_one_line_for_all_oldest_first(self):
        self.go({"alice": system(OLD), "db": system(OLDER), "web": system(OLDER), "x": system(OLD)})
        (line,) = self.filed
        self.assertIn("db, web (carol, nixpkgs of 1 Sep 2026); alice (alice, ", line)
        self.assertIn("x (owner not noted, ", line)

    def test_many_slots_are_not_cut(self):
        self.go({f"slot-{i}": system(f"26.11.202610{i:02}.aaaaaaa") for i in range(1, 25)})
        self.assertGreater(len(self.filed), 1)
        self.assertTrue(all(len(t) <= 600 for t in self.filed))
        self.assertTrue(all(sum(f"slot-{i} (" in t for t in self.filed) == 1 for i in range(1, 25)))

    def test_a_name_without_a_date(self):
        for version in ("26.11.19700101.dirty", "27.05pre-git", "26.11.20269999.aaaaaaa"):
            state, *_ = self.go({"alice": system(version)})
            self.assertIn("alice (alice, age of its nixpkgs unknown)", self.filed[0])
            self.go({"alice": system(version)}, state)
            self.assertEqual(self.filed, [])

    def test_no_answer_forgets_nothing(self):
        state = {"som/alice": "20261110.bbbbbbb"}
        for som, nas in ((None, "end\n"), ({}, "bob half a li")):
            keep, _, _, unread = self.go(som, state, nas)
            self.assertEqual((keep, self.filed), (state, []))
            self.assertEqual(unread, ["som"] if som is None else ["nas"])
        # amy has no slots: offline is no news

    def test_one_missed_try_is_no_silence(self):
        def answers(*codes):
            left = list(codes)

            def run(*_, **__):
                code = left.pop(0)
                if code is None:
                    raise subprocess.TimeoutExpired("ssh", 1)
                return subprocess.CompletedProcess([], code, stdout="end\n")

            return run

        self.assertEqual(slot_age.ask("nas", answers(255, None, 0), lambda _: None), "end\n")
        self.assertIsNone(slot_age.ask("nas", answers(*[255] * slot_age.TRIES), lambda _: None))

    def test_many_slots_of_one_owner_are_not_cut(self):
        self.go({f"slot-{i}": system(OLD) for i in range(80)})
        self.assertTrue(all(len(t) <= 600 and t.endswith("rebuilds it.") for t in self.filed))
        self.assertEqual(sum(t.count("slot-") for t in self.filed), 80)

    def test_only_what_was_filed_is_remembered(self):
        old = {f"slot-{i}": system(f"26.11.202610{i:02}.aaaaaaa") for i in range(1, 25)}
        self.go(old)
        lines = len(self.filed)
        self.assertGreater(lines, 1)
        seen = []
        state, _, failed, _ = self.go(old, file=lambda t: seen.append(t) or len(seen) != 1)
        self.assertEqual(failed, seen[:1])
        self.go(old, state)
        self.assertEqual(self.filed, failed)

    def test_the_hosts_side(self):
        """REMOTE against made-up profiles: links are read, never followed."""
        with tempfile.TemporaryDirectory() as d:
            root = f"{d}/per-container"

            def link(slot, name, to):
                os.makedirs(f"{root}/{slot}", exist_ok=True)
                os.symlink(to, f"{root}/{slot}/{name}")

            link("a", "system", "system-7-link")
            link("a", "system-7-link", "/nix/store/" + system(OLD))
            link("stopped", "system", "system-1-link")
            link("stopped", "system-1-link", "/nix/store/" + system(OLD))
            os.makedirs(f"{root}/space")
            os.symlink("/secret/name", f"{d}/host-link")
            link("sly", "system", "../../host-link")
            link("text", "system", "/x/two words\nend")
            os.makedirs(f"{d}/bin")
            with open(f"{d}/bin/systemctl", "w") as f:
                f.write('#!/bin/sh\n[ "$3" != container@stopped ]\n')
            os.chmod(f"{d}/bin/systemctl", 0o755)
            script = slot_age.REMOTE.replace("/nix/var/nix/profiles/per-container", root)
            self.assertNotEqual(script, slot_age.REMOTE)
            out = subprocess.run(
                ["bash", "-s"],
                input=script,
                capture_output=True,
                text=True,
                check=True,
                env={"PATH": f"{d}/bin:{os.environ['PATH']}"},
            ).stdout
        self.assertEqual(slot_age.slots(out), {"a": system(OLD), "sly": "host-link", "text": "two_words_end"})


if __name__ == "__main__":
    unittest.main()
