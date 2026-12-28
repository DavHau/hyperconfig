"""declared.py against a phone and a watch made of dictionaries."""

import copy
import itertools
import json
import tempfile
import unittest
import zipfile
from pathlib import Path

import declared

FACE = "c7a9d535-e9bd-4c36-9c30-b45ad0908634"
OTHER = "4368ffa4-f0fb-4823-90be-f754b076bdaa"
TICTOC = "8f3c8686-31a1-4f5f-91f5-01600c9bdc59"


class Fake:
    """What the phone app answers, as far as declared.py asks."""

    def __init__(self):
        self.documents = {"declared": {}, "private": {}}
        self.apps = {TICTOC: {"name": "Tictoc", "type": "watchface", "developer": "", "sha256": None}}
        self.permissions = {}
        self.settings = {"clock24h": "false", "vibeIntensity": "High", "qlUp": "off"}
        self.health = {"heightMm": 1700, "hrmEnabled": False}
        self.mutes = {"org.example.chat": "never"}
        self.config = {"watch": {"watchConfig": {"calendarPins": True}}, "app": {"fetchWeather": True}}
        self.running = self.active = TICTOC
        self.serial, self.connection, self.online = "S1", 1000, True
        self.marks, self.messages, self.writes, self.notes = {}, [], [], []
        self.fail = {}
        self.lose_mark_reply = self.no_marks = False
        self.ignore = set()
        self.token = "one"

    def wipe(self):
        """A factory reset: libpebble3 puts apps and settings back, not the face and not app settings."""
        self.marks.clear()
        self.running = TICTOC
        self.connection += 1000

    def api(self, method, path, body=None):
        if path == "/devices":
            return {"connected": self.online, "key": "K1"}
        if path.startswith("/preset/"):
            return self.preset(path.removeprefix("/preset/").removesuffix("?hash"))
        name = path[1:]
        if method == "GET":
            return copy.deepcopy(self.documents[name])
        body = json.loads(json.dumps(body))
        self.puts = getattr(self, "puts", 0) + 1
        if name == "declared":
            assert body.get("revision", 0) == self.documents[name].get("revision", 0)
            body["revision"] = body.get("revision", 0) + 1
        self.documents[name] = body
        return {"revision": body.get("revision")}

    def upload(self, path):
        return {"path": path}

    def preset(self, name):
        """The daemon's part: the host's build, with a hash that depends on the token and the private rows."""
        if self.token is None:
            raise SystemExit("/preset: no preset on this host")
        out = f"{self.host_app}.{name}"
        with zipfile.ZipFile(self.host_app) as src, zipfile.ZipFile(out, "w") as dst:
            dst.writestr(zipfile.ZipInfo("appinfo.json"), src.read("appinfo.json"))
            dst.writestr(zipfile.ZipInfo("preset"), self.token + json.dumps(self.documents["private"].get("presets", {}).get(name)))
        sha = lambda p: declared.hashlib.sha256(Path(p).read_bytes()).hexdigest()
        return {"id": out, "size": 1, "sha256": sha(out), "source": sha(self.host_app)}

    def call(self, cmd, timeout=0, **a):
        if cmd in self.fail:
            raise SystemExit(f"{cmd}: {self.fail[cmd]}")
        reads = {"status", "apps", "settings.get", "config", "health.settings", "notification.apps", "health.connect", "app.permissions", "protocol"}
        if cmd not in reads or set(a) & {"values", "package", "network", "location", "enabled"}:
            self.writes.append(cmd)
        return getattr(self, "do_" + cmd.replace(".", "_"))(**a)

    def do_status(self):
        return {
            "watches": [{"id": "w", "state": "connected", "serial": self.serial, "lastConnected": self.connection, "runningApp": self.running}],
            "activeFace": {"uuid": self.active},
        }

    def do_apps(self):
        return [{"uuid": u, **a} for u, a in self.apps.items()]

    def do_app_install(self, blob, **permissions):
        path = blob.get("path") or blob["id"]
        info = json.loads(zipfile.ZipFile(path).read("appinfo.json"))
        sha = declared.hashlib.sha256(Path(path).read_bytes()).hexdigest()
        self.apps[info["uuid"]] = {"name": info["displayName"], "type": "watchface", "developer": "x", "sha256": sha}
        self.permissions[info["uuid"]] = {"network": False, "location": False, **permissions}
        self.running = self.active = info["uuid"]

    def do_app_permissions(self, uuid, **a):
        self.permissions[uuid].update(a)
        return self.permissions[uuid]

    def do_app_remove(self, uuid):
        del self.apps[uuid]

    def do_app_start(self, uuid):
        self.running = self.active = uuid

    do_face_set = do_app_start

    def do_settings_get(self):
        accepts = {"qlUp": "off|<app uuid>"}
        return [{"id": k, "value": v, "accepts": accepts.get(k, "")} for k, v in self.settings.items()]

    def do_settings_set(self, values):
        self.settings.update({k: v for k, v in values.items() if k not in self.ignore})
        return {"onWatch": True}

    def do_health_settings(self, values=None):
        self.health.update(values or {})
        return self.health

    def do_notification_apps(self, package=None, mute=None):
        if package:
            self.mutes[package] = mute
        return [{"package": k, "mute": v} for k, v in self.mutes.items()]

    def do_config(self, values=None):
        for section, v in (values or {}).items():
            for k, x in v.items():
                self.config[section][k] = {**self.config[section][k], **x} if isinstance(x, dict) else x
        return self.config

    def do_protocol(self, send, seconds):
        f = bytes.fromhex(send[0])
        if f[2:4] == b"\xb1\xdb":
            key, stamp = f[13:-3], int.from_bytes(f[8:12], "little")
            # As the firmware: stored only if it is newer than what is there.
            stale = self.no_marks or stamp <= self.marks.get(key, 0)
            answer = b"\x08" if stale else b"\x01"
            if not stale:
                self.marks[key] = stamp
            if self.lose_mark_reply:
                return {"replies": []}
            return {"replies": ["0003b1dbffff01", "0003b1db" + f[5:7].hex() + answer.hex()]}
        self.messages.append(f)
        return {"replies": ["00020030ff" + f[5:6].hex()]}

    def do_notify(self, title, body):
        self.notes.append(body)


class DeclaredTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.fake = Fake()
        # A question about a mark takes 2 s on the real link, so no two of them carry the same time.
        clock, ticks = declared.time.time, itertools.count(int(declared.time.time()), 2)
        declared.time.time = lambda: next(ticks)
        self.addCleanup(setattr, declared.time, "time", clock)
        self.face = self.pbw("face", FACE, "Face")
        self.doc = {
            "apps": {"face": {"pbw": self.face, "network": False, "settings": {"Colour": 255, "Name": "x", "On": True}}},
            "face": "face",
            "settings": {"clock24h": True, "qlUp": "Tictoc"},
            "health": {"hrmEnabled": True},
            "phone": {"watch": {"watchConfig": {"calendarPins": False}}},
        }

    def pbw(self, file, uuid, name, note=""):
        path = self.dir / f"{file}.pbw"
        with zipfile.ZipFile(path, "w") as z:
            z.writestr(zipfile.ZipInfo("appinfo.json"), json.dumps({"uuid": uuid, "displayName": name, "appKeys": {"Colour": 1, "Name": 2, "On": 3}, "note": note}))
        return str(path)

    def load(self, doc=None):
        path = self.dir / "watch.json"
        path.write_text(json.dumps(self.doc if doc is None else doc))
        return declared.load(path)

    def watch(self):
        return declared.Watch(self.fake.call, self.fake.upload, self.fake.api)

    def run_(self, what, **options):
        self.fake.writes.clear()
        report, code = what(self.watch(), self.load(), **options)
        return {i["item"]: i["action"] for i in report["items"]}, code, report

    def reapply(self, now=1e6):
        self.fake.writes.clear()
        return declared.reapply(self.watch, self.fake.api, now=lambda: now)

    def test_apply_is_idempotent(self):
        items, code, _ = self.run_(declared.plan)
        self.assertEqual((code, self.fake.writes, self.fake.marks), (declared.PENDING, [], {}))
        self.assertEqual(set(items.values()), {"change"})
        items, code, _ = self.run_(declared.apply)
        self.assertEqual(code, declared.OK)
        self.assertEqual(self.fake.settings["clock24h"], "true")
        self.assertEqual(self.fake.settings["qlUp"], TICTOC)
        self.assertEqual(self.fake.running, FACE)
        self.assertFalse(self.fake.config["watch"]["watchConfig"]["calendarPins"])
        self.assertTrue(self.fake.config["app"]["fetchWeather"])
        self.assertEqual(self.run_(declared.apply)[:2], ({}, declared.OK))
        self.assertEqual(self.fake.writes, [])
        self.assertEqual(self.run_(declared.plan)[:2], ({}, declared.OK))

    def test_app_message_bytes(self):
        self.run_(declared.apply)
        (f,) = self.fake.messages
        self.assertEqual(f[:5].hex(), f"{len(f) - 4:04x}003001")
        self.assertEqual(f[6:22].hex(), FACE.replace("-", ""))
        self.assertEqual(f[22:].hex(), "03" + "01000000" "03" "0400" "ff000000" + "02000000" "01" "0200" "7800" + "03000000" "03" "0400" "01000000")

    def test_change_by_hand_is_kept_and_told(self):
        self.run_(declared.apply)
        self.fake.settings["clock24h"] = "false"
        self.fake.running = TICTOC
        for what in (declared.plan, declared.apply):
            items, code, _ = self.run_(what)
            self.assertEqual((items, code), ({"settings.clock24h": "by hand", "face": "by hand"}, declared.BY_HAND))
            self.assertEqual(self.fake.writes, [])
        self.assertEqual(self.fake.settings["clock24h"], "false")
        items, code, _ = self.run_(declared.apply, overwrite=["settings.clock24h"])
        self.assertEqual((items["settings.clock24h"], code), ("change", declared.BY_HAND))
        self.assertEqual((self.fake.settings["clock24h"], self.fake.running), ("true", TICTOC))
        with self.assertRaises(declared.Wrong):
            self.run_(declared.apply, overwrite=["settings.typo"])

    def test_changed_by_hand_stays_so_when_the_file_changes_too(self):
        self.run_(declared.apply)
        self.fake.settings["vibeIntensity"] = "Low"
        self.doc["settings"]["vibeIntensity"] = "Medium"
        self.assertEqual(self.run_(declared.apply)[0], {"settings.vibeIntensity": "change"})
        self.fake.settings["vibeIntensity"] = "High"
        self.doc["settings"]["vibeIntensity"] = "Low"
        self.assertEqual(self.run_(declared.apply)[0], {"settings.vibeIntensity": "by hand"})
        self.doc["settings"]["vibeIntensity"] = "High"
        self.assertEqual(self.run_(declared.apply)[:2], ({}, declared.OK))

    def test_new_build_of_a_face(self):
        self.run_(declared.apply)
        self.pbw("face", FACE, "Face", note="2")
        items, code, _ = self.run_(declared.apply)
        self.assertEqual((items, code), ({"apps.face": "change"}, declared.OK))
        self.assertEqual(self.fake.writes, ["app.install", "face.set"])

    def test_an_app_with_a_preset(self):
        self.doc["apps"]["other"] = {"pbw": self.pbw("other", OTHER, "Other"), "preset": "home", "network": True}
        self.fake.host_app = self.pbw("host", OTHER, "Other")
        self.assertEqual(self.run_(declared.apply)[1], declared.OK)
        self.assertEqual(self.run_(declared.plan)[:2], ({}, declared.OK))
        # Another token or other rows are another app, and nothing else is touched.
        self.fake.token = "two"
        self.assertEqual(self.run_(declared.plan)[0], {"apps.other": "change"})
        self.assertEqual(self.run_(declared.apply)[:2], ({"apps.other": "change"}, declared.OK))
        rows = [{"entity_id": "light.secret_room", "name": "Secret room"}]
        self.fake.documents["private"] = {"presets": {"home": {"favourites": rows}}}
        items, code, report = self.run_(declared.apply)
        self.assertEqual((items, code), ({"apps.other": "change"}, declared.OK))
        self.assertNotIn("ecret", json.dumps(report))
        self.assertEqual(self.run_(declared.plan)[:2], ({}, declared.OK))
        # A build the host does not have yet is refused, not silently replaced by the host's.
        self.pbw("host", OTHER, "Other", note="new")
        items, code, report = self.run_(declared.apply)
        self.assertEqual((items, code), ({"apps.other": "error"}, declared.FAILED))
        self.assertIn("deploy it first", report["items"][0]["error"])
        # After a reset the host's build does, also when the declared file is gone.
        Path(self.doc["apps"]["other"]["pbw"]).unlink()
        self.fake.wipe()
        del self.fake.apps[OTHER]
        result, code = self.reapply()
        self.assertEqual((code, result["reset"], result["failed"]), (declared.OK, True, 0))
        self.assertIn(OTHER, self.fake.apps)
        self.doc["apps"]["other"]["pbw"] = self.pbw("other", OTHER, "Other", note="new")
        self.assertEqual(self.run_(declared.apply)[:2], ({}, declared.OK))
        # A host without it: this app fails, the rest goes on.
        self.fake.token = None
        self.doc["settings"]["clock24h"] = False
        items, code, _ = self.run_(declared.apply)
        self.assertEqual((items, code), ({"apps.other": "error", "settings.clock24h": "change"}, declared.FAILED))

    def with_preset(self):
        self.doc["apps"]["other"] = {"pbw": self.pbw("other", OTHER, "Other"), "preset": "home", "network": True}
        self.fake.host_app = self.pbw("host", OTHER, "Other")
        self.assertEqual(self.run_(declared.apply)[1], declared.OK)
        return self.fake.apps[OTHER]["sha256"]

    def test_a_preset_after_a_reset(self):
        before = self.with_preset()
        # The phone puts the app back itself: a newer build of the host or a bad token are no reason to touch it.
        for broken in (False, True):
            self.pbw("host", OTHER, "Other", note="new")
            self.fake.token = None if broken else "one"
            self.fake.wipe()
            result, code = self.reapply()
            self.assertEqual((code, result["reset"], result["failed"]), (declared.OK, True, 0))
            self.assertNotIn("app.install", self.fake.writes)
            self.assertEqual(self.fake.apps[OTHER]["sha256"], before)

    def test_a_preset_and_other_leftovers(self):
        before = self.with_preset()
        self.fake.documents["declared"]["unfinished"] = ["settings.clock24h"]
        self.pbw("host", OTHER, "Other", note="new")
        self.reapply()
        self.assertEqual(self.fake.apps[OTHER]["sha256"], before)

    def test_a_preset_whose_installation_was_not_read_back(self):
        """The link drops right after the installation: the next look finds the app and leaves it alone."""
        for by_hand in (False, True):
            self.setUp()
            self.with_preset()
            self.pbw("host", OTHER, "Other", note="new")
            self.fake.wipe()
            install = self.fake.do_app_install

            def drop(blob, **permissions):
                install(blob, **permissions)
                self.fake.fail["apps"] = "the phone is not connected"

            self.fake.do_app_install = drop
            if by_hand:
                self.pbw("other", OTHER, "Other", note="new")
                self.run_(declared.apply)
            else:
                del self.fake.apps[OTHER]
                self.reapply()
            self.assertIn("app.install", self.fake.writes)
            self.fake.do_app_install = install
            self.fake.fail.clear()
            self.fake.connection += 1000
            result, code = self.reapply(now=2e6)
            self.assertEqual((code, result.get("failed", 0)), (declared.OK, 0), result)
            self.assertNotIn("app.install", self.fake.writes)

    def test_apply_after_a_reset_wants_the_declared_build(self):
        self.with_preset()
        self.pbw("other", OTHER, "Other", note="new")  # not deployed
        self.fake.wipe()
        items, code, _ = self.run_(declared.apply)
        self.assertEqual((items["apps.other"], code), ("error", declared.FAILED))

    def test_rows_of_a_preset(self):
        good = {"entity_id": "light.x", "name": "X"}
        declared.check_private({"presets": {"home": {"favourites": [good]}}})
        with self.assertRaises(declared.Wrong):
            declared.check_private({"presets": []})
        for bad in (None, {}, {"favourites": [{"entity_id": "light.x"}]}, {"favourites": [{**good, "entity_id": "Light X"}]},
                    {"favourites": good}, {"favourites": [{**good, "name": 1}]}, {"favourites": [], "url": "https://x"}):
            with self.assertRaises(declared.Wrong):
                declared.check_private({"presets": {"home": bad}})

    def test_installing_an_app_keeps_the_face(self):
        self.run_(declared.apply)
        self.fake.running = TICTOC  # chosen by hand
        self.doc["apps"]["other"] = {"pbw": self.pbw("other", OTHER, "Other")}
        self.run_(declared.apply)
        self.assertEqual(self.fake.running, TICTOC)

    def test_undeclared_apps_only_go_on_request(self):
        self.fake.do_app_install({"path": self.pbw("other", OTHER, "Other")})
        _, _, report = self.run_(declared.apply)
        self.assertEqual(report["undeclaredApps"], ["Other"])
        self.assertIn(OTHER, self.fake.apps)
        _, code, report = self.run_(declared.apply, remove_undeclared=True)
        self.assertEqual((report["removed"], code), (["Other"], declared.OK))
        self.assertEqual(set(self.fake.apps), {TICTOC, FACE})
        self.fake.do_app_install({"path": self.pbw("other", OTHER, "Other")})
        self.doc["settings"]["qlUp"] = "Other"
        self.run_(declared.apply, remove_undeclared=True, overwrite=["all"])
        self.assertIn(OTHER, self.fake.apps)

    def test_errors_are_per_item(self):
        self.fake.ignore.add("clock24h")
        self.fake.fail["config"] = "broken"
        self.doc.pop("phone")
        self.fake.fail["health.settings"] = "no"
        self.doc.pop("health")
        declared.time.sleep, sleep = lambda s: None, declared.time.sleep
        self.addCleanup(setattr, declared.time, "sleep", sleep)
        items, code, report = self.run_(declared.apply)
        self.assertEqual(code, declared.FAILED)
        self.assertEqual([k for k, a in items.items() if a == "error"], ["settings.clock24h"])
        self.assertIn("reads false", next(i["error"] for i in report["items"] if "error" in i))
        self.assertNotIn("settings.clock24h", self.fake.documents["declared"]["base"])
        self.fake.ignore.clear()
        self.assertEqual(self.run_(declared.apply)[:2], ({"settings.clock24h": "change"}, declared.OK))

    def test_private_values_stay_private(self):
        self.fake.documents["private"] = {"health": {"heightMm": 1801}, "notifications": {"org.example.chat": "always"}}
        _, code, report = self.run_(declared.apply)
        self.assertEqual((code, self.fake.health["heightMm"], self.fake.mutes["org.example.chat"]), (declared.OK, 1801, "always"))
        self.assertNotRegex(json.dumps(report), r"\b1801\b")  # a file's hash may contain it
        said = []
        self.fake.documents["private"]["health"]["heightMm"] = 99999
        self.fake.documents["private"]["notifications"]["org.example.chat"] = "never"
        self.fake.fail["health.settings"] = ""
        health = self.fake.do_health_settings

        def refuse(values=None):
            if values:
                raise SystemExit("health.settings: heightMm: 99999 is out of range")
            return health()

        self.fake.fail.clear()
        self.fake.do_health_settings = refuse
        report, errors, _ = declared.Watch(self.fake.call, self.fake.upload, self.fake.api, said.append).apply(self.load())
        self.assertEqual(self.fake.mutes["org.example.chat"], "never")
        for secret in ("99999", "org.example.chat"):
            self.assertNotIn(secret, json.dumps(report) + str(said))
        self.assertIn("notifications.#1 ...", said)
        with self.assertRaises(declared.Wrong):
            declared.check_private({"health": {"weightKg": 82}})
        for bad in ({"health": {"heightMm": 1801}}, {"health": {"weightKg": 82}}, {"apps": {"a.b": {"pbw": self.face}}}, {"notifications": {}}, {"apps": {"a": {"pbw": self.face, "x": 1}}},
                    {"apps": {"a": {"pbw": self.face, "settings": {"Typo": 1}}}},
                    {"apps": {"a": {"pbw": self.face}, "b": {"pbw": self.face}}},
                    {"apps": {"a": {}}}, {"apps": {"a": {"pbw": "/nowhere"}}},
                    {"apps": {"a": {"pbw": self.face, "settings": {"Colour": 0xFFFF0000}}}}):
            with self.assertRaises(declared.Wrong):
                self.load(bad)

    def test_reset_brings_everything_back_once(self):
        self.assertEqual(self.reapply()[0], {"skipped": "nothing was applied yet"})
        self.run_(declared.apply)
        self.assertIn("same connection", self.reapply(now=declared.time.time() + 100)[0]["skipped"])
        self.fake.connection += 1
        self.assertEqual(self.reapply()[0], {"reset": False, "byHand": 0})
        self.fake.settings["clock24h"] = "false"
        self.assertIn("same connection", self.reapply()[0]["skipped"])
        self.assertEqual(self.reapply(now=1e6 + declared.LOOK_SECONDS)[0]["byHand"], 1)
        self.assertEqual(self.fake.writes, [])
        self.fake.wipe()
        self.fake.health["hrmEnabled"] = False
        self.assertEqual(self.reapply(now=self.fake.connection + 5)[0], {"skipped": "just connected"})
        result, code = self.reapply()
        self.assertEqual((result["reset"], code), (True, declared.OK))
        self.assertEqual(result["restored"], {"apps": 1, "health": 1, "face": 1})
        self.assertEqual((self.fake.running, self.fake.settings["clock24h"]), (FACE, "false"))
        self.assertEqual((len(self.fake.messages), len(self.fake.notes)), (2, 1))
        self.assertIn("skipped", self.reapply()[0])
        self.assertEqual(self.run_(declared.apply)[:2], ({"settings.clock24h": "by hand"}, declared.BY_HAND))

    def test_an_unfinished_reapply_goes_on_but_not_forever(self):
        self.run_(declared.apply)
        self.reapply()
        self.fake.wipe()
        self.fake.fail["face.set"] = "no"
        for _ in range(declared.MAX_REAPPLIES):
            self.assertEqual(self.reapply()[1], declared.FAILED)
        self.fake.writes.clear()
        result, code = self.reapply()
        self.assertEqual(code, declared.FAILED)
        self.assertIn("are the limit", result["attention"])
        self.assertIn("skipped", self.reapply()[0])
        self.assertEqual(self.fake.writes, [])
        items, _, report = self.run_(declared.plan)
        self.assertIn("are the limit", report["attention"])
        self.assertEqual(items["face"], "change")
        self.fake.fail.clear()
        _, code, report = self.run_(declared.apply)
        self.assertEqual((code, self.fake.running), (declared.OK, FACE))
        self.assertNotIn("attention", report)

    def test_changes_by_hand_survive_retries_and_second_resets(self):
        self.run_(declared.apply)
        self.fake.settings["clock24h"] = "false"
        self.fake.do_app_remove(FACE)
        self.fake.running = self.fake.active = TICTOC
        self.fake.connection += 1
        self.assertEqual(self.reapply()[0]["byHand"], 4)
        for fails in (True, False, False):
            self.fake.wipe()
            self.fake.fail = {"face.set": "no"} if fails else {}
            self.assertEqual(self.reapply()[1], declared.FAILED if fails else declared.OK)
            self.fake.fail = {}
            self.assertEqual((self.fake.settings["clock24h"], FACE in self.fake.apps, self.fake.running), ("false", False, TICTOC))
        self.assertEqual(self.run_(declared.plan)[0], {k: "by hand" for k in ("settings.clock24h", "apps.face", "apps.face.network", "apps.face.settings", "face")})

    def test_a_lost_answer_about_the_mark_is_no_verdict(self):
        self.run_(declared.apply)
        self.fake.wipe()
        self.fake.lose_mark_reply = True
        self.fake.writes.clear()
        result, code = self.reapply()
        self.assertEqual((code, self.fake.writes), (declared.FAILED, []))
        self.assertIn("unclear", result["attention"])
        self.assertNotIn("face", self.fake.documents["declared"]["byHand"])
        self.assertIn("unclear", self.run_(declared.plan)[2]["attention"])
        self.assertIn("unclear", self.reapply()[0]["skipped"])
        self.fake.lose_mark_reply = False
        with self.assertRaises(declared.Wrong):
            self.run_(declared.apply)
        _, code, report = self.run_(declared.apply, was_reset="yes")
        self.assertEqual((code, self.fake.running, len(self.fake.messages)), (declared.OK, FACE, 2))
        self.assertNotIn("attention", report)
        self.fake.wipe()
        self.assertTrue(self.reapply()[0]["reset"])

    def test_unconfirmed_marks_are_not_a_missed_reset(self):
        self.fake.lose_mark_reply = True
        self.run_(declared.apply)
        self.fake.lose_mark_reply = False
        self.assertTrue(self.fake.documents["declared"]["marksUnknown"])
        self.fake.wipe()
        self.assertIn("unclear", self.reapply()[0]["attention"])

    def test_unconfirmed_marks_are_set_again(self):
        clock, declared.time.time = declared.time.time, lambda: 2e9
        self.addCleanup(setattr, declared.time, "time", clock)
        self.fake.lose_mark_reply = True
        self.run_(declared.apply)
        self.fake.lose_mark_reply = False
        declared.time.time = lambda: 2e9 + 60
        self.assertEqual(self.reapply(now=2e9 + 60)[0], {"reset": False, "byHand": 0})
        self.assertEqual(len(self.fake.documents["declared"]["marks"]), 2)
        self.assertFalse(self.fake.documents["declared"]["marksUnknown"])

    def test_an_unfinished_restore_leaves_later_changes_by_hand_alone(self):
        self.run_(declared.apply)
        self.fake.wipe()
        self.fake.fail["app.start"] = "no"
        self.assertEqual(self.reapply()[1], declared.FAILED)
        self.assertEqual(self.fake.documents["declared"]["unfinished"], ["apps.face.settings"])
        self.fake.settings["clock24h"] = "false"
        self.fake.running = self.fake.active = TICTOC
        self.reapply()
        items, _, _ = self.run_(declared.apply)
        self.assertEqual((items["settings.clock24h"], items["face"]), ("by hand", "by hand"))
        self.assertEqual((self.fake.settings["clock24h"], self.fake.running), ("false", TICTOC))
        self.fake.fail.clear()
        items, code, _ = self.run_(declared.apply)
        self.assertEqual((items["apps.face.settings"], code), ("change", declared.BY_HAND))
        self.assertEqual((self.fake.running, self.fake.documents["declared"]["unfinished"]), (TICTOC, []))

    def test_a_failed_removal_is_not_an_unfinished_restore(self):
        self.fake.do_app_install({"path": self.pbw("other", OTHER, "Other")})
        self.run_(declared.apply)
        self.fake.wipe()
        self.fake.fail["app.remove"] = "no"
        _, code, _ = self.run_(declared.apply, remove_undeclared=True)
        self.assertEqual((code, self.fake.documents["declared"]["unfinished"]), (declared.FAILED, []))

    def lose(self, count, after):
        """The link breaks at the count-th question about a mark, before or after it reached the watch."""
        do, left = self.fake.do_protocol, [count]

        def protocol(send, seconds):
            left[0] -= bytes.fromhex(send[0])[2:4] == b"\xb1\xdb"
            if left[0]:
                return do(send, seconds)
            if after:
                do(send, seconds)
            raise SystemExit("protocol: the watch is not connected")

        self.fake.do_protocol = protocol
        self.assertIn("not connected", self.reapply()[0]["skipped"])
        self.fake.do_protocol = do

    def test_a_link_lost_at_any_question_still_finds_the_reset(self):
        self.run_(declared.apply)
        for count in (1, 2):
            for after in (False, True):
                with self.subTest(count=count, after=after):
                    self.fake.documents["declared"]["reapplies"] = []
                    self.fake.wipe()
                    self.lose(count, after)
                    self.assertTrue(self.reapply()[0].get("reset"))
                    self.assertEqual(self.fake.running, FACE)

    def test_a_link_lost_at_a_question_is_no_reset(self):
        self.run_(declared.apply)
        for after in (False, True):
            self.fake.connection += 1
            self.lose(1, after)
            self.assertEqual(self.reapply()[0], {"reset": False, "byHand": 0})

    def test_marks_the_phone_has_learned(self):
        self.run_(declared.apply)
        for m in self.fake.documents["declared"]["marks"]:
            self.fake.settings[m] = "1"
        self.fake.wipe()
        self.assertIn("unclear", self.reapply()[0]["attention"])
        self.assertEqual(len(self.fake.documents["declared"]["marks"]), 2)

    def test_unconfirmed_writes_are_all_remembered(self):
        self.run_(declared.apply)
        read, self.fake.do_settings_set = self.fake.do_settings_set, None
        for value, arrives in ((False, True), (True, False)):
            self.doc["settings"]["clock24h"] = value

            def broken(values, arrives=arrives):
                if arrives:
                    read(values)
                raise SystemExit("settings.set: the watch is not connected")

            self.fake.do_settings_set = broken
            self.assertEqual(self.run_(declared.apply)[1], declared.FAILED)
        self.fake.do_settings_set = read
        self.assertEqual(self.run_(declared.apply)[:2], ({"settings.clock24h": "change"}, declared.OK))

    def test_apply_after_a_reset_tells_what_it_kept(self):
        self.run_(declared.apply)
        self.fake.settings["clock24h"] = "false"
        self.fake.connection += 1
        self.reapply()
        self.fake.wipe()
        items, code, _ = self.run_(declared.apply)
        self.assertEqual((items["settings.clock24h"], code), ("by hand", declared.BY_HAND))

    def test_a_watch_that_takes_no_mark(self):
        self.fake.no_marks = True
        self.run_(declared.apply)
        self.assertEqual(self.fake.documents["declared"]["marks"], [])
        self.fake.wipe()
        self.assertFalse(self.reapply()[0]["reset"])
        self.assertIn("unnoticed", self.run_(declared.plan)[2]["attention"])

    def test_connection_lost_midway(self):
        install = self.fake.do_app_install
        self.fake.do_app_install = lambda **a: (_ for _ in ()).throw(SystemExit("app.install: the watch is not connected (x)"))
        items, code, _ = self.run_(declared.apply)
        self.assertEqual((code, items["face"], items["apps.face"]), (declared.FAILED, "error", "error"))
        self.fake.do_app_install = install
        self.assertEqual(self.run_(declared.apply)[1], declared.OK)
        self.assertEqual(self.fake.running, FACE)

    def test_connection_lost_while_reading_back(self):
        self.run_(declared.apply)
        self.doc["settings"]["clock24h"] = False
        setter = self.fake.do_settings_set

        def last_words(values):
            self.fake.fail["apps"] = "the watch is not connected"
            return setter(values)

        self.fake.do_settings_set = last_words
        items, code, report = self.run_(declared.apply)
        self.assertEqual((items, code), ({"settings.clock24h": "error"}, declared.FAILED))
        self.assertIn("not read back", report["items"][0]["error"])
        self.fake.fail.clear()
        self.fake.do_settings_set = setter
        self.doc["settings"]["clock24h"] = True
        self.assertEqual(self.run_(declared.apply)[:2], ({"settings.clock24h": "change"}, declared.OK))

    def test_app_settings_are_sent_again_when_they_may_be_lost(self):
        self.run_(declared.apply)
        self.fake.do_app_remove(FACE)
        self.assertEqual(self.run_(declared.apply, overwrite=["apps.face"])[0]["apps.face.settings"], "change")
        self.assertEqual(len(self.fake.messages), 2)
        self.doc["apps"]["face"]["settings"]["Name"] = "X"
        self.assertEqual(self.run_(declared.apply)[0], {"apps.face.settings": "change"})
        self.assertEqual(self.run_(declared.apply, overwrite=["apps.face.settings"])[0], {"apps.face.settings": "change"})
        self.assertEqual(len(self.fake.messages), 4)
        self.fake.wipe()
        self.fake.fail["app.start"] = "no"
        self.run_(declared.apply)
        self.fake.fail.clear()
        self.assertIn("apps.face.settings", self.run_(declared.plan)[0])

    def test_apply_after_a_reset(self):
        self.run_(declared.apply)
        self.fake.wipe()
        _, code, report = self.run_(declared.apply)
        self.assertEqual((report["watchWasReset"], code, self.fake.running, len(self.fake.messages)), (True, declared.OK, FACE, 2))
        self.assertIn("same connection", self.reapply(now=declared.time.time() + 100)[0]["skipped"])
        self.assertEqual(self.fake.writes, [])

    def test_another_watch_starts_from_nothing(self):
        self.run_(declared.apply)
        self.fake.serial = "S2"
        self.fake.settings["clock24h"] = "false"
        self.assertIn("another watch", self.reapply()[0]["skipped"])
        self.assertEqual(self.run_(declared.plan)[0]["settings.clock24h"], "change")

    def test_never_flashes(self):
        source = Path(declared.__file__).read_text()
        self.assertNotIn("firmware.flash", source)
        self.assertNotIn("app.update", source)


if __name__ == "__main__":
    unittest.main()
