"""workshop.py and gate.py with the real compiler and the maker's real firmware bundle, a scripted pebblectl, no emulator."""

import hashlib
import io
import json
import os
import shutil
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path

import gate

E = os.environ
PEBBLECTL = """#!/usr/bin/env python3
import json, os, sys
d = os.environ["FAKE"]
open(d + "/calls", "a").write(json.dumps(sys.argv[1:]) + "\\n")
s = json.load(open(d + "/status"))
if sys.argv[1] == "status": print(json.dumps(s)); sys.exit(0 if s else 1)
if sys.argv[1] in ("plan", "apply"):
    open(d + "/doc", "w").write(open(sys.argv[2]).read())
    print('{"items": []}'); sys.exit(int(os.environ.get("FAKE_CODE", 0)))
if sys.argv[1] == "flash":
    s["watches"][0]["firmware"] = os.environ["FAKE_BOOTS"]; json.dump(s, open(d + "/status", "w"))
    sys.exit(int(os.environ.get("FAKE_FLASH", 0)))
print("{}")
"""


class Workshop(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        (self.tmp / "bin").mkdir()
        (self.tmp / "bin/pebblectl").write_text(PEBBLECTL.replace("/usr/bin/env python3", shutil.which("python3")))
        (self.tmp / "bin/pebblectl").chmod(0o755)
        self.project, self.state = self.tmp / "project", self.tmp / "state"
        self.env = {**E, "PATH": f"{self.tmp}/bin:{E['PATH']}", "FAKE": str(self.tmp), "PEBBLE_PROJECT": str(self.project),
                    "PEBBLE_WORKSHOP_STATE": str(self.state), "PEBBLE_FIRMWARE_DIR": str(self.tmp / "fw"), "PEBBLE_EMU_STATE": str(self.tmp / "emu")}
        self.watch()

    def watch(self, **changes):
        w = {"state": "connected", "firmware": "v4.48.3", "board": "obelix_pvt", "battery": 80, "recoveryFirmware": "v4.9", "runningApp": "x"}
        (self.tmp / "status").write_text(json.dumps({"watches": [w | changes], "activeFace": {"uuid": "old-face"}}))

    def calls(self):
        p = self.tmp / "calls"
        out = [json.loads(x) for x in p.read_text().splitlines()] if p.exists() else []
        p.unlink(missing_ok=True)
        return out

    def run_(self, *args, code=0, **env):
        r = subprocess.run([f"{E['WORKSHOP']}/bin/pebble-workshop", *args], env=self.env | env, capture_output=True, text=True)
        self.assertEqual(r.returncode, code, r.stdout + r.stderr)
        return r.stdout + r.stderr

    def tried(self, pbw):
        """As `try` notes it after a run without a crash."""
        f = self.state / "tried.json"
        f.write_text(json.dumps([hashlib.sha256(Path(pbw).read_bytes()).hexdigest(), *(json.loads(f.read_text()) if f.exists() else [])]))

    def test_same_bytes_as_the_nix_build(self):
        self.run_("init")
        shutil.copytree(f"{E['WORKSHOP']}/share/pebble-workshop/sources/ahead", self.project / "faces/ahead", copy_function=shutil.copyfile)
        pbw = Path(self.run_("build", "ahead").splitlines()[0])
        self.assertEqual(pbw.read_bytes(), Path(E["AHEAD"]).read_bytes())

    def test_build(self):
        self.run_("init")
        one = self.run_("build", "example").splitlines()[0]
        self.assertNotIn("built in", self.run_("build", "example"))  # nothing changed
        self.assertIn("already", self.run_("init", code=1) + "already")
        source = self.project / "faces/example/src/c/main.c"
        source.write_text(source.read_text().replace("#define ACCENT GColorChromeYellow", "#define ACCENT GColorCyan"))
        self.assertNotEqual(one, self.run_("build", "example").splitlines()[0])
        source.write_text("this is no C")
        self.assertIn("faces/example/src/c/main.c", self.run_("build", "example", code=1))
        # another face has an id of its own, or it would replace the first on the watch
        self.run_("new", "second")
        ids = {json.loads((self.project / f"faces/{n}/package.json").read_text())["pebble"]["uuid"] for n in ("example", "second")}
        self.assertEqual(len(ids), 2)
        self.run_("new", "../x", code=1)

    def test_apply_and_back(self):
        self.run_("init")
        source = self.project / "faces/example/src/c/main.c"
        self.assertIn("nothing was applied", self.run_("undo", code=1))
        self.assertIn("not yet run on the emulated watch", self.run_("apply", code=1))
        self.assertNotIn("apply", [c[0] for c in self.calls()])
        docs = []
        for colour in ("GColorChromeYellow", "GColorCyan", "GColorRed"):
            text = source.read_text().splitlines()
            source.write_text("\n".join(f"#define ACCENT {colour}" if x.startswith("#define ACCENT") else x for x in text))
            self.tried(self.run_("build", "example").splitlines()[0])
            self.run_("apply")
            docs.append((self.tmp / "doc").read_text())
        self.assertEqual(len(set(docs)), 3)
        self.assertTrue(Path(json.loads(docs[0])["apps"]["example"]["pbw"]).exists())
        # a failed apply: back to the last good state, not the one before it
        source.write_text(source.read_text().replace("GColorRed", "GColorGreen"))
        self.tried(self.run_("build", "example").splitlines()[0])
        self.run_("apply", code=1, FAKE_CODE="1")
        for want in (docs[2], docs[1], docs[0]):
            self.run_("undo")
            self.assertEqual((self.tmp / "doc").read_text(), want)
        # before the first apply: the face the watch had
        self.calls()
        self.run_("undo")
        self.assertIn(["face", "old-face"], self.calls())
        self.assertIn("nothing was applied", self.run_("undo", code=1))

    def test_init_keeps_what_is_there(self):
        (self.project / "faces/example").mkdir(parents=True)
        (self.project / "NOTES.md").write_text("mine")
        secret = self.tmp / "secret"
        secret.write_text("x")
        secret.chmod(0o600)
        (self.project / "link").symlink_to(secret)
        self.assertIn("nothing changed", self.run_("init", code=1))
        self.assertEqual((self.project / "NOTES.md").read_text(), "mine")
        self.assertEqual(secret.stat().st_mode & 0o777, 0o600)

    def test_first_apply_fails(self):
        self.run_("init")
        self.tried(self.run_("build", "example").splitlines()[0])
        self.run_("apply", code=1, FAKE_CODE="1")
        self.watch(runningApp="fef82c82-7176-4e22-88de-35a3fc18d43f")
        self.assertIn("workout", self.run_("undo", code=1))
        self.watch()
        self.calls()
        self.run_("undo")
        self.assertIn(["face", "old-face"], self.calls())

    def test_plan_during_apply(self):
        """The one that sends reads a file of its own."""
        self.run_("init")
        self.tried(self.run_("build", "example").splitlines()[0])
        self.run_("apply")
        sent = Path([c for c in self.calls() if c[0] == "apply"][0][1])
        before = sent.read_text()
        source = self.project / "faces/example/src/c/main.c"
        source.write_text(source.read_text().replace("GColorChromeYellow", "GColorRed"))
        self.run_("plan")
        self.assertEqual(sent.read_text(), before)
        self.assertNotEqual((self.state / "result.json").read_text(), before)

    def test_foreign_app(self):
        self.run_("init")
        shutil.copyfile(self.run_("build", "example").splitlines()[0], self.project / "other.pbw")
        shutil.rmtree(self.project / "faces")
        (self.state / "builds.json").unlink()
        (self.project / "watch.nix").write_text("{ apps }: { apps.other.pbw = toString ./other.pbw; }")
        self.assertIn("not yet run", self.run_("apply", code=1))
        self.tried(self.project / "other.pbw")
        self.run_("apply")

    def test_firmware_try(self):
        """The stamp is for the images that ran, and only while they ran."""
        fake = lambda name, text: ((self.tmp / "tools" / name).write_text(f"#!{shutil.which('python3')}\nimport os, sys\n{text}"), (self.tmp / "tools" / name).chmod(0o755))
        (self.tmp / "tools").mkdir()
        fake("pebble-emu", """
f = os.environ["PEBBLE_EMU_STATE"] + "/running"; a = sys.argv[1]
if a == "run": open(f, "w").close(); open(os.path.dirname(f) + "/console.log", "w").close()
if a == "wait":
    while not os.path.exists(f): pass
if a == "stop": os.unlink(f)
if a == "status": sys.exit(not os.path.exists(f))
""")
        fake("pebble-phone", """if os.environ.get("DIES"): os.unlink(os.environ["PEBBLE_EMU_STATE"] + "/running")
sys.exit("NO_PHONE" in os.environ)""")
        fake("pebble-face-shot", """
open(sys.argv[2], "w").close()
if os.environ.get("REBUILD"): open(os.environ["REBUILD"], "wb").write(b"new")
""")
        self.env["WORKSHOP_TEST_PATH"] = str(self.tmp / "tools")
        images = self.tmp / "images"
        images.mkdir()
        micro = images / "qemu_micro_flash.bin"
        micro.write_bytes(b"old")
        (images / "qemu_spi_flash.bin").write_bytes(b"x")
        self.assertIn("ended", self.run_("firmware", "try", str(images), code=1, DIES="1"))
        self.assertFalse((images / "TESTED").exists())
        self.assertIn("--minutes 16", self.run_("firmware", "try", str(images), REBUILD=str(micro)))
        self.assertEqual((images / "TESTED").read_text().split(), [hashlib.sha256(b"old").hexdigest(), "0"])
        self.assertEqual(micro.read_bytes(), b"new")
        # a later run that fails takes the stamp away, and the images don't stay in the emulator for the next face
        for failing in ({"DIES": "1"}, {"NO_PHONE": "1"}):
            (images / "TESTED").write_text("old 16")
            self.run_("firmware", "try", str(images), code=1, **failing)
            self.assertFalse((images / "TESTED").exists())
            self.assertFalse((self.tmp / "emu/running").exists())
        self.assertIn("no file", self.run_("try", "missing.pbw", code=1))

    def test_only_named_faces_count(self):
        self.run_("init")
        (self.project / "faces/broken").mkdir()
        (self.project / "faces/broken/package.json").write_text('{"pebble": {}}')
        self.run_("plan")
        doc = json.loads((self.tmp / "doc").read_text())
        self.assertEqual(set(doc["apps"]), {"example"})
        # a ready-made app is copied, so that it is still there after an update of the workshop
        nix = self.project / "watch.nix"
        nix.write_text('{ apps }: { apps.ahead.pbw = "${apps.ahead}/ahead.pbw"; face = "ahead"; }')
        self.run_("apply")
        pbw = Path(json.loads((self.tmp / "doc").read_text())["apps"]["ahead"]["pbw"])
        self.assertTrue(pbw.is_relative_to(self.state))
        self.assertEqual(pbw.read_bytes(), Path(E["AHEAD"]).read_bytes())
        nix.write_text("{ apps }: { apps = ; }")
        self.assertIn("watch.nix", self.run_("plan", code=1))

    def test_no_change_during_a_workout(self):
        self.run_("init")
        self.tried(self.run_("build", "example").splitlines()[0])
        self.watch(runningApp="fef82c82-7176-4e22-88de-35a3fc18d43f")
        self.assertIn("workout", self.run_("apply", code=1))
        self.assertIn("workout", self.run_("firmware", "flash", E["OFFICIAL"], "--owner-told", code=1))
        self.assertEqual({c[0] for c in self.calls()}, {"status"})

    def test_flash(self):
        tag = "v4.48.4"
        flash = ("firmware", "flash", E["OFFICIAL"], "--owner-told")
        for wrong, why in (({"battery": 39}, "battery"), ({"battery": None}, "battery"), ({"recoveryFirmware": None}, "recovery"),
                           ({"board": "obelix_dvt"}, "REFUSED"), ({"board": "obelix_pvt2"}, "unknown board"), ({"state": "disconnected"}, "not connected")):
            self.watch(**wrong)
            self.assertIn(why, self.run_(*flash, code=1), wrong)
        self.watch()
        self.assertIn("Nothing was sent", self.run_(*flash[:-1], code=1))
        self.assertNotIn("flash", [c[0] for c in self.calls()])
        self.watch(battery=40)
        self.assertIn(f"runs {tag}", self.run_(*flash, FAKE_BOOTS=tag))
        sent = [c for c in self.calls() if c[0] == "flash"]
        self.assertNotEqual(sent[0][1], E["OFFICIAL"])  # the checked copy
        self.watch(firmware=tag)
        self.assertIn("FAILED", self.run_(*flash, code=1, FAKE_BOOTS=tag, FAKE_FLASH="1"))

    def bundle(self, change=lambda name, data: data, names=lambda n: n):
        out = self.tmp / "changed.pbz"
        with zipfile.ZipFile(E["OFFICIAL"]) as src, zipfile.ZipFile(out, "w") as dst:
            for n in src.namelist():
                dst.writestr(names(n), change(n, src.read(n)))
        return out

    def test_gate(self):
        good = lambda *a: gate.check(*a)[0]
        self.assertEqual(gate.check(E["OFFICIAL"], "obelix_pvt"), ([], "v4.48.4"))
        self.assertTrue(good(E["OFFICIAL"], "obelix_dvt"))
        self.assertIn("release name", " ".join(good(E["OFFICIAL"], "obelix_pvt", self.tmp)))

        def manifest(**firmware):
            def change(n, data):
                if not n.endswith("manifest.json"):
                    return data
                m = json.loads(data)
                m["firmware"] |= firmware
                return json.dumps(m)
            return change

        self.assertIn("recovery", " ".join(good(self.bundle(manifest(type="recovery")), "obelix_pvt")))
        flip = lambda n, d: d[:5000] + bytes([d[5000] ^ 1]) + d[5001:] if n.endswith(".bin") else d
        self.assertIn("does not match", " ".join(good(self.bundle(flip), "obelix_pvt")))
        # one byte of a comment: still valid for the gate, but not the maker's file
        same = self.bundle()
        self.assertEqual(good(same, "obelix_pvt"), [])
        self.assertIn("not the maker's file", self.run_("firmware", "gate", str(same), code=1))
        self.assertIn("gate passed", self.run_("firmware", "gate", E["OFFICIAL"]))
        double = self.bundle()
        with zipfile.ZipFile(double, "a") as z:
            z.writestr("slot0/pebbleos.bin", zipfile.ZipFile(E["OFFICIAL"]).read("slot0/pebbleos.bin"))
        self.assertIn("doubled", " ".join(good(double, "obelix_pvt")))
        # self-built: the stamp has to be of these images and of a long run
        tests = self.tmp / "tested"
        tests.mkdir()
        (tests / "qemu_micro_flash.bin").write_bytes(b"v4.48.4\0")
        for minutes, want in ((0, True), (gate.MINUTES, False)):
            gate.stamp(tests, tests, minutes)
            self.assertEqual("has to last" in " ".join(good(E["OFFICIAL"], "obelix_pvt", tests)), want)
        (tests / "qemu_micro_flash.bin").write_bytes(b"v4.48.4\0 rebuilt")
        self.assertIn("no emulator run", " ".join(good(E["OFFICIAL"], "obelix_pvt", tests)))
        (self.tmp / "none.pbz").write_bytes(b"x")
        self.assertIn("no bundle", " ".join(good(self.tmp / "none.pbz", "obelix_pvt")))

    def test_the_image_itself_says_recovery(self):
        """The manifest can lie; the flag in the image decides, with every checksum in order."""
        import struct
        import zlib

        fixed = {}

        def change(n, data):
            if n.endswith("manifest.json"):
                return data
            if "resources" in n or not n.endswith(".bin") or data[:4] != struct.pack("<L", gate.MAGIC):
                return data
            tag = b"v4.48.4".ljust(32, b"\0")
            at = next(i for i in range(len(data)) if data.startswith(tag, i) and data[i + 39] == 0 and data[i + 32] in b"0123456789abcdef") - 4
            b = bytearray(data)
            b[at + 44] |= 1
            start = struct.unpack_from("<L", b, 16)[0]
            struct.pack_into("<L", b, 24, zlib.crc32(bytes(b[start:])))
            fixed[n] = gate.stm32_crc(bytes(b))
            return bytes(b)

        self.bundle(change)
        out = self.tmp / "lie.pbz"
        with zipfile.ZipFile(self.tmp / "changed.pbz") as src, zipfile.ZipFile(out, "w") as dst:
            for n in src.namelist():
                data = src.read(n)
                if n.endswith("manifest.json"):
                    m = json.loads(data)
                    m["firmware"]["crc"] = fixed[n[:-len("manifest.json")] + m["firmware"]["name"]]
                    data = json.dumps(m)
                dst.writestr(n, data)
        bad = gate.check(out, "obelix_pvt")[0]
        self.assertTrue(bad and all("RECOVERY" in b for b in bad), bad)


if __name__ == "__main__":
    unittest.main(verbosity=2)
