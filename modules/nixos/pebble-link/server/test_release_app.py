"""`pebblectl release-app` against a stand-in release service and phone."""

import argparse
import hashlib
import json
import socket
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

import pebblectl

APK = b"signed" * 1000


class ReleaseApp(unittest.TestCase):
    def run_it(self, phone=2, code=3, installs=True, apk=APK, commit="", sign_only=False, error=None):
        """The result (or the exit message) and what was asked of the phone."""
        self.phone, self.calls, self.requests = phone, [], []
        with tempfile.TemporaryDirectory() as t:
            path = f"{t}/s"
            server = socket.socket(socket.AF_UNIX)
            server.bind(path)
            server.listen()

            def serve():
                c, _ = server.accept()
                with c, c.makefile("rb") as f:
                    self.requests.append(f.readline())
                    c.sendall(b'{"type": "progress", "text": "building"}\n')
                    if error:
                        c.sendall(json.dumps({"type": "result", "ok": False, "error": error}).encode() + b"\n")
                        return
                    c.sendall(json.dumps({"type": "result", "ok": True, "versionCode": code, "size": len(APK),
                                          "sha256": hashlib.sha256(APK).hexdigest()}).encode() + b"\n" + apk)

            def call(cmd, **args):
                self.calls.append(cmd)
                if cmd == "app.update":
                    self.assertEqual(args["blob"], APK)
                    self.assertGreaterEqual(args["wait"], 60, "a short loss of the link does not end a release")
                    if installs:
                        self.phone = code
                    return {}
                return {"phone": {"versionCode": self.phone}, "watches": [{"state": "connected"}]}

            thread = threading.Thread(target=serve, daemon=True)
            thread.start()
            a = argparse.Namespace(commit=commit, sign_only=sign_only, output=None, code=0)
            clock = iter(range(0, 100000, 100))
            try:
                with mock.patch.multiple(pebblectl, RELEASE_SOCKET=path, call=call, say=lambda _: None,
                                         upload=lambda p: Path(p).read_bytes()), \
                        mock.patch.object(pebblectl.time, "monotonic", lambda: next(clock)), \
                        mock.patch.object(pebblectl.time, "sleep"):
                    return pebblectl.release_app(a)
            except SystemExit as e:
                return e.code
            finally:
                server.close()

    def test_updates_the_phone(self):
        r = self.run_it()
        self.assertEqual((r["before"], r["phone"], r["watchConnected"]), (2, 3, True))
        self.assertEqual(self.calls, ["status", "app.update", "status"])
        self.assertEqual(self.requests, [b"\n"])

    def test_phone_is_current_or_newer(self):
        self.assertEqual(self.run_it(phone=3)["phone"], 3)
        self.assertNotIn("app.update", self.calls)
        self.assertIn("newer than 3", self.run_it(phone=4))
        self.assertNotIn("app.update", self.calls)

    def test_failures_leave_the_phone_alone(self):
        self.assertIn("not released: no", self.run_it(error="no"))
        self.assertIn("not arrive whole", self.run_it(apk=APK[:-1]))
        self.assertIn("full commit id", self.run_it(commit="main"))
        self.assertEqual(self.calls, [])

    def test_sign_only(self):
        self.assertEqual(self.run_it(sign_only=True, commit="a" * 40)["versionCode"], 3)
        self.assertEqual((self.calls, self.requests), ([], [b"a" * 40 + b"\n"]))

    def test_an_apply_survives_a_short_loss(self):
        """A phone that is away ends it at the first question; in the middle its return is worth a wait."""
        waits = []
        body = lambda *_: waits.append(json.loads(_[2])["wait"]) or [b'{"type": "result", "ok": true, "result": {}}']
        with mock.patch.object(pebblectl, "request", body), \
                mock.patch.object(pebblectl.declared, "Watch", lambda call, *_: call("status") or mock.Mock()):
            pebblectl.watch().call("app.start")
        self.assertEqual(waits, [pebblectl.REACH_SECONDS, pebblectl.RETURN_SECONDS])
        self.assertTrue(waits[0] < 5 <= 60 <= waits[1])

    def test_not_installed(self):
        self.assertIn("still runs versionCode 2", self.run_it(installs=False))


if __name__ == "__main__":
    unittest.main()
