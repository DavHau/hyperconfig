"""Unit tests of dub-bench on synthetic data (numpy only, no model, no
GPU): intervals, missing-voice runs and their stage trace, line windows,
tone/accent calibration and flags, speaker mapping, fault injection and
its recall, marker comparison, and the stage keep-shim."""
import json
import os
import subprocess
import sys
import tempfile
import unittest

import numpy as np

from dub_bench import analysis as A
from dub_bench import inject as I
from dub_bench import markers as M

SR = 16000


def tone(f, s, sr=SR, amp=0.3):
    t = np.arange(int(s * sr)) / sr
    return (amp * np.sin(2 * np.pi * f * t)).astype(np.float32)


class Intervals(unittest.TestCase):
    def test_merge_subtract(self):
        self.assertEqual(A.merge([(2, 3), (0, 1), (0.9, 1.5)]), [(0, 1.5), (2, 3)])
        self.assertEqual(A.merge([(0, 1), (1.2, 2)], gap=0.3), [(0, 2)])
        self.assertEqual(A.subtract([(0, 10)], [(2, 3), (5, 6)]), [(0, 2), (3, 5), (6, 10)])
        self.assertEqual(A.subtract([(0, 1)], [(0, 1)]), [])
        self.assertAlmostEqual(A.overlap([(0, 2), (3, 4)], 1, 3.5), 1.5)

    def test_energy_vad_finds_speech(self):
        x = np.concatenate([np.zeros(SR), tone(200, 2.0), np.zeros(SR), tone(300, 1.0), np.zeros(SR)])
        iv = A.energy_vad(x, SR)
        self.assertEqual(len(iv), 2)
        self.assertAlmostEqual(iv[0][0], 1.0, delta=0.05)
        self.assertAlmostEqual(iv[0][1], 3.0, delta=0.05)
        self.assertAlmostEqual(iv[1][0], 4.0, delta=0.05)


class Missing(unittest.TestCase):
    def test_whole_line_missing(self):
        orig = [(1, 3), (5, 8)]
        ours = [(1.05, 2.9)]
        runs = A.missing_runs(orig, ours, 10)
        self.assertEqual(len(runs), 1)
        self.assertTrue(runs[0]["whole"])
        self.assertAlmostEqual(runs[0]["len"], 3.0, delta=0.01)
        self.assertTrue(A.missing_is_issue(runs[0]))

    def test_short_tail_is_minor(self):
        # German line ends 0.7 s before the English one: natural
        runs = A.missing_runs([(1, 4)], [(1, 3.3)], 10)
        self.assertEqual(len(runs), 1)
        self.assertTrue(runs[0]["tail"])
        self.assertFalse(A.missing_is_issue(runs[0]))
        # a gap inside an utterance is not a tail
        runs = A.missing_runs([(1, 6)], [(1, 2), (4, 6)], 10)
        self.assertFalse(runs[0]["tail"] or runs[0]["head"])
        self.assertTrue(A.missing_is_issue(runs[0]))

    def test_below_min_ignored_and_ref_cover(self):
        self.assertEqual(A.missing_runs([(1, 2)], [(1, 1.7)], 5), [])
        runs = A.missing_runs([(1, 3)], [], 5, ref_speech=[(1, 2)])
        self.assertAlmostEqual(runs[0]["ref_cover"], 0.5, delta=0.01)

    def test_trace(self):
        lines = {"0.0": dict(id="0.0", start=1, end=3, text="Hallo", winner=None, winner_known=True, n_scored=0),
                 "0.1": dict(id="0.1", start=5, end=7, text=""),
                 "0.2": dict(id="0.2", start=8, end=9, text="ja", winner=dict(model="omni0", fit_s=0.4),
                             winner_known=True)}
        run = dict(start=1, end=3, len=2, whole=True)
        self.assertEqual(A.trace_missing(run, lines, ["0.0"], None, [])[0], "all takes rejected")
        self.assertEqual(A.trace_missing(dict(run, start=5, end=7), lines, ["0.1"], None, [])[0], "empty translation")
        self.assertEqual(A.trace_missing(dict(start=12, end=13, len=1, whole=True), lines, [], [(0, 4)], [])[0],
                         "not diarized")
        self.assertEqual(A.trace_missing(dict(start=12, end=13, len=1, whole=True), lines, [], [(11, 14)], [])[0],
                         "not transcribed")
        r = A.trace_missing(dict(start=8.5, end=9, len=0.5, whole=False), lines, ["0.2"], None, [])
        self.assertEqual(r[0], "take too short")
        self.assertEqual(A.trace_missing(dict(start=8, end=9, len=1, whole=True), lines, ["0.2"], None, [])[0], "mix")
        # speech mostly outside the line's slot: the script's timing, not the voice stage
        self.assertEqual(A.trace_missing(dict(start=9.0, end=10.0, len=1.0, whole=False), lines, ["0.2"], None, [])[0],
                         "not transcribed")
        # ... unless the line has no take at all: that is the more actionable cause
        self.assertEqual(A.trace_missing(dict(start=2.5, end=4.0, len=1.5, whole=True), lines, ["0.0"], None, [])[0],
                         "all takes rejected")
        full = {"0.3": dict(id="0.3", start=10, end=14, text="lang", winner=dict(model="vox1", fit_s=2.5, tempo=1.2),
                            winner_known=True),
                "0.4": dict(id="0.4", start=20, end=24, text="lang", winner=dict(model="omni0", fit_s=3.9),
                            winner_known=True)}
        self.assertEqual(A.trace_missing(dict(start=12.6, end=13.4, len=0.8, whole=False), full, ["0.3"], None,
                                         [])[0], "take too short")
        self.assertEqual(A.trace_missing(dict(start=21.0, end=21.8, len=0.8, whole=False), full, ["0.4"], None,
                                         [])[0], "pause inside the take")

    def test_runs_lines(self):
        ls = [dict(id="a", start=0, end=2), dict(id="b", start=1.5, end=4)]
        self.assertEqual(A.runs_lines(dict(start=1.8, end=3.5), ls), ["b", "a"])


class Windows(unittest.TestCase):
    def test_line_windows_stop_at_next_line(self):
        w = A.line_windows([dict(id="a", start=1, end=2), dict(id="b", start=2.2, end=3)], 10)
        self.assertEqual(w["a"], (0.75, 2.2))
        self.assertAlmostEqual(w["b"][0], 1.95)
        self.assertAlmostEqual(w["b"][1], 3.6)


def rand_unit(rng, d=32):
    v = rng.normal(size=d)
    return v / np.linalg.norm(v)


class Tone(unittest.TestCase):
    def setUp(self):
        rng = np.random.default_rng(0)
        self.rng = rng
        self.cA, self.cB = rand_unit(rng), rand_unit(rng)

    def voice(self, c, noise=0.25):
        v = c + noise * rand_unit(self.rng)
        return v / np.linalg.norm(v)

    def test_outlier_flagged_and_reference_calibrated(self):
        lines = [dict(id=str(i), start=i * 3.0, speaker="A" if i % 2 else "B") for i in range(40)]
        ref = {l["id"]: self.voice(self.cA if l["speaker"] == "A" else self.cB) for l in lines}
        ours = dict(ref)
        ours["11"] = self.voice(self.cB)      # an A line that sounds like B
        ours["21"] = rand_unit(self.rng)      # an A line in a stranger's voice
        cal_rows = [dict(m, speech_s=3.0) for m in A.tone_metrics(lines, ref).values()]
        cal = A.calibrate(cal_rows, ["dist", "jump", "margin"])
        tm = A.tone_metrics(lines, ours)
        flagged = {i for i, m in tm.items() if A.flag_line(dict(m, speech_s=3.0), cal, None, 0.0)}
        self.assertIn("11", flagged)
        self.assertIn("21", flagged)
        self.assertLessEqual(len(flagged - {"11", "21", "9", "13", "19", "23"}), 2)
        self.assertGreater(tm["11"]["margin"], 0)
        self.assertEqual(tm["11"]["other"], "B")

    def test_short_lines_not_flagged(self):
        self.assertEqual(A.flag_line(dict(speech_s=0.5, dist=2.0, p_en=1.0), {"dist": {"all": 0.1}}, 0.2), [])

    def test_duration_bins(self):
        rows = [dict(speech_s=1.0, dist=0.5 + 0.01 * i) for i in range(10)] + \
               [dict(speech_s=5.0, dist=0.1 + 0.01 * i) for i in range(10)]
        cal = A.calibrate(rows, ["dist"])
        self.assertGreater(A.threshold(cal, "dist", 1.0), 0.5)
        self.assertLess(A.threshold(cal, "dist", 5.0), 0.25)


class Accent(unittest.TestCase):
    def test_threshold(self):
        ref = [0.01 * i for i in range(20)] + [0.9]
        t, how = A.accent_threshold(ref, fallback=0.1)
        self.assertAlmostEqual(t, float(np.percentile(ref, 97.5)))
        # never below the judge's own threshold
        self.assertEqual(A.accent_threshold([0.01 * i for i in range(20)], fallback=0.5)[0], 0.5)
        self.assertEqual(A.accent_threshold([0.1])[0], 0.5)
        self.assertEqual(A.flag_line(dict(speech_s=2, accent=0.4), {}, 0.3)[0][0], A.ACCENT)
        self.assertEqual(A.flag_line(dict(speech_s=0.5, accent=0.9), {}, 0.3), [])

    def test_accent_against_the_official_line(self):
        # above the floor but the native actor's line scores as high: not flagged
        self.assertFalse(A.accent_flagged(0.8, 0.7, hi=0.95, floor=0.7))
        self.assertTrue(A.accent_flagged(0.8, 0.4, hi=0.95, floor=0.7))
        self.assertTrue(A.accent_flagged(0.97, 0.9, hi=0.95, floor=0.7))      # beyond anything native
        self.assertTrue(A.accent_flagged(0.75, None, hi=0.95, floor=0.7))     # no official line
        self.assertFalse(A.accent_flagged(0.6, None, hi=0.95, floor=0.7))
        # official p97.5 below the floor (hi == floor): the same-line guard still holds
        self.assertFalse(A.accent_flagged(0.80, 0.85, hi=0.74, floor=0.74))
        self.assertTrue(A.accent_flagged(0.80, 0.40, hi=0.74, floor=0.74))
        # recalibrated paired rule: N2's Gordon lines (0.69 vs 0.42, 0.77 vs 0.36) flag; a clean
        # character's line 0.17 above its official line or under the paired floor does not
        self.assertTrue(A.accent_flagged(0.69, 0.42, hi=0.97, floor=0.741))
        self.assertTrue(A.accent_flagged(0.77, 0.36, hi=0.97, floor=0.741))
        self.assertFalse(A.accent_flagged(0.62, 0.45, hi=0.97, floor=0.741))
        self.assertFalse(A.accent_flagged(0.50, 0.20, hi=0.97, floor=0.741))
        self.assertFalse(A.accent_flagged(0.69, None, hi=0.97, floor=0.741))   # no official line: judge's own cut
        self.assertEqual(A.flag_line(dict(speech_s=2, accent=0.8, accent_ref=0.75, accent_floor=0.7), {}, 0.95), [])
        rows = [dict(speaker="B", accent=0.9, accent_ref=0.4)] * 4 + [dict(speaker="G", accent=0.4, accent_ref=0.4)] * 4
        rows += [dict(speaker="B", accent=0.1, accent_ref=None)] * 6   # unpaired lines do not enter the comparison
        # N2's Gordon (0.50 vs 0.36) is accented; a clean character below its official actor is not
        rows += [dict(speaker="N2G", accent=0.50, accent_ref=0.36)] * 5 + [dict(speaker="F", accent=0.41, accent_ref=0.65)] * 5
        ch = A.accent_characters(rows, floor=0.7)
        self.assertTrue(ch["B"]["accented"])
        self.assertFalse(ch["G"]["accented"])
        self.assertTrue(ch["N2G"]["accented"])
        self.assertFalse(ch["F"]["accented"])

    def test_wrong_language(self):
        self.assertEqual(A.wrong_language([], [], 0.95, 3.0), ["audio P(en) 0.95"])
        self.assertEqual(A.wrong_language([], [], 0.95, 0.6), [])     # "Hey." is a loan word
        self.assertEqual(A.wrong_language(["script"], ["cer"]), ["text: script", "take: cer"])

    def test_auc(self):
        self.assertEqual(A.auc([0.1, 0.2], [0.8, 0.9]), 1.0)
        self.assertEqual(A.auc([0.5], [0.5]), 0.5)
        self.assertIsNone(A.auc([], [1]))


class Speakers(unittest.TestCase):
    def test_cluster_and_map(self):
        rng = np.random.default_rng(3)
        ca, cb, cc = rand_unit(rng), rand_unit(rng), rand_unit(rng)
        X = [ca + 0.1 * rand_unit(rng) for _ in range(6)] + [cb + 0.1 * rand_unit(rng) for _ in range(5)] + \
            [cc + 0.1 * rand_unit(rng) for _ in range(4)]
        lab = A.agglomerative(X, 3)
        self.assertEqual(len(set(lab[:6])), 1)
        self.assertEqual(len(set(lab[6:11])), 1)
        self.assertEqual(len(set(lab)), 3)
        ours = ["Ann"] * 6 + ["Bob"] * 5 + ["Cid"] * 3 + ["Bob"]   # last line given to the wrong character
        conf, m = A.map_clusters(ours, lab)
        self.assertEqual(conf["Bob"][lab[14]], 1)
        self.assertEqual(m[lab[0]], "Ann")
        # the flag: in both independent tracks the line sounds like Cid
        lines = [dict(id=str(i), start=float(i), speaker=s) for i, s in enumerate(ours)]
        orig = {str(i): x for i, x in enumerate(X)}
        ref = {str(i): x + 0.05 * rand_unit(rng) for i, x in enumerate(X)}
        tracks = {"orig": A.tone_metrics(lines, orig), "ref": A.tone_metrics(lines, ref)}
        spk = {l["id"]: l["speaker"] for l in lines}
        self.assertEqual(A.wrong_character(list(spk), spk, tracks), {"14": ("Bob", "Cid")})
        # one track disagreeing (the official actor sounds like Bob there) -> no flag
        ref["14"] = cb + 0.1 * rand_unit(rng)
        tracks["ref"] = A.tone_metrics(lines, ref)
        self.assertEqual(A.wrong_character(list(spk), spk, tracks), {})


class Inject(unittest.TestCase):
    def test_place_and_choose(self):
        x = np.ones(SR * 4, np.float32)
        y = I.place(x, np.zeros(0, np.float32), SR, 2 * SR)
        self.assertEqual(float(np.abs(y[SR + 400:2 * SR - 400]).max()), 0.0)
        self.assertEqual(float(y[0]), 1.0)
        lines = [dict(id=str(i), start=i * 3.0, end=i * 3.0 + 2, speaker="A" if i % 2 else "B") for i in range(30)]
        rows = {l["id"]: dict(speech_s=2.0) for l in lines}
        pick = I.choose(lines, rows, 3, faults=("drop", "swap"))
        ids = [int(i) for v in pick.values() for i in v]
        self.assertEqual(len(ids), 6)
        self.assertTrue(all(abs(a - b) >= 2 for a in ids for b in ids if a != b))

    def test_recall(self):
        truth = [dict(fault="drop", line="1", start=3, end=5, expect=["missing"]),
                 dict(fault="accent", line="5", start=15, end=17, expect=["accent"])]
        flags = [dict(issue="missing", line="1", start=3.2, end=4.8), dict(issue="tone", line="5", start=15, end=17),
                 dict(issue="tone", line="9", start=27, end=29)]
        rec, extra = I.recall(truth, flags)
        self.assertEqual(rec, {"drop": (1, 1), "accent": (0, 1)})
        self.assertEqual([f["line"] for f in extra], ["9"])

    def test_inject_end_to_end(self):
        # two synthetic "actors" (200 Hz / 330 Hz tones), drop and swap one line each
        import soundfile as sf
        lines, parts, t = [], [], 0.0
        for i in range(12):
            f = 200 if i % 2 else 330
            parts += [np.zeros(SR // 2, np.float32), tone(f, 2.0)]
            lines.append(dict(id=str(i), start=t + 0.5, end=t + 2.5, speaker="A" if i % 2 else "B"))
            t += 2.5
        x = np.concatenate(parts)
        speech = A.energy_vad(x, SR)
        rows = {l["id"]: dict(speech_s=2.0) for l in lines}
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "clean.wav")
            sf.write(p, x, SR)
            truth = I.inject(p, lines, rows, speech, d, n_per=1, faults=("drop", "swap"))
            y, _ = sf.read(os.path.join(d, "faulty.flac"), dtype="float32")
            self.assertEqual({t["fault"] for t in truth}, {"drop", "swap"})
            dropped = next(t for t in truth if t["fault"] == "drop")
            s = int((dropped["start"] + 0.05) * SR)
            self.assertLess(float(np.abs(y[s:s + SR]).max()), 1e-3)
            sw = next(t for t in truth if t["fault"] == "swap")
            seg = y[int((sw["start"] + 0.1) * SR):int((sw["start"] + 1.1) * SR)]
            spec = np.abs(np.fft.rfft(seg))
            peak = np.argmax(spec) * SR / len(seg)
            own = 200 if lines[int(sw["line"])]["speaker"] == "A" else 330
            self.assertNotAlmostEqual(peak, own, delta=20)
            runs = A.missing_runs(speech, A.energy_vad(y, SR), len(y) / SR)
            self.assertTrue(any(r["whole"] and abs(r["start"] - dropped["start"]) < 0.3 for r in runs))


class Markers(unittest.TestCase):
    def test_load_and_compare(self):
        raw = {"markers": [{"t": 110.0, "type": "missing"}, {"time": "1:55", "label": "Akzent"},
                           {"at": 130.2, "kind": "tone jump", "note": "other person"}, {"t": 150, "type": "lipsync"}]}
        mk = M.load_markers(raw, offset=100.0)
        self.assertEqual([m["issue"] for m in mk], ["missing", "accent", "tone", "timing"])
        self.assertAlmostEqual(mk[1]["t"], 15.0)
        flags = [dict(issue="missing", start=9.0, end=9.5), dict(issue="accent", start=14, end=15.5),
                 dict(issue="tone", start=40, end=42), dict(issue="accent", start=60, end=61)]
        r = M.compare(flags, mk, tol=1.5)
        self.assertEqual(r["by_issue"]["missing"]["recall"], 1.0)
        self.assertEqual(r["by_issue"]["accent"]["precision"], 0.5)
        self.assertEqual(r["by_issue"]["tone"]["recall"], 0.0)
        self.assertEqual(r["any"]["tp_marks"], 2)
        self.assertEqual(len(r["missed"]), 2)
        self.assertIn("| accent |", M.table(r))
        # missing-minor never scored; tone and wrong-voice confirm each other in their family row
        r2 = M.compare([dict(issue="missing-minor", start=9, end=10), dict(issue="wrong-voice", start=29, end=31)], mk)
        self.assertEqual(r2["any"]["flags"], 1)
        self.assertEqual(r2["by_issue"]["tone+wrong-voice"]["recall"], 1.0)

    def test_main_files(self):
        with tempfile.TemporaryDirectory() as d:
            with open(os.path.join(d, "flags.json"), "w") as f:
                json.dump({"section_start": 0, "flags": [dict(issue="tone", start=5, end=6)]}, f)
            with open(os.path.join(d, "m.json"), "w") as f:
                json.dump([{"t": 6.8, "type": "voice changes"}], f)
            r = M.main(d, os.path.join(d, "m.json"), os.path.join(d, "cmp"))
            self.assertEqual(r["any"]["recall"], 1.0)
            self.assertTrue(os.path.exists(os.path.join(d, "cmp.md")))


class KeepShim(unittest.TestCase):
    def test_keeps_takes_and_refs_only(self):
        keep = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "dub_bench", "keep")
        with tempfile.TemporaryDirectory() as d:
            for p in ("voice/chunk-00001/takes", "voice/chunk-00001/refs", "separate"):
                os.makedirs(os.path.join(d, p))
            code = ("import shutil,sys;d=sys.argv[1];"
                    "[shutil.rmtree(d+p) for p in ('/voice/chunk-00001/takes','/voice/chunk-00001/refs','/separate')]")
            env = dict(os.environ, PYTHONPATH=keep)
            subprocess.run([sys.executable, "-c", code, d], check=True, env=env)
            self.assertTrue(os.path.isdir(os.path.join(d, "voice/chunk-00001/takes")))
            self.assertTrue(os.path.isdir(os.path.join(d, "voice/chunk-00001/refs")))
            self.assertFalse(os.path.exists(os.path.join(d, "separate")))
            os.makedirs(os.path.join(d, "separate"))
            code2 = "import shutil,sys;shutil.rmtree(sys.argv[1]+'/voice/chunk-00001/takes')"
            subprocess.run([sys.executable, "-c", code2, d], check=True, env=dict(env, DUB_BENCH_KEEP="0"))
            self.assertFalse(os.path.exists(os.path.join(d, "voice/chunk-00001/takes")))


if __name__ == "__main__":
    unittest.main()
