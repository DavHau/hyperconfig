import json
import os
import socket
import tempfile
import threading
import unittest
import unittest.mock
from pathlib import Path

import inspect_apk
import release
from release import Refused

HEAD = "a" * 40
NAME = "pebble-link"
STAMP = {"host": "h", "port": 443, "certificates": ["c"]}
GOOD = {"package": "app", "versionCode": 3, "stamp": STAMP}


class Request(unittest.TestCase):
    def test_valid(self):
        self.assertEqual(release.parse_request(HEAD.encode() + b"\n"), HEAD)
        self.assertEqual(release.parse_request(b"\n"), "")

    def test_malformed(self):
        for bad in (b"", HEAD.encode(), b"abc123\n", b"A" * 40 + b"\n", b"main\n", b"--help\n", b" \n", b"\n\n",
                    HEAD.encode() + b" \n", HEAD.encode() + b"\n\n", b"../../etc/passwd\n", b"\xff" * 40 + b"\n",
                    b"git+https://example.org/x?rev=1\n", b"/nix/store/x\n", ("\u0663" * 40).encode() + b"\n",
                    HEAD.encode() + b"\r\n", b"\0" * 40 + b"\n", b"a" * 41 + b"\n"):
            with self.subTest(bad), self.assertRaises(Refused):
                release.parse_request(bad)


class App(unittest.TestCase):
    def test_app(self):
        self.assertEqual(release.check_app(GOOD, "app", STAMP), 3)
        for change in ({"package": "other"}, {"stamp": {**STAMP, "host": "x"}}, {"stamp": {**STAMP, "certificates": []}},
                       {"versionCode": 0}, {"versionCode": "3"}, {"versionCode": True}, {"versionCode": -1}, {"versionCode": None}):
            with self.subTest(change), self.assertRaises(Refused):
                release.check_app({**GOOD, **change}, "app", STAMP)

    def test_badging(self):
        self.assertEqual(inspect_apk.badging("package: name='a.b' versionCode='12' versionName='1' x\nmore"),
                         {"package": "a.b", "versionCode": 12})
        with self.assertRaises(SystemExit):
            inspect_apk.badging("sdkVersion:'26'\npackage: name='a.b' versionCode='12' x")

    def test_signers(self):
        a, b = "a" * 64, "b" * 64
        text = f"Signer #1 certificate SHA-256 digest: {a}\nV3 Signer: certificate SHA-256 digest: {a}\n"
        self.assertEqual(inspect_apk.signers(text), [a])
        self.assertEqual(inspect_apk.signers(text + f"Signer #2 certificate SHA-256 digest: {b}\n"), [a, b])


class Releases(unittest.TestCase):
    def setUp(self):
        t = tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.tmp = Path(t.name)
        self.dir = self.tmp / "releases"
        self.dir.mkdir()

    def package(self, name, content):
        d = self.tmp / name
        d.mkdir()
        (d / "pebble-link-1-unsigned.apk").write_text(content)
        return str(d)

    def test_order(self):
        a, b, a2 = self.package("a", "a"), self.package("b", "b"), self.package("a2", "a")
        release.accept(self.dir, 3, a, NAME)
        self.assertEqual(release.released(self.dir), {3: a})
        release.accept(self.dir, 3, a, NAME)  # again
        release.accept(self.dir, 3, a2, NAME)  # the same bytes from another build
        with self.assertRaisesRegex(Refused, "raise it"):
            release.accept(self.dir, 3, b, NAME)
        with self.assertRaisesRegex(Refused, "older"):
            release.accept(self.dir, 2, b, NAME)
        self.assertEqual(release.released(self.dir), {3: a})
        release.accept(self.dir, 10, b, NAME)  # numbers, not strings
        with self.assertRaisesRegex(Refused, "older"):
            release.accept(self.dir, 9, a, NAME)

    def test_gone(self):
        (self.dir / "7").symlink_to(self.tmp / "collected")
        self.assertEqual(release.released(self.dir), {})
        release.accept(self.dir, 7, self.package("a", "a"), NAME)
        with self.assertRaisesRegex(Refused, "gone"):
            release.accept(self.dir, 8, str(self.tmp / "missing"), NAME)
        self.assertEqual(list(release.released(self.dir)), [7])

    def test_package(self):
        with self.assertRaises(Refused):
            release.unsigned_apk(NAME, self.dir)
        p = Path(self.package("a", "a"))
        (p / "more").touch()
        with self.assertRaises(Refused):
            release.unsigned_apk(NAME, p)
        (p / "more").unlink()
        release.unsigned_apk(NAME, p)
        (self.tmp / "link").symlink_to(p)
        (p / "pebble-link-1-unsigned.apk").rename(self.tmp / "outside")
        (p / "pebble-link-1-unsigned.apk").symlink_to(self.tmp / "outside")
        other = Path(self.package("other", "a"))
        (other / "pebble-link-1-unsigned.apk").rename(other / "hermes-mobile-1-unsigned.apk")
        with self.assertRaises(Refused):
            release.unsigned_apk(NAME, other)
        # One person's app never passes for another's, nor for the first one's
        roman = Path(self.package("roman", "a"))
        (roman / "pebble-link-1-unsigned.apk").rename(roman / "pebble-link-roman-1-unsigned.apk")
        release.unsigned_apk("pebble-link-roman", roman)
        with self.assertRaises(Refused):
            release.unsigned_apk(NAME, roman)
        for bad in (p, self.tmp / "link"):
            with self.assertRaisesRegex(Refused, "plain file"):
                release.unsigned_apk(NAME, bad)


class Serve(unittest.TestCase):
    """The steps answer what they like; nothing but the expected gets through."""

    def ask(self, request, answers):
        calls = []

        def run(name, argv):
            calls.append((name, argv[1:]))
            if isinstance(answers.get(name), Exception):
                raise answers[name]
            return answers.get(name, "")

        with tempfile.TemporaryDirectory() as t, unittest.mock.patch.object(release, "run", run):
            os.mkdir(f"{t}/releases")
            cfg = {"steps": {n: [n] for n in ("resolve", "build", "inspect", "sign")}, "flake": "repo?rev=@commit@#x",
                   "name": NAME, "appId": "app", "stamp": STAMP, "releases": f"{t}/releases", "signed": t, "signer": "s", "lock": f"{t}/lock"}
            a, b = socket.socketpair()
            with a, b:
                thread = threading.Thread(target=release.serve, args=(cfg, b))
                thread.start()
                a.sendall(request)
                a.shutdown(socket.SHUT_WR)
                thread.join(20)
                b.close()
                with a.makefile("rb") as f:
                    lines = f.read().splitlines()
        return json.loads(lines[-1]), calls

    def test_malformed_runs_nothing(self):
        result, calls = self.ask(b"main\n", {})
        self.assertFalse(result["ok"])
        self.assertEqual(calls, [])

    def test_not_on_main_builds_nothing(self):
        result, calls = self.ask(HEAD.encode() + b"\n", {"resolve": Refused("not on main")})
        self.assertIn("not on main", result["error"])
        self.assertEqual(calls, [("resolve", [HEAD])])

    def test_wrong_answers(self):
        for answers in ({"resolve": "main"}, {"resolve": HEAD, "build": "/etc"},
                        {"resolve": HEAD, "build": f"/nix/store/{'a' * 32}-pebble-link-stamped/../x"}):
            with self.subTest(answers):
                result, calls = self.ask(b"\n", answers)
                self.assertIn("answered", result["error"])
                self.assertNotIn("sign", [c[0] for c in calls])

    def test_the_checked_commit_is_built(self):
        _, calls = self.ask(b"\n", {"resolve": HEAD, "build": "x"})
        self.assertEqual(calls, [("resolve", []), ("build", [f"repo?rev={HEAD}#x"])])


class Signed(unittest.TestCase):
    """What the signer left behind is checked before it is handed out."""

    def go(self, name="pebble-link-3", **signed):
        with tempfile.TemporaryDirectory() as t, unittest.mock.patch.object(release, "PACKAGE", release.re.compile(".*")):
            t = Path(t)
            (t / "releases").mkdir()
            (t / "p").mkdir()
            (t / f"p/{name}-unsigned.apk").write_text("app")

            def run(name, argv):
                if name == "sign" and signed.get("signs", True):
                    (t / "pebble-link-3.apk").write_text("signed app")
                info = {**GOOD, "signers": ["s"], **signed} if "--signed" in argv else GOOD
                return {"resolve": HEAD, "build": str(t / "p"), "inspect": json.dumps(info)}.get(name, "")

            cfg = {"steps": {n: [n] for n in ("resolve", "build", "inspect", "sign")}, "flake": "@commit@", "name": NAME, "appId": "app",
                   "stamp": STAMP, "releases": str(t / "releases"), "signed": str(t), "signer": "s"}
            with unittest.mock.patch.object(release, "run", run):
                return release.release(cfg, "", lambda _: None)

    def test_good(self):
        result, data = self.go()
        self.assertEqual((data, result["versionCode"], result["file"]), (b"signed app", 3, "pebble-link-3.apk"))

    def test_name_without_the_version(self):
        for name in ("pebble-link-2", "pebble-link-13", "pebble-link-3-1"):
            with self.subTest(name), self.assertRaisesRegex(Refused, "does not end in its versionCode"):
                self.go(name=name)

    def test_bad(self):
        for change in ({"signers": ["x"]}, {"signers": ["s", "x"]}, {"signers": []}, {"versionCode": 4}, {"signs": False}):
            with self.subTest(change), self.assertRaises(Refused):
                self.go(**change)


if __name__ == "__main__":
    unittest.main()
