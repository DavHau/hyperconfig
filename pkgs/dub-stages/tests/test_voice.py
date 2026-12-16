"""k_voice end to end with fake GPU steps (no models): an H job in progress
resumes as H on its old takes, a fresh job runs recipe A (anchors, target
anchors, per-character model), a line without an intelligible take gets a
retry and is still voiced. Needs numpy + soundfile + librosa (the stage's
"front" environment, which the package's checkPhase uses); skipped where
they are missing."""
import hashlib
import json
import os
import tempfile
import unittest

try:
    import numpy as np
    import soundfile as sf
    import librosa  # noqa: F401  (audio.trim / resample)
except ImportError:  # pragma: no cover
    np = None


def jread(p):
    with open(p) as f:
        return json.load(f)


def jwrite(p, o):
    with open(p, "w") as f:
        json.dump(o, f)


@unittest.skipIf(np is None, "numpy/soundfile/librosa not available")
class VoiceStage(unittest.TestCase):
    def setUp(self):
        from dub_stages import stage
        self.stage = stage
        self.root = tempfile.mkdtemp()
        self.env = dict(os.environ)
        os.environ["XDG_CACHE_HOME"] = self.root
        os.environ.pop("DUB_VOICE_RECIPE", None)
        self.old = (stage.step, stage.SHORTEN_ROUNDS)
        stage.SHORTEN_ROUNDS = 0
        self.new, self.cer = [], (lambda t: 0.0)
        stage.step = self.fake_step

    def tearDown(self):
        self.stage.step, self.stage.SHORTEN_ROUNDS = self.old
        os.environ.clear()
        os.environ.update(self.env)

    def fake_step(self, py, module, args, lo, hi):
        J = jread(args[1])
        if module == "dub_stages.gpu_tts":
            for t in J["takes"]:
                if not os.path.exists(t["out"]):
                    n = int(48000 * (0.6 + (t["seed"] % 100) / 100))
                    sf.write(t["out"], (0.1 * np.sin(np.arange(n) / 10)).astype(np.float32), 48000)
                    self.new.append(os.path.basename(t["out"]))
            return
        for t in J["takes"]:
            if os.path.exists(t["score"]):
                continue
            a, sr = sf.read(t["take"])
            sf.write(t["fit"], a, sr)
            h = int(hashlib.sha256(t["take"].encode()).hexdigest()[:6], 16)
            rec = dict(raw_s=len(a) / sr, cer=self.cer(t), sim=(h % 100) / 100, text=t["text"], **(t.get("meta") or {}))
            if J.get("lid"):
                rec["p_src"] = ((h >> 8) % 40) / 100
            if t.get("sim_ref"):
                rec["sim_anchor"] = ((h >> 4) % 100) / 100
            jwrite(t["score"], rec)

    def job(self, job, nlines, speakers, chunk=0, short=()):
        d = os.path.join(self.root, f"task-{job}-{chunk}")
        os.makedirs(d, exist_ok=True)
        dur = nlines * 3.0 + 1
        t = np.arange(int(dur * 48000)) / 48000
        v = (0.2 * np.sin(2 * np.pi * 150 * t)).astype(np.float32)
        sf.write(os.path.join(d, "vocals.flac"), np.stack([v, v], 1), 48000)
        lines = [dict(start=i * 3.0, end=i * 3.0 + (0.3 if speakers[i % len(speakers)] in short else 2.0),
                      speaker=speakers[i % len(speakers)], text=f"Hallo Welt Zeile {i}", source=f"Hello line {i}")
                 for i in range(nlines)]
        jwrite(os.path.join(d, "lines.json"), dict(chunk=chunk, start=0, end=dur, duration=dur, lang="de", lines=lines))
        jwrite(os.path.join(d, "task.json"), dict(job=job, lang="de"))
        return d

    def cache(self, job):
        return os.path.join(self.root, "dub-stages", f"job-{job}")

    def picks(self, job, chunk):
        return jread(os.path.join(self.cache(job), "voice", f"chunk-{chunk:05d}", "picks.json"))

    def test_running_h_job_resumes_as_h(self):
        from dub_stages import plan
        c = self.cache(6)
        os.makedirs(os.path.join(c, "voice", "chunk-00000"))
        open(os.path.join(c, "voice", "chunk-00000", "voice.flac"), "w").close()
        d = self.job(6, 6, ["Ann", "Bob"], chunk=1)
        tk = os.path.join(c, "voice", "chunk-00001", "takes")
        os.makedirs(tk)
        for i, l in enumerate(jread(os.path.join(d, "lines.json"))["lines"]):
            for be in ("omni", "vox"):
                for k in range(3):
                    sf.write(os.path.join(tk, f"{i}-{plan.text_key(l['text'])}-{be}{k}.wav"),
                             np.zeros(48000, np.float32) + 0.05, 48000)
        self.stage.run("voice", d)
        self.assertEqual(self.new, [], "the old takes are reused")
        p = self.picks(6, 1)
        self.assertEqual(p["recipe"]["name"], "H")
        self.assertTrue(all(v is not None for v in p["lines"].values()))
        self.stage.run("voice", self.job(6, 4, ["Ann"], chunk=2))
        self.assertEqual(self.picks(6, 2)["recipe"]["name"], "H", "the job stays H to its end")

    def test_fresh_job_runs_a(self):
        os.environ["DUB_VOICE_RECIPE"] = "A"
        self.stage.run("voice", self.job(7, 12, ["Ann", "Bob", "Tiny"], short=("Tiny",)))
        p = self.picks(7, 0)
        self.assertEqual(p["recipe"]["name"], "A")
        self.assertEqual([k for k, v in p["lines"].items() if v is None], [], "no line lost")
        idx = jread(os.path.join(self.cache(7), "anchors", "index.json"))
        self.assertEqual(sorted(idx), ["Ann", "Bob"], "a speaker with only 0.3 s lines keeps per-line references")
        self.assertTrue(os.path.exists(os.path.join(self.cache(7), "anchors", f"{idx['Ann']['n']}.de.wav")))
        self.assertTrue(any(v["ref"].endswith(".de.wav") for v in p["lines"].values()))
        self.assertEqual(sorted(p["models"]), ["Ann", "Bob", "Tiny"], "one model per character with >= 4 lines")

    def test_fresh_german_job_runs_s(self):
        self.jobs = []
        old = self.fake_step

        def spy(py, module, args, lo, hi):
            if module == "dub_stages.gpu_tts":
                J = jread(args[1])
                for t in J["takes"]:
                    self.assertTrue(t["prompt"] and os.path.exists(t["prompt"]), "every take has a delivery prompt")
                self.jobs.append((args[0], J))
            return old(py, module, args, lo, hi)
        self.stage.step = spy
        self.stage.run("voice", self.job(10, 8, ["Ann", "Bob", "Tiny"], short=("Tiny",)))
        p = self.picks(10, 0)
        self.assertEqual(p["recipe"]["name"], "S")
        self.assertEqual([k for k, v in p["lines"].items() if v is None], [], "no line lost")
        self.assertEqual({b for b, _ in self.jobs}, {"conf"}, "only Confucius4 takes")
        takes = [t for _, j in self.jobs for t in j["takes"]]
        idx = jread(os.path.join(self.cache(10), "anchors", "index.json"))
        ann = [t for t in takes if t["ref"].endswith(f"anchors/{idx['Ann']['n']}.wav")]
        self.assertTrue(ann, "the voice is the character's English anchor (no target-language anchor)")
        self.assertTrue(all(t["shift"] == 1.0 and t["min_rate"] == 0.75 for t in takes), "every take carries the shift")
        self.assertEqual(len({t["prompt"] for t in ann}), len({t["text"] for t in ann}), "a prompt per line")
        self.assertTrue(all(t["prompt"].endswith(".own.wav") for t in ann), "2 s lines: their own clip")
        tiny = [t for t in takes if "Zeile 2" in t["text"]]
        self.assertTrue(tiny and not tiny[0]["prompt"].endswith(".own.wav"), "0.3 s line: the extended clip")
        self.assertFalse(os.path.exists(os.path.join(self.cache(10), "anchors", f"{idx['Ann']['n']}.de.wav")))

    def test_conf_length_compression(self):
        from dub_stages import c4tts
        sr, hop = 22050, 256
        # 100 tokens = 172 frames ~ 2.0 s
        self.assertEqual(c4tts.target_frames(100, None, sr, hop, 0.75), 172, "no slot: natural")
        self.assertEqual(c4tts.target_frames(100, 3.0, sr, hop, 0.75), 172, "fits: never stretched")
        self.assertEqual(c4tts.target_frames(100, 1.8, sr, hop, 0.75), int(1.8 * sr / hop), "slightly long: to the slot")
        self.assertEqual(c4tts.target_frames(100, 0.5, sr, hop, 0.75), 129, "far too long: at most to 75 %")

    def test_only_long_lines_keep_line_refs(self):
        d = self.job(9, 4, ["Long"])
        L = jread(os.path.join(d, "lines.json"))
        for i, l in enumerate(L["lines"]):
            l["start"], l["end"] = i * 20.0, i * 20.0 + 14.0
        L["duration"] = L["end"] = 81.0
        jwrite(os.path.join(d, "lines.json"), L)
        t = np.arange(int(81 * 48000)) / 48000
        v = (0.2 * np.sin(2 * np.pi * 150 * t)).astype(np.float32)
        sf.write(os.path.join(d, "vocals.flac"), np.stack([v, v], 1), 48000)
        self.stage.run("voice", d)
        p = self.picks(9, 0)
        self.assertTrue(all(v and v["ref"].startswith("voice/") for v in p["lines"].values()),
                        "no anchor from lines over 12 s: per-line references")

    def test_unintelligible_line_retried_and_kept(self):
        self.cer = lambda t: 0.6 if "Zeile 3" in t["text"] else 0.0
        self.stage.run("voice", self.job(8, 8, ["Ann", "Bob"]))
        p = self.picks(8, 0)
        self.assertEqual(p["lines"]["3"]["retried"], 1)
        self.assertIsNotNone(p["lines"]["3"], "kept, not silent")

    def test_redub_drops_the_pin_and_runs_the_current_default(self):
        """A German job pinned to A (voiced before N): a re-dub's reset
        {voice: 1} drops the pin, the chunk's cached voice and the German
        anchors once; the chunk is voiced again with the default (S) and result.json says
        so. English anchors and the translation cache stay; a stale
        generation (or a second run) drops nothing."""
        os.environ["DUB_VOICE_RECIPE"] = "A"
        d = self.job(11, 8, ["Ann", "Bob"])
        self.stage.run("voice", d)
        c = self.cache(11)
        self.assertEqual(jread(os.path.join(c, "voice-recipe-de.json"))["name"], "A")
        self.assertEqual(jread(os.path.join(d, "result.json"))["recipe"], "A")
        idx = jread(os.path.join(c, "anchors", "index.json"))
        self.assertTrue(os.path.exists(os.path.join(c, "anchors", f"{idx['Ann']['n']}.de.wav")))
        os.makedirs(os.path.join(c, "translate-de"))
        jwrite(os.path.join(c, "translate-de", "batch-0000.json"), {"0": "x"})
        del os.environ["DUB_VOICE_RECIPE"]
        # without a reset the job keeps its recipe (the chunk is cached)
        self.stage.run("voice", self.job(11, 8, ["Ann", "Bob"], chunk=1))
        self.assertEqual(self.picks(11, 1)["recipe"]["name"], "A", "a running job keeps its pin")
        # the re-dub
        d = self.job(11, 8, ["Ann", "Bob"])
        t = jread(os.path.join(d, "task.json"))
        jwrite(os.path.join(d, "task.json"), dict(t, generation=1, reset={"voice": 1}))
        self.new = []
        self.stage.run("voice", d)
        self.assertTrue(self.new, "voiced again, not the cached chunk")
        self.assertEqual(self.picks(11, 0)["recipe"]["name"], "S")
        self.assertEqual(jread(os.path.join(c, "voice-recipe-de.json"))["name"], "S")
        res = jread(os.path.join(d, "result.json"))
        self.assertEqual(res["recipe"], "S")
        self.assertTrue(res["pipeline"].startswith("stages-"))
        self.assertFalse(os.path.exists(os.path.join(c, "voice", "chunk-00001")), "other chunks' old voices dropped too")
        idx2 = jread(os.path.join(c, "anchors", "index.json"))
        self.assertEqual(idx2["Ann"]["n"], idx["Ann"]["n"], "English anchors kept")
        self.assertFalse(any(k.startswith("target_") for v in idx2.values() for k in v), "German anchor records dropped")
        self.assertFalse(os.path.exists(os.path.join(c, "anchors", f"{idx['Ann']['n']}.de.wav")))
        self.assertTrue(os.path.exists(os.path.join(c, "translate-de", "batch-0000.json")), "translation cache kept")
        # the next chunk of the same generation: no second reset
        d1 = self.job(11, 8, ["Ann", "Bob"], chunk=1)
        jwrite(os.path.join(d1, "task.json"), dict(t, generation=1, reset={"voice": 1}))
        self.stage.run("voice", d1)
        self.assertTrue(os.path.exists(os.path.join(c, "voice", "chunk-00000", "voice.flac")), "chunk 0 stays")
        self.assertEqual(self.picks(11, 1)["recipe"]["name"], "S")

    def test_reset_translate_and_bad_values(self):
        c = self.cache(12)
        os.makedirs(os.path.join(c, "translate-de"))
        os.makedirs(os.path.join(c, "transcribe"))
        jwrite(os.path.join(c, "cast-de.json"), {})
        self.stage.apply_reset(c, {"translate": True, "voice": "2", "../x": 5})
        self.assertTrue(os.path.isdir(os.path.join(c, "translate-de")), "only int generations count")
        self.stage.apply_reset(c, {"translate": 1, "voice": 1})
        self.assertFalse(os.path.exists(os.path.join(c, "translate-de")))
        self.assertFalse(os.path.exists(os.path.join(c, "cast-de.json")))
        self.assertTrue(os.path.isdir(os.path.join(c, "transcribe")), "the transcript stays")
        self.assertEqual(sorted(os.listdir(c)), ["reset.json", "transcribe"])


if __name__ == "__main__":
    unittest.main()
