"""Unit tests: listener markers (store + the dashboard API's routing and
its gate), clip jobs (request parsing, the jobs table migration, prepare
of a section with a reference track) and the reference track's playlist."""
import io
import json
import os
import shutil
import sqlite3
import subprocess
import tempfile
import threading
import unittest
from unittest import mock

from dubbing import dubd, media, store


class FakeH:
    """Just enough of the request handler for ui_route."""

    def __init__(self, command, headers=None, body=b""):
        self.command, self.headers, self._body = command, headers or {}, body
        self.code, self.out, self.ctype = None, b"", None

    def body(self, limit=1 << 20):
        if len(self._body) > limit:
            raise ValueError("bad body length")
        return self._body

    def send(self, code, body=b"", ctype="text/plain", headers=None):
        self.code, self.out, self.ctype = code, body.encode() if isinstance(body, str) else body, ctype

    def json(self, obj, code=200):
        self.send(code, json.dumps(obj), "application/json")

    def sendfile(self, path, ctype):
        self.send(200 if os.path.exists(path) else 404, b"", ctype)


class FakeApp:
    def __init__(self, d):
        self.state = d
        self.db = store.DB(os.path.join(d, "s.sqlite"))
        self.logs, self.public_url, self.addon_token = {}, "https://x/dub", "tok"
        self.wake, self.step_lock = threading.Event(), threading.Lock()
        self.worker_seen, self.worker_state = 0.0, {}
        self.noted = []

    def jdir(self, jid, *p):
        return os.path.join(self.state, "jobs", str(int(jid)), *p)

    def jlog(self, jid, msg):
        self.logs.setdefault(jid, []).append(msg)

    def link_later(self, jid):
        pass

    def note_play(self, j, n):
        self.noted.append((j["id"], n))

    master = dubd.Dubd.master
    playlist = dubd.Dubd.playlist
    job_view = dubd.Dubd.job_view
    gpu_view = dubd.Dubd.gpu_view


def call(app, method, path, body=None, gate=True):
    h = FakeH(method, {"X-Dub-Request": "1"} if gate else {}, json.dumps(body).encode() if body is not None else b"")
    dubd.ui_route(app, h, path)
    return h


class Markers(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.app = FakeApp(self.d)
        self.jid, _ = self.app.db.create_job("a" * 40, "0", "de", "Film.mkv")

    def tearDown(self):
        shutil.rmtree(self.d)

    def test_add_list_delete(self):
        u = f"/dub/api/jobs/{self.jid}/markers"
        h = call(self.app, "POST", u, {"t": 125.25, "type": "accent", "comment": "English\x00 accent\non Marta"})
        self.assertEqual(h.code, 201, h.out)
        m = json.loads(h.out)
        self.assertEqual((m["t"], m["player_t"], m["type"], m["comment"]), (125.25, 125.25, "accent", "English  accent on Marta"))
        call(self.app, "POST", u, {"t": 3, "type": "missing voice"})
        lst = json.loads(call(self.app, "GET", u, gate=False).out)
        self.assertEqual([x["t"] for x in lst["markers"]], [3, 125.25], "sorted by time")
        self.assertEqual(lst["types"], store.MARKER_TYPES)
        self.assertEqual(call(self.app, "DELETE", f"{u}/{m['id']}").code, 204)
        self.assertEqual(call(self.app, "DELETE", f"{u}/{m['id']}").code, 404)
        self.assertEqual(len(json.loads(call(self.app, "GET", u, gate=False).out)["markers"]), 1)
        self.assertEqual(json.loads(call(self.app, "GET", f"/dub/api/jobs/{self.jid}", gate=False).out)["markers"], 1)

    def test_state_changes_need_the_header(self):
        u = f"/dub/api/jobs/{self.jid}/markers"
        self.assertEqual(call(self.app, "POST", u, {"t": 1, "type": "tone"}, gate=False).code, 403)
        mid = json.loads(call(self.app, "POST", u, {"t": 1, "type": "tone"}).out)["id"]
        self.assertEqual(call(self.app, "DELETE", f"{u}/{mid}", gate=False).code, 403)
        self.assertEqual(len(self.app.db.markers(self.jid)), 1)

    def test_bad_input(self):
        u = f"/dub/api/jobs/{self.jid}/markers"
        for bad in [{"t": -1, "type": "tone"}, {"t": "5", "type": "tone"}, {"t": True, "type": "tone"},
                    {"t": 5, "type": "<script>"}, {"t": float("inf"), "type": "tone"}, [1]]:
            with self.assertRaises((ValueError, KeyError), msg=bad):
                call(self.app, "POST", u, bad)
        with self.assertRaises(ValueError):   # body cap
            dubd.ui_route(self.app, FakeH("POST", {"X-Dub-Request": "1"}, b"{" + b" " * (20 << 10) + b"}"), u)
        self.assertEqual(call(self.app, "POST", "/dub/api/jobs/999/markers", {"t": 1, "type": "tone"}).code, 404)

    def test_marker_of_another_job_is_not_deleted(self):
        other, _ = self.app.db.create_job("b" * 40, "0", "de", "B")
        mid = self.app.db.add_marker(other, 1.0, "tone", "")["id"]
        self.assertEqual(call(self.app, "DELETE", f"/dub/api/jobs/{self.jid}/markers/{mid}").code, 404)
        self.assertEqual(len(self.app.db.markers(other)), 1)

    def test_deleted_with_the_job(self):
        self.app.db.add_marker(self.jid, 1.0, "tone", "")
        self.app.db.q("DELETE FROM jobs WHERE id=?", self.jid)
        self.assertEqual(self.app.db.q("SELECT COUNT(*) AS n FROM markers")[0]["n"], 0)

    def test_clip_player_time(self):
        jid, _ = self.app.db.create_job("a" * 40, "0", "de", "Film.mkv", "clip:4020.000-4260.000")
        self.app.db.set_meta(jid, clip={"start": 4020.0, "end": 4260.0})
        m = json.loads(call(self.app, "POST", f"/dub/api/jobs/{jid}/markers", {"t": 4100.5, "type": "tone"}).out)
        self.assertEqual(m["player_t"], 80.5)


class DashboardMarkup(unittest.TestCase):
    """The marker UI's static contract (the browser check drives it)."""

    def test_hidden_wins_over_element_display(self):
        # #mform once had its own `display:flex`, which beat the browser's
        # [hidden] rule: the form sat open under the video on every page and
        # its save did nothing without Mark (Dave's phone, 16 Dec)
        from dubbing import ui
        self.assertIn("[hidden]{display:none!important}", ui._STYLE)

    def test_ids_the_script_uses_exist(self):
        import re
        from dubbing import ui
        used = set(re.findall(r"\$\('#([\w-]+)", ui.APP_JS))
        have = set(re.findall(r'id="([\w-]+)"', ui.DASHBOARD + ui.NEW))
        self.assertFalse(used - have, "app.js looks up ids the pages lack")
        for i in ("mark", "quick", "mform", "mtypes", "mcomment", "msave", "mcancel", "mlist", "mnote"):
            self.assertIn(f'id="{i}"', ui.DASHBOARD)
        self.assertRegex(ui.DASHBOARD, r'<form id="mform" hidden')
        self.assertIn('id="msave">Save<', ui.DASHBOARD)
        self.assertIn('id="mcancel">Cancel<', ui.DASHBOARD)

    def test_types_match_the_store(self):
        import re
        from dubbing import ui
        js = re.search(r"const MTYPES = \[([^\]]*)\]", ui.APP_JS)
        assert js, "MTYPES in app.js"
        self.assertEqual(re.findall(r"'([^']*)'", js.group(1)), store.MARKER_TYPES)


class Clip(unittest.TestCase):
    def test_parse(self):
        self.assertIsNone(dubd.parse_clip(None))
        self.assertEqual(dubd.parse_clip({"start": 4020, "end": 4260.1234}), (4020.0, 4260.123))
        for bad in [{"start": 5, "end": 5.5}, {"start": 10, "end": 5}, {"start": -1, "end": 5}, {"start": "1", "end": 9},
                    {"start": 0, "end": 4 * 3600}, "0-10", {"start": float("nan"), "end": 9}]:
            with self.assertRaises(ValueError, msg=bad):
                dubd.parse_clip(bad)

    def test_reference(self):
        self.assertEqual(dubd.parse_reference({"lang": "de"}), {"lang": "de", "name": "German (official)"})
        self.assertEqual(dubd.parse_reference({"lang": "de", "name": "German (official)"})["name"], "German (official)")
        for bad in [{"lang": "xx"}, {"lang": "de", "name": "a\"b"}, {"lang": "de", "name": "German\n"}, {"lang": "de", "name": "../x"}, {"path": "/etc/passwd"},
                    {"lang": "de", "name": "x" * 41}]:
            with self.assertRaises(ValueError, msg=bad):
                dubd.parse_reference(bad)

    def test_pick_reference_stream(self):
        a = [{"index": 1, "tags": {"language": "eng"}}, {"index": 2, "tags": {"language": "ger", "title": "Commentary"}},
             {"index": 3, "tags": {"language": "ger"}}]
        self.assertEqual(media.pick_audio(a, prefer=("ger", "deu", "de"), strict=True)["index"], 3)
        self.assertIsNone(media.pick_audio(a, prefer=("fre",), strict=True))
        self.assertEqual(media.pick_audio(a)["index"], 1)

    def test_variant_jobs_and_migration(self):
        d = tempfile.mkdtemp()
        try:
            p = os.path.join(d, "s.sqlite")
            old = store.SCHEMA.replace("  variant TEXT NOT NULL DEFAULT '',\n", "").replace(
                "UNIQUE (infohash, content, lang, variant)", "UNIQUE (infohash, content, lang)").split("CREATE TABLE IF NOT EXISTS markers")[0]
            c = sqlite3.connect(p)
            c.executescript(old)
            c.execute("INSERT INTO jobs (infohash, content, lang, title, created, updated) VALUES ('a', '0', 'de', 'A', 1, 1)")
            c.execute("INSERT INTO jobs (infohash, content, lang, title, created, updated) VALUES ('b', '0', 'de', 'B', 1, 1)")
            c.execute("DELETE FROM jobs WHERE infohash='b'")
            c.execute("INSERT INTO chunks (job, idx, start, end) VALUES (1, 0, 0, 10)")
            c.commit()
            c.close()
            db = store.DB(p)
            self.assertEqual(db.job(1)["variant"], "")
            self.assertEqual(len(db.chunks(1)), 1, "rows of other tables survive")
            self.assertEqual(db.create_job("a", "0", "de", "A"), (1, False))
            j, new = db.create_job("a", "0", "de", "A", "clip:1.000-9.000")
            self.assertTrue(new)
            self.assertEqual(j, 3, "ids are never reused across the migration")
            db.q("DELETE FROM jobs WHERE id=1")   # foreign keys still on: chunks go with it
            self.assertEqual(len(db.chunks(1)), 0)
            store.DB(p)   # idempotent
            self.assertTrue(os.path.exists(p + ".pre-variant"), "a copy of the old store")
        finally:
            shutil.rmtree(d)

    def test_encode_args(self):
        a = media.video_encode_args({"height": 2160, "color_transfer": "smpte2084"})
        vf = a[a.index("-vf") + 1]
        self.assertIn("tonemap", vf)
        self.assertIn("force_original_aspect_ratio=decrease", vf)
        a = media.video_encode_args({"height": 1600, "width": 3840})
        self.assertIn("min(1920,iw)", a[a.index("-vf") + 1])
        a = media.video_encode_args({"height": 720})
        self.assertEqual(a[a.index("-vf") + 1], "format=yuv420p")


@unittest.skipUnless(shutil.which(media.FFMPEG), "needs ffmpeg")
class PrepareClip(unittest.TestCase):
    def test_section_with_reference(self):
        d = tempfile.mkdtemp()
        try:
            app = FakeApp(d)
            app.prepare = dubd.Dubd.prepare.__get__(app)
            jid, _ = app.db.create_job("a" * 40, "0", "de", "F", "clip:25.000-35.000")
            app.db.set_meta(jid, clip={"start": 25.0, "end": 35.0}, reference={"lang": "de", "name": "German (official)"})
            os.makedirs(app.jdir(jid))
            # what fetch_clip leaves: the section with a margin, film timestamps kept
            subprocess.run([media.FFMPEG, "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=25:d=30",
                            "-f", "lavfi", "-i", "sine=f=300:d=30", "-f", "lavfi", "-i", "sine=f=500:d=30",
                            "-map", "0", "-map", "1", "-map", "2", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25",
                            "-c:a", "aac", "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=ger",
                            "-output_ts_offset", "15", "-f", "matroska", app.jdir(jid, "source")], check=True)
            app.db.advance(jid, "prepare")
            app.prepare(jid)
            j = app.db.job(jid)
            self.assertAlmostEqual(j["duration"], 10.0, places=2)
            self.assertEqual(j["stage"], "separate")
            m = app.db.meta(jid)
            self.assertTrue(m["reference_track"])
            self.assertEqual(m["av_offset"], 0.0)
            for t in ("video", "orig", "ref"):
                with open(app.jdir(jid, "hls", t, "index.m3u8")) as f:
                    total = sum(dur for dur, _, _ in media.parse_media_playlist(f.read()))
                self.assertLess(abs(total - 10.0), 0.6, (t, total))
            dur = float(subprocess.run([media.FFPROBE, "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0",
                                        app.jdir(jid, "audio.flac")], capture_output=True, text=True, check=True).stdout)
            self.assertLess(abs(dur - 10.0), 0.1)
            self.assertFalse(os.path.exists(app.jdir(jid, "source")))
            app.db.set(jid, stage="voice")
            master = app.master(jid, "https://x/dub/hls/1")
            self.assertIn('NAME="German (official)",LANGUAGE="de"', master)
            self.assertIn("ref.m3u8", master)
            self.assertNotIn("ref.m3u8", app.master(jid, "b", dub_only=True))
            h = FakeH("GET")
            dubd.serve_hls(app, h, jid, ["ref.m3u8"], "b")
            self.assertEqual(h.code, 200)
            h = FakeH("GET")
            dubd.serve_hls(app, h, jid, ["ref.m3u8"], "b", dub_only=True)
            self.assertEqual(h.code, 404)
            h = FakeH("GET")
            dubd.hls_file(app, h, jid, ["ref", "r-init.mp4"])
            self.assertEqual(h.code, 200)
            self.assertEqual([p[0] for p in app.noted], [jid])
            dubd.hls_file(app, FakeH("HEAD"), jid, ["ref", "r-init.mp4"])
            dubd.hls_file(app, FakeH("GET"), jid, ["ref", "none.mp4"])
            self.assertEqual(len(app.noted), 1)
        finally:
            shutil.rmtree(d)


class Plays(unittest.TestCase):
    """The line the vault's cleaner reads (modules/nixos/webtor/vault-gc.nix)."""

    def test_line(self):
        app = dubd.Dubd.__new__(dubd.Dubd)
        app.plays, app.plays_lock = {}, threading.Lock()
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        app.jdir = lambda *p: os.path.join(tmp.name, *map(str, p))
        os.makedirs(app.jdir(7, "hls", "video"))
        for n, size in (("1.m4s", 30), ("2.m4s", 12)):
            with open(app.jdir(7, "hls", "video", n), "wb") as f:
                f.write(b"x" * size)
        self.assertEqual(app.hls_size(9), 0)
        film, clip = {"id": 7, "infohash": "A" * 40, "meta": "{}"}, {"id": 8, "infohash": "b" * 40, "meta": '{"clip": {"start": 1, "end": 2}}'}
        with mock.patch("dubbing.dubd.time.monotonic", return_value=100.0):
            app.note_play(film, 5)
            app.note_play(film, 6)
            app.note_play(clip, 7)
            with self.assertNoLogs("dubd"):
                app.log_plays()
        with mock.patch("dubbing.dubd.time.monotonic", return_value=161.0), self.assertLogs("dubd") as got:
            app.log_plays()
        self.assertEqual([r.getMessage() for r in got.records], [f"played infohash={'a' * 40} bytes=11 job=7 of=42"])
        self.assertEqual(app.plays, {})

    def test_needs(self):
        app = dubd.Dubd.__new__(dubd.Dubd)
        app.needs_at = app.alive_at = float("-inf")
        job = {"infohash": "C" * 40, "state": "active", "stage": "queued"}
        app.db = mock.Mock()
        app.db.jobs.return_value = [job, job | {"infohash": "d" * 40, "stage": "voice"},
                                    job | {"infohash": "e" * 40, "state": "paused"}]
        with self.assertLogs("dubd") as got:
            app.log_needs()
        self.assertEqual([r.getMessage() for r in got.records],
                         [f"needs infohash={'c' * 40}", "recording what is played"])
        with self.assertNoLogs("dubd"):
            app.log_needs()


if __name__ == "__main__":
    unittest.main()
