"""Unit tests: re-dub with the current pipeline (POST /dub/api/jobs/<id>/redub).
A finished job with a mixed dub track is re-dubbed from voice / translate:
tasks of the redone kinds go away (a stale worker gets 410), the chunks go
back to pending while the old dub keeps playing, markers stay, each
re-mixed chunk replaces its old segments, made_with is recorded per chunk,
and the worker's task carries the generation and reset for the stage."""
import json
import os
import shutil
import subprocess
import tempfile
import threading
import unittest

from dubbing import dubd, media, store
from test_markers import FakeH, call


class App:
    """dubd.Dubd's state without its secrets and sockets."""

    def __init__(self, d):
        self.state = d
        self.db = store.DB(os.path.join(d, "s.sqlite"))
        self.logs, self.public_url, self.addon_token = {}, "https://x/dub", "tok"
        self.worker_token, self.lease_s, self.min_free = "wt", 60.0, 0
        self.chunk_target, self.first_chunk = 30.0, 20.0
        self.wake, self.step_lock = threading.Event(), threading.Lock()
        self.worker_seen, self.worker_state = 0.0, {}
        self.restoring = set()
        self.threads = []

    def jdir(self, jid, *p):
        return os.path.join(self.state, "jobs", str(int(jid)), *p)

    def jlog(self, jid, msg):
        self.logs.setdefault(jid, []).append(msg)

    def link_later(self, jid):
        pass

    def guard(self, jid, fn):
        fn(jid)

    def restore_audio_later(self, jid):   # synchronous in the tests
        self.restore_audio(jid)

    for _n in ("master", "playlist", "job_view", "gpu_view", "step", "plan", "chunk_inputs", "slice", "voice_step", "mix",
               "finish", "sweep_dub", "redub", "restore_audio"):
        locals()[_n] = getattr(dubd.Dubd, _n)
    del _n


def wcall(app, method, path, body=None, token="wt"):
    h = FakeH(method, {"Authorization": "Bearer " + token, "Content-Length": str(len(body or b""))}, body or b"")
    import io
    h.rfile = io.BytesIO(body or b"")
    dubd.worker_route(app, h, path)
    return h


def sine(path, dur, f=300):
    subprocess.run([media.FFMPEG, "-loglevel", "error", "-y", "-f", "lavfi", "-i", f"sine=f={f}:d={dur}", "-ac", "2", "-ar", "48000",
                    "-c:a", "flac", path], check=True)


@unittest.skipUnless(shutil.which(media.FFMPEG), "needs ffmpeg")
class Redub(unittest.TestCase):
    DUR = 70.0

    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.app = App(self.d)
        a = self.app
        self.jid, _ = a.db.create_job("c" * 40, "0", "de", "Dexter.mkv")
        jid = self.jid
        os.makedirs(a.jdir(jid, "hls", "orig"))
        os.makedirs(a.jdir(jid, "hls", "dub"))
        # the original audio as prepare leaves it (HLS) and audio.flac
        sine(a.jdir(jid, "audio.flac"), self.DUR)
        media.run([media.FFMPEG, "-loglevel", "error", "-y", "-i", "file:" + a.jdir(jid, "audio.flac"), "-c:a", "aac", "-ac", "2"]
                  + media.hls_args(a.jdir(jid, "hls", "orig", "o-"), "o-init.mp4", a.jdir(jid, "hls", "orig", "index.m3u8")))
        a.db.set(jid, duration=self.DUR)
        a.db.set_meta(jid, av_offset=0.0)
        segs = [{"start": s, "end": s + 4, "speaker": "S0", "text": f"line {i}"} for i, s in enumerate(range(1, 66, 6))]
        with open(a.jdir(jid, "script.json"), "w") as f:
            json.dump({"segments": segs}, f)
        a.db.advance(jid, "separate")
        self.run_job(recipe="A")
        self.assertEqual(a.db.job(jid)["state"], "done")

    def tearDown(self):
        shutil.rmtree(self.d)

    # a worker that does every task at once (the stub stage's outputs)
    def work(self, recipe):
        a, done = self.app, 0
        while True:
            t = a.db.lease(list(dubd.TASK_INPUTS), 60)
            if not t:
                return done
            jid, k = t["job"], t["kind"]
            cdir = a.jdir(jid, "chunks", f"{t['chunk']:04d}") if k == "voice" else a.jdir(jid)
            if k == "voice" and not os.path.exists(os.path.join(cdir, "lines.json")):
                a.chunk_inputs(jid, t["chunk"])
            if k == "separate":
                for n in ("vocals.flac", "background.flac"):
                    shutil.copy(a.jdir(jid, "audio.flac"), a.jdir(jid, n))
            elif k == "transcribe":
                pass   # script.json is there
            elif k == "translate":
                with open(a.jdir(jid, "script.json")) as f:
                    s = json.load(f)
                for x in s["segments"]:
                    x["text"] = f"[{recipe}] " + x["text"]
                with open(a.jdir(jid, "translation.json"), "w") as f:
                    json.dump(s, f)
            else:
                shutil.copy(os.path.join(cdir, "vocals.flac"), os.path.join(cdir, "voice.flac"))
            body = json.dumps({"result": {"pipeline": "stub", "recipe": recipe}}).encode()
            h = wcall(a, "POST", f"/worker/v1/tasks/{t['id']}/done", body)
            self.assertEqual(h.code, 204, h.out)
            done += 1

    def run_job(self, recipe, rounds=60):
        a = self.app
        for _ in range(rounds):
            j = a.db.job(self.jid)
            if j["state"] != "active":
                return
            with a.step_lock:
                a.step(j)
            self.work(recipe)
        self.fail("job did not finish")

    def view(self):
        return json.loads(call(self.app, "GET", f"/dub/api/jobs/{self.jid}", gate=False).out)

    def test_redub_voice_of_a_done_job(self):
        a, jid = self.app, self.jid
        a.db.add_marker(jid, 12.5, "accent", "old voice")
        v0 = self.view()
        self.assertEqual(v0["made_with"], {"recipe A · stub": len(v0["chunks"])})
        old_uris = [u for _, u, _ in a.db.segments(jid)]
        n_chunks = len(v0["chunks"])
        self.assertGreater(n_chunks, 1)
        h = call(a, "POST", f"/dub/api/jobs/{jid}/redub", {"from": "voice"})
        self.assertEqual(h.code, 200, h.out)
        r = json.loads(h.out)
        self.assertEqual((r["generation"], r["from"], r["redo"]), (1, "voice", ["separate", "voice"]),
                         "a finished job's stems were deleted: separation again")
        j = a.db.job(jid)
        self.assertEqual((j["state"], j["stage"]), ("active", "separate"))
        v = self.view()
        self.assertTrue(v["playable"] and v["redub"]["active"] and v["generation"] == 1)
        self.assertEqual(len(a.db.markers(jid)), 1, "markers kept")
        self.assertEqual([u for _, u, _ in a.db.segments(jid)], old_uris, "the old dub plays on")
        self.assertIsNotNone(a.playlist(jid, "dub", "p"))
        self.assertEqual({c["state"] for c in a.db.chunks(jid)}, {"pending"})
        self.assertIsNone(a.db.task_of(jid, "voice", 0), "old voice tasks gone")
        self.assertEqual(a.db.task_of(jid, "translate")["state"], "done", "translation kept")
        # the scheduler restores audio.flac from the HLS (deleted when done) and queues separate
        self.assertFalse(os.path.exists(a.jdir(jid, "audio.flac")))
        with a.step_lock:
            a.step(a.db.job(jid))
        self.assertTrue(os.path.exists(a.jdir(jid, "audio.flac")))
        dur = float(subprocess.run([media.FFPROBE, "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0",
                                    a.jdir(jid, "audio.flac")], capture_output=True, text=True, check=True).stdout)
        self.assertLess(abs(dur - self.DUR), 0.2)
        with a.step_lock:
            a.step(a.db.job(jid))   # now the separate task
        # the worker's task carries the generation and the reset
        h = wcall(a, "POST", "/worker/v1/lease", json.dumps({"kinds": ["separate"]}).encode())
        task = json.loads(h.out)["task"]
        self.assertEqual((task["generation"], task["reset"]), (1, {"separate": 1, "voice": 1}))
        a.db.q("UPDATE tasks SET state='pending' WHERE id=?", task["id"])
        self.run_job(recipe="N")
        v = self.view()
        self.assertEqual(v["state"], "done")
        self.assertEqual(v["made_with"], {"recipe N · stub": n_chunks})
        self.assertFalse(v["redub"]["active"])
        new = [u for _, u, _ in a.db.segments(jid)]
        self.assertTrue(all(u.startswith("fg1-") for u in new), new[:3])
        self.assertEqual(sorted({c for c, in [(r["chunk"],) for r in a.db.q("SELECT chunk FROM segments WHERE job=?", jid)]}),
                         list(range(n_chunks)))
        left = set(os.listdir(a.jdir(jid, "hls", "dub")))
        self.assertFalse(left & set(old_uris), "the old fragments are swept once done")
        self.assertLess(abs(sum(d for d, _, _ in a.db.segments(jid)) - self.DUR), 1.0)
        self.assertEqual(len(a.db.markers(jid)), 1)

    def test_old_dub_until_each_chunk_is_replaced(self):
        a, jid = self.app, self.jid
        old = a.db.segments(jid)
        # re-dub from voice of an unfinished job keeps its stems: straight to voice
        for n in ("vocals.flac", "background.flac"):
            sine(a.jdir(jid, n), self.DUR)
        a.db.set(jid, state="paused", stage="voice")
        r = json.loads(call(a, "POST", f"/dub/api/jobs/{jid}/redub", {}).out)
        self.assertEqual((r["stage"], r["redo"]), ("voice", ["voice"]))
        with a.step_lock:
            a.step(a.db.job(jid))   # plan nothing; queues two voice tasks
        self.work("N")
        with a.step_lock:
            a.step(a.db.job(jid))   # mixes chunk 0
        segs = a.db.q("SELECT chunk, uri FROM segments WHERE job=? ORDER BY seq", jid)
        self.assertEqual(len({s["chunk"] for s in segs}), len(a.db.chunks(jid)), "every chunk still has audio")
        self.assertTrue(all(s["uri"].startswith("fg1-") == (s["chunk"] == 0) for s in segs), [tuple(s) for s in segs])
        self.assertEqual([s["chunk"] for s in segs], sorted(s["chunk"] for s in segs), "film order")
        self.assertEqual(a.db.job(jid)["dubbed_until"], self.DUR, "the dubbed range does not shrink")
        for tr in ("dub", "orig"):
            self.assertIn("#EXT-X-ENDLIST", a.playlist(jid, tr, "p"), f"{tr}: a whole-film dub stays a finished film")
        v = self.view()
        self.assertEqual(v["sample_chunk"], 0, "the sample is the newest re-dubbed chunk")
        self.assertEqual(v["made_with"], {"recipe N · stub": 1, "recipe A · stub": len(v["chunks"]) - 1})
        self.assertLess(abs(sum(d for d, _, _ in a.db.segments(jid)) - sum(d for d, _, _ in old)), 0.5, "same running time")

    def test_stale_worker_results_are_rejected(self):
        a, jid = self.app, self.jid
        for n in ("vocals.flac", "background.flac"):
            sine(a.jdir(jid, n), self.DUR)
        a.db.set(jid, state="active", stage="voice")
        a.db.q("UPDATE chunks SET state='pending' WHERE job=? AND idx=0", jid)
        a.db.q("DELETE FROM tasks WHERE job=? AND kind='voice' AND chunk=0", jid)
        with a.step_lock:
            a.step(a.db.job(jid))
        t = a.db.lease(["voice"], 60)
        self.assertEqual(t["chunk"], 0)
        cdir = a.jdir(jid, "chunks", "0000")
        shutil.copy(os.path.join(cdir, "vocals.flac"), os.path.join(cdir, "voice.flac"))
        # the re-dub lands while the worker holds the task
        self.assertEqual(call(a, "POST", f"/dub/api/jobs/{jid}/redub", {"from": "voice"}).code, 200)
        for verb, body in (("done", b"{}"), ("heartbeat", b"{}"), ("fail", b"{}"), ("yield", b"{}")):
            self.assertEqual(wcall(a, "POST", f"/worker/v1/tasks/{t['id']}/{verb}", body).code, 410, verb)
        self.assertEqual(wcall(a, "PUT", f"/worker/v1/tasks/{t['id']}/output/voice.flac", b"x").code, 410)
        self.assertEqual(wcall(a, "GET", f"/worker/v1/tasks/{t['id']}/input/vocals.flac").code, 410)
        self.assertFalse(os.path.exists(cdir), "the old chunk inputs/outputs are gone")
        self.assertEqual({c["state"] for c in a.db.chunks(jid)}, {"pending"})
        # the new task is a new id; the old id never comes back
        with a.step_lock:
            a.step(a.db.job(jid))
        self.assertGreater(a.db.task_of(jid, "voice", 0)["id"], t["id"])

    def test_redub_from_translate(self):
        a, jid = self.app, self.jid
        for n in ("vocals.flac", "background.flac"):
            sine(a.jdir(jid, n), self.DUR)
        tr = a.db.task_of(jid, "translate")["id"]
        r = json.loads(call(a, "POST", f"/dub/api/jobs/{jid}/redub", {"from": "translate"}).out)
        self.assertEqual((r["stage"], r["redo"]), ("translate", ["translate", "voice"]))
        self.assertIsNone(a.db.task(tr), "the old translation task is gone")
        self.assertEqual(a.db.task_of(jid, "transcribe")["state"], "done")
        self.run_job(recipe="N")
        with open(a.jdir(jid, "translation.json")) as f:
            self.assertTrue(json.load(f)["segments"][0]["text"].startswith("[N] "), "a new translation")
        v = self.view()
        self.assertEqual(v["passes_made_with"]["translate"], {"pipeline": "stub", "recipe": "N"})
        self.assertEqual(v["made_with"], {"recipe N · stub": len(v["chunks"])})
        self.assertTrue(any("same" in m and "chunks" in m for m in a.logs[jid]), "same cuts: chunks kept")

    def test_new_script_with_other_cuts_drops_the_old_dub(self):
        a, jid = self.app, self.jid
        for n in ("vocals.flac", "background.flac"):
            sine(a.jdir(jid, n), self.DUR)
        call(a, "POST", f"/dub/api/jobs/{jid}/redub", {"from": "transcribe"})
        with open(a.jdir(jid, "script.json"), "w") as f:   # what a new ASR would say
            json.dump({"segments": [{"start": 2, "end": 3, "text": "a"}, {"start": 40, "end": 41, "text": "b"}]}, f)
        self.run_job(recipe="N")
        self.assertEqual(a.db.job(jid)["state"], "done")
        self.assertTrue(all(u.startswith("fg1-") for _, u, _ in a.db.segments(jid)))
        self.assertLess(abs(sum(d for d, _, _ in a.db.segments(jid)) - self.DUR), 1.0)

    def test_requests(self):
        a, jid = self.app, self.jid
        u = f"/dub/api/jobs/{jid}/redub"
        self.assertEqual(call(a, "POST", u, {"from": "voice"}, gate=False).code, 403, "the gate")
        for bad in ({"from": "separate"}, {"from": "../x"}, {"from": ["voice"]}, [1]):
            with self.assertRaises(ValueError, msg=bad):
                call(a, "POST", u, bad)
        self.assertEqual(call(a, "POST", "/dub/api/jobs/999/redub", {}).code, 404)
        self.assertEqual(call(a, "GET", u, gate=False).code, 404, "POST only")
        j2, _ = a.db.create_job("d" * 40, "0", "de", "New.mkv")
        self.assertEqual(call(a, "POST", f"/dub/api/jobs/{j2}/redub", {}).code, 409, "nothing fetched yet")
        # twice in a row: the second bumps the generation again; the job is
        # still at separate from the first, which keeps running (not redone)
        self.assertEqual(json.loads(call(a, "POST", u, {}).out)["generation"], 1)
        r = json.loads(call(a, "POST", u, {"from": "translate"}).out)
        self.assertEqual((r["generation"], r["stage"], r["redo"]), (2, "separate", ["translate", "voice"]))
        self.assertEqual(a.db.meta(jid)["reset"], {"separate": 1, "voice": 2, "translate": 2})

    def test_result_validation(self):
        self.assertEqual(dubd.parse_result({"pipeline": "stages-1a2b3c4d", "recipe": "N+prompt=line"}),
                         {"pipeline": "stages-1a2b3c4d", "recipe": "N+prompt=line"})
        self.assertIsNone(dubd.parse_result({"pipeline": "<b>", "recipe": "x" * 81}))
        self.assertIsNone(dubd.parse_result("N"))
        self.assertEqual(dubd.parse_result({"recipe": "N", "path": "/etc"}), {"recipe": "N"})


if __name__ == "__main__":
    unittest.main()
