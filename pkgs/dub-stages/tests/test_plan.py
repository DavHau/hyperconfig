"""Unit tests of the stages' decision logic (standard library only)."""
import os
import subprocess
import sys
import tempfile
import unittest

from dub_stages import plan


class Windows(unittest.TestCase):
    def test_cover_and_merge_tail(self):
        w = plan.windows(1210.0, 300)
        self.assertEqual(w[0][0], 0.0)
        self.assertEqual(w[-1][1], 1210.0)
        for (a, b), (c, _) in zip(w, w[1:]):
            self.assertEqual(b, c)
        self.assertEqual(len(w), 4, "a 10 s tail joins the last window")

    def test_short(self):
        self.assertEqual(plan.windows(42.0, 300), [(0.0, 42.0)])


class Segments(unittest.TestCase):
    def test_merge_same_speaker_small_gap(self):
        s = [dict(spk="a", start=0, end=1), dict(spk="a", start=1.2, end=2), dict(spk="b", start=2.1, end=3),
             dict(spk="b", start=3.1, end=3.2)]
        m = plan.merge_segments(s)
        self.assertEqual([(x["spk"], x["start"], x["end"]) for x in m], [("a", 0, 2), ("b", 2.1, 3.2)])

    def test_drop_tiny_and_cut_long(self):
        s = [dict(spk="a", start=0, end=0.1), dict(spk="a", start=5, end=65)]
        m = plan.merge_segments(s, max_len=25)
        self.assertEqual(len(m), 3)
        self.assertAlmostEqual(m[0]["start"], 5)
        self.assertAlmostEqual(m[-1]["end"], 65)

    def test_split_words(self):
        w = [dict(w="a", s=0, e=0.3), dict(w="b", s=0.4, e=0.6), dict(w="c", s=1.5, e=1.8)]
        self.assertEqual([[x["w"] for x in g] for g in plan.split_words(w)], [["a", "b"], ["c"]])
        self.assertEqual(plan.split_words([]), [])


class Refs(unittest.TestCase):
    def test_extend_with_same_speaker_nearest(self):
        L = [dict(id=i, speaker=s, start=st, end=en) for i, (s, st, en) in
             enumerate([("A", 0, 1), ("B", 2, 6), ("A", 10, 11), ("A", 12, 13.5), ("A", 40, 50)])]
        r = plan.ref_lines(L[2], L)
        self.assertEqual([x["id"] for x in r], [0, 2, 3], "nearest A lines until >= 3 s, never B, time order")

    def test_long_line_alone(self):
        L = [dict(id=0, speaker="A", start=0, end=4), dict(id=1, speaker="A", start=5, end=6)]
        self.assertEqual([x["id"] for x in plan.ref_lines(L[0], L)], [0])

    def test_cap(self):
        L = [dict(id=0, speaker="A", start=0, end=1), dict(id=1, speaker="A", start=2, end=12)]
        self.assertEqual([x["id"] for x in plan.ref_lines(L[0], L)], [0], "never beyond 10 s")


class Budget(unittest.TestCase):
    def test_rates(self):
        self.assertEqual(plan.budget(2.0, "th"), 9)
        self.assertEqual(plan.budget(2.0, "de"), 10)
        self.assertEqual(plan.budget(0.05, "th"), 1)

    def test_syllables(self):
        self.assertEqual(plan.syllables("Guten Morgen", "de"), 4)
        self.assertEqual(plan.syllables("", "th", lambda t: list(t)), 0)
        self.assertEqual(plan.syllables("ab, c!", "th", lambda t: list(t)), 3, "Thai counter sees no punctuation")

    def test_off_budget(self):
        self.assertTrue(plan.off_budget(20, 10))
        self.assertFalse(plan.off_budget(12, 10))
        self.assertFalse(plan.off_budget(6, 4), "small absolute misses are fine")
        self.assertFalse(plan.off_budget(0, 10))

    def test_batches(self):
        self.assertEqual([len(b) for b in plan.batches(list(range(250)), 120)], [120, 120, 10])


class Selection(unittest.TestCase):
    def test_error_rate(self):
        self.assertEqual(plan.error_rate("สวัสดี ครับ", "สวัสดีครับ", "th"), 0)
        self.assertAlmostEqual(plan.error_rate("das ist gut", "das ist nicht gut", "de"), 1 / 3)
        self.assertEqual(plan.error_rate("Hallo!", "hallo", "de"), 0)

    def test_tempo_clamped(self):
        self.assertEqual(plan.tempo(3.0, 1.0), 1.25)
        self.assertEqual(plan.tempo(0.5, 1.0), 0.8)
        self.assertAlmostEqual(plan.tempo(1.1, 1.0), 1.1)

    def test_intelligible_beats_similar(self):
        takes = [dict(cer=0.4, sim=0.6, raw_s=1.0), dict(cer=0.05, sim=0.3, raw_s=1.0)]
        self.assertIs(plan.pick(takes, 1.0), takes[1])

    def test_fit_beats_similarity_within_bucket(self):
        takes = [dict(cer=0.02, sim=0.5, raw_s=2.0), dict(cer=0.1, sim=0.3, raw_s=1.1)]
        self.assertIs(plan.pick(takes, 1.0), takes[1])

    def test_similarity_last(self):
        takes = [dict(cer=0.02, sim=0.3, raw_s=1.0), dict(cer=0.1, sim=0.4, raw_s=1.2)]
        self.assertIs(plan.pick(takes, 1.0), takes[1])

    def test_unscored_ignored(self):
        self.assertIsNone(plan.pick([dict(cer=None, sim=None, raw_s=0)], 1.0))

    def test_shrink_request(self):
        line = dict(id="7", start=10.0, end=11.0, source="Go away")
        self.assertIsNone(plan.shrink_request(line, dict(raw_s=1.2, text="x"), 1))
        q = plan.shrink_request(line, dict(raw_s=2.3, text="ไปให้พ้น"), 1)
        self.assertEqual(q["must_shrink_to_pct"], 50)
        self.assertEqual(q["id"], "7")
        self.assertEqual(plan.shrink_request(line, dict(raw_s=20, text="x"), 1)["must_shrink_to_pct"], 30)
        self.assertIsNone(plan.shrink_request(line, None, 1))


class LlmIds(unittest.TestCase):
    def test_id_texts(self):
        from dub_stages import llm
        res = [{"id": 1, "text": " a "}, {"id": "2", "text": "b"}, {"id": "x", "text": "c"}, {"id": None},
               {"id": 9, "text": "outside"}, {"id": 3, "text": ""}, "junk"]
        self.assertEqual(llm.id_texts(res, {1, 2, 3}), {1: "a", 2: "b"})
        self.assertEqual(llm.id_texts({"not": "a list"}, {1}), {})

    def test_foreign_script(self):
        self.assertEqual(plan.foreign_letters("丢你!", "de"), "丢你")
        self.assertEqual(plan.foreign_letters("Schöne Grüße, Straße! 42 €", "de"), "")
        self.assertEqual(plan.foreign_letters("ผมไม่รู้ OK", "th"), "")
        self.assertEqual(plan.foreign_letters("Привет", "th"), "Привет")
        self.assertEqual(plan.foreign_letters("anything", "xx"), "")
        self.assertEqual(plan.strip_foreign("丢你!", "de"), "")
        self.assertEqual(plan.strip_foreign("Verdammt, 丢你!", "de"), "Verdammt!")
        self.assertEqual(plan.strip_foreign("Gut.", "de"), "Gut.")
        self.assertEqual(plan.foreign_letters("José, Zoë, Ångström, Façade, 5 µg, geht'sʼ", "de"), "")
        self.assertEqual(plan.foreign_letters("人々 ｶﾀｶﾅ ＡＢＣ", "ja"), "")
        self.assertEqual(plan.foreign_letters("1º y 2ª", "es"), "")

    def test_translate_retries_foreign_then_strips(self):
        from dub_stages import llm
        calls = []

        def fake(messages, kind="["):
            calls.append(messages)
            if len(calls) == 1:
                return [{"id": 0, "text": "Gib uns was."}, {"id": 1, "text": "丢你!"}, {"id": 2, "text": "Mist, 丢!"}]
            return [{"id": 1, "text": "Verpiss dich!"}, {"id": 2, "text": "Mist, 丢!"}]
        old = llm.ask_json
        llm.ask_json = fake
        try:
            items = [dict(id=i, en="x", dur=1.0, budget=n) for i, n in ((0, 4), (1, 4), (2, 2))]
            tr = llm.translate_batch("sys", items, [], "de", lambda t: plan.syllables(t, "de"))
        finally:
            llm.ask_json = old
        self.assertEqual(len(calls), 2)
        self.assertIn("problem", calls[1][-1]["content"])
        self.assertEqual(tr, {0: "Gib uns was.", 1: "Verpiss dich!", 2: "Mist!"})


class Cast(unittest.TestCase):
    def test_cluster_choice_prefers_more_within_tolerance(self):
        self.assertEqual(plan.cluster_choice({2: 0.30, 3: 0.29, 4: 0.20}), 3)
        self.assertEqual(plan.cluster_choice({2: 0.40, 3: 0.20}), 2)
        self.assertEqual(plan.cluster_choice({}), 1)

    def test_short_lines(self):
        L = [dict(diar="w0:0", cluster=1, start=0), dict(diar="w0:0", cluster=1, start=2),
             dict(diar="w0:0", cluster=None, start=3), dict(diar="w9:1", cluster=None, start=1.9)]
        plan.short_line_clusters(L)
        self.assertEqual([l["cluster"] for l in L], [1, 1, 1, 1])

    def test_apply_cast_merges(self):
        L = [dict(cluster=0), dict(cluster=3), dict(cluster=2)]
        plan.apply_cast(L, {"0": "Natalie", "3": "Natalie"}, {"Natalie": {"gender": "female"}})
        self.assertEqual([l["speaker"] for l in L], ["Natalie", "Natalie", "Speaker 2"])
        self.assertEqual(L[0]["gender"], "female")
        self.assertEqual(L[2]["gender"], "unknown")

    def test_extract_json(self):
        self.assertEqual(plan.extract_json('Here:\n```json\n[{"id": 1}]\n```'), [{"id": 1}])
        self.assertEqual(plan.extract_json('x {"a": [1]} y', "{"), {"a": [1]})
        with self.assertRaises(ValueError):
            plan.extract_json("no json")


class Consistency(unittest.TestCase):
    """Recipe A: anchors, accent-aware picking, one model per character,
    retries, loudness floor."""

    def cand(self, key, dur, rms, floor, central=1.0, start=None):
        return dict(key=key, dur=dur, rms_db=rms, floor_db=floor, central=central, start=start or key, end=(start or key) + dur,
                    text=str(key))

    def test_anchor_prefers_clean_neutral_long(self):
        cs = [self.cand(0, 4.0, -20, -60), self.cand(1, 4.0, -8, -60),  # 1 shouted
              self.cand(2, 4.0, -21, -25),                              # 2 music under it
              self.cand(3, 4.0, -22, -62), self.cand(4, 0.6, -20, -60),  # 4 too short
              self.cand(5, 4.0, -20, -61, central=0.1)]                  # 5 likely another speaker
        keys = [c["key"] for c in plan.anchor_pick(cs)]
        self.assertEqual(keys[:2], [0, 3])
        self.assertNotIn(4, keys)
        self.assertLessEqual(plan.anchor_total(plan.anchor_pick(cs)), plan.ANCHOR_MAX_S)
        self.assertGreaterEqual(plan.anchor_total(plan.anchor_pick(cs)), plan.ANCHOR_TARGET_S)

    def test_anchor_never_cuts_long_lines(self):
        self.assertEqual(plan.anchor_pick([self.cand(0, 14.0, -20, -60), self.cand(1, 20.0, -20, -60)]), [])

    def test_anchor_short_speaker_still_gets_one(self):
        cs = [self.cand(0, 0.8, -20, -60), self.cand(1, 1.0, -20, -60)]
        self.assertEqual(len(plan.anchor_pick(cs)), 2)
        self.assertEqual(plan.anchor_pick([]), [])

    def test_accent_loses_within_bucket(self):
        takes = [dict(cer=0.0, sim=0.6, raw_s=1.0, p_src=0.9), dict(cer=0.05, sim=0.4, raw_s=1.0, p_src=0.1)]
        self.assertIs(plan.pick(takes, 1.0), takes[0], "recipe H ignores accent")
        self.assertIs(plan.pick(takes, 1.0, accent=True), takes[1])

    def test_accent_never_beats_intelligibility(self):
        takes = [dict(cer=0.0, sim=0.6, raw_s=1.0, p_src=0.9), dict(cer=0.5, sim=0.4, raw_s=1.0, p_src=0.0)]
        self.assertIs(plan.pick(takes, 1.0, accent=True), takes[0])

    def test_character_model(self):
        takes = [dict(cer=0.0, sim=0.6, raw_s=1.0, model="omni"), dict(cer=0.0, sim=0.4, raw_s=1.0, model="vox")]
        self.assertIs(plan.pick(takes, 1.0, model="vox"), takes[1])
        bad_vox = [takes[0], dict(cer=0.6, sim=0.4, raw_s=1.0, model="vox")]
        self.assertIs(plan.pick(bad_vox, 1.0, model="vox"), bad_vox[0], "an unintelligible line falls back")

    def test_model_choice(self):
        good = dict(cer=0.0, sim=0.5, p_src=0.1)
        accented = dict(cer=0.0, sim=0.55, p_src=0.9)
        self.assertEqual(plan.model_choice({"omni": [plan.line_score(accented)] * 5,
                                            "vox": [plan.line_score(good)] * 5}), "vox")
        self.assertIsNone(plan.model_choice({"omni": [0.0] * 2, "vox": [1.0] * 2}), "too few lines")
        self.assertEqual(plan.line_score(None), 3.0)

    def test_retry(self):
        self.assertTrue(plan.needs_retry(None))
        self.assertTrue(plan.needs_retry(dict(cer=0.6)))
        self.assertFalse(plan.needs_retry(dict(cer=0.1)))

    def test_gain_floor(self):
        self.assertAlmostEqual(plan.gain_target(0.1, 0.1), 0.1)
        self.assertAlmostEqual(plan.gain_target(0.001, 0.1, 10.0), 0.1 * 10 ** -0.5)

    def test_min_duration(self):
        self.assertGreater(plan.min_duration(plan.syllables("Hallo, du.", "de")), 0.5)
        self.assertLess(plan.min_duration(1), 0.4)


class Recipes(unittest.TestCase):
    def test_default_and_overrides(self):
        from dub_stages import stage
        old = dict(os.environ)
        try:
            for k in list(os.environ):
                if k.startswith("DUB_VOICE_"):
                    del os.environ[k]
            self.assertEqual(stage.recipe("de")["name"], "S", "German: Confucius4 with the accent shift")
            self.assertEqual(stage.recipe("de")["models"], "conf")
            self.assertEqual(stage.recipe("th")["name"], "A", "other languages keep A until measured")
            self.assertEqual(stage.recipe()["ref"], "anchor2")
            os.environ["DUB_VOICE_RECIPE"] = "A"
            self.assertEqual(stage.recipe("de")["name"], "A", "A stays selectable")
            os.environ["DUB_VOICE_RECIPE"] = "nonsense"
            self.assertEqual(stage.recipe("de")["name"], "S")
            os.environ["DUB_VOICE_RECIPE"] = "N"
            self.assertEqual(stage.recipe("de")["shift"], 0.0, "N stays selectable, without the shift")
            self.assertEqual(stage.recipe("sv")["name"], "A", "Confucius4 has no Swedish: the language default")
            os.environ["DUB_VOICE_RECIPE"] = "H"
            self.assertEqual(stage.recipe()["ref"], "line")
            os.environ["DUB_VOICE_ACCENT"] = "1"
            r = stage.recipe()
            self.assertEqual(r["accent"], 1)
            self.assertEqual(r["name"], "H+accent=1")
        finally:
            os.environ.clear()
            os.environ.update(old)

    def test_job_pin(self):
        from dub_stages import stage
        with tempfile.TemporaryDirectory() as c:
            os.makedirs(os.path.join(c, "voice", "chunk-00000"))
            open(os.path.join(c, "voice", "chunk-00000", "voice.flac"), "w").close()
            self.assertEqual(stage.job_recipe(c, "th")["name"], "H", "a job voiced before recipes keeps H")
            os.environ.pop("DUB_VOICE_RECIPE", None)
            self.assertEqual(stage.job_recipe(c, "th")["name"], "H", "pinned")
        with tempfile.TemporaryDirectory() as c:
            old = os.environ.pop("DUB_VOICE_RECIPE", None)
            try:
                self.assertEqual(stage.job_recipe(c, "de")["name"], "S", "a new German job takes the default")
                self.assertEqual(stage.job_recipe(c, "de")["name"], "S", "pinned")
            finally:
                if old is not None:
                    os.environ["DUB_VOICE_RECIPE"] = old


class StageYield(unittest.TestCase):
    """The stage program: SIGTERM while a GPU step runs -> exit 75 (the
    worker hands the task back unspent); a failing step -> other exit."""

    def run_stage(self, step_code, term_after=None, cache=None):
        with tempfile.TemporaryDirectory() as d:
            fake = os.path.join(d, "fakepy")
            with open(fake, "w") as f:
                f.write("#!/bin/sh\n" + step_code + "\n")
            os.chmod(fake, 0o755)
            task = os.path.join(d, "task")
            os.makedirs(task)
            with open(os.path.join(task, "task.json"), "w") as f:
                f.write('{"id": 1, "kind": "separate", "job": 3, "chunk": null, "lang": "th"}')
            env = dict(os.environ, DUB_FRONT_PY=fake, DUB_TTS_PY=fake, XDG_CACHE_HOME=cache or os.path.join(d, "c"),
                       PYTHONPATH=os.pathsep.join(sys.path))
            p = subprocess.Popen([sys.executable, "-m", "dub_stages.stage", "separate", task], env=env,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            out = []
            if term_after:
                for line in p.stdout:
                    out.append(line)
                    if term_after in line:
                        p.terminate()
                        break
            o, e = p.communicate(timeout=60)
            return p.returncode, "".join(out) + o, e

    def test_sigterm_yields(self):
        rc, out, err = self.run_stage('echo "progress 0.5 halfway"; exec sleep 30', term_after="progress")
        self.assertEqual(rc, 75, err)

    def test_child_oom_yields_then_fails(self):
        with tempfile.TemporaryDirectory() as c:
            rcs = [self.run_stage("exit 75", cache=c)[0] for _ in range(3)]
        self.assertEqual(rcs[:2], [75, 75], "out of memory: give the task back")
        self.assertNotIn(rcs[2], (0, 75), "the third OOM in a row spends an attempt")

    def test_child_crash_fails(self):
        rc, _, err = self.run_stage("kill -SEGV $$")
        self.assertNotIn(rc, (0, 75), err)

    def test_failure(self):
        rc, out, err = self.run_stage('echo "progress 0.2 x"; exit 3')
        self.assertNotIn(rc, (0, 75))
        self.assertIn("progress 0.2000", out, "child progress forwarded and rescaled")


if __name__ == "__main__":
    unittest.main()
