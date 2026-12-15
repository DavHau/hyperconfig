"""Unit tests of the accent judge's model-free parts (CTC alignment and
likelihood, the substitution features on hand-made posteriors, the
logistic model and its stacking) and of the wrong-language checks. numpy
only: no espeak, no model."""
import json
import math
import os
import tempfile
import unittest

import numpy as np

from dub_bench import accent as AC
from dub_bench import accent_train as AT
from dub_bench import langcheck as LC

VOCAB = {"<pad>": 0, "<s>": 1, "</s>": 2, "<unk>": 3, "a": 4, "r": 5, "ɹ": 6, "ç": 7, "ʃ": 8, "ɪ": 9, "x": 10,
         "k": 11, "eː": 12, "eɪ": 13, "ɐ": 14, "ɚ": 15, "t": 16, "æ": 17}


def post(frames, C=len(VOCAB), hi=0.9):
    """Log posteriors: each frame's token gets `hi`, the rest share 1-hi."""
    P = np.full((len(frames), C), (1 - hi) / (C - 1))
    for t, k in enumerate(frames):
        P[t, k] = hi
    return np.log(P)


def seq(*phones):
    out = []
    for p in phones:
        en, cls = AC.SUBST.get(p, (None, None))
        out.append(dict(word=0, de=p, en=en if en in VOCAB else None, cls=cls if en in VOCAB else None))
    return out


class Ctc(unittest.TestCase):
    def test_against_brute_force(self):
        """forward = log-sum over every frame path that collapses to ids; Viterbi = the best one."""
        import itertools
        rng = np.random.RandomState(0)
        for _ in range(25):
            T, C = rng.randint(2, 6), 4
            ids = [int(x) for x in rng.randint(1, C, rng.randint(1, 4))]
            lp = np.log(rng.dirichlet(np.ones(C), T))
            tot, best = -math.inf, -math.inf
            for path in itertools.product(range(C), repeat=T):
                col = [k for t, k in enumerate(path) if k != 0 and (t == 0 or k != path[t - 1])]
                if col == ids:
                    s = float(sum(lp[t, k] for t, k in enumerate(path)))
                    tot, best = np.logaddexp(tot, s), max(best, s)
            f = AC.ctc_logprob(lp, ids)
            if math.isinf(tot):
                self.assertTrue(math.isinf(f))
                self.assertEqual(AC.ctc_align(lp, ids), [None] * len(ids))
            else:
                self.assertAlmostEqual(f, tot, places=9)
                segs = AC.ctc_align(lp, ids)
                self.assertTrue(all(sg is not None for sg in segs))

    def test_align_finds_segments(self):
        # blank, r r, blank, ɪ, ç ç ç, blank
        lp = post([0, 5, 5, 0, 9, 7, 7, 7, 0])
        segs = AC.ctc_align(lp, [5, 9, 7])
        self.assertEqual(segs, [(1, 2), (4, 4), (5, 7)])

    def test_logprob_prefers_the_spoken_sequence(self):
        lp = post([0, 5, 5, 0, 9, 7, 7, 0])
        self.assertGreater(AC.ctc_logprob(lp, [5, 9, 7]), AC.ctc_logprob(lp, [6, 9, 8]) + 5)
        # repeated tokens need a blank between them
        lp2 = post([4, 0, 4])
        self.assertGreater(AC.ctc_logprob(lp2, [4, 4]), -1.0)
        self.assertTrue(math.isinf(AC.ctc_logprob(post([4]), [4, 4])))

    def test_edit_distance(self):
        self.assertEqual(AC.edit_distance([1, 2, 3], [1, 3]), 1)
        self.assertEqual(AC.edit_distance([], [1, 2]), 2)


class Substitution(unittest.TestCase):
    def test_native_vs_english_reading(self):
        # "r ɪ ç t": native says r ɪ ç t, an English reader ɹ ɪ ʃ t
        s = seq("r", "ɪ", "ç", "t")
        nat, ph_n = AC.features_from_posteriors(post([0, 5, 5, 0, 9, 9, 7, 7, 0, 16, 0]), VOCAB, s)
        eng, ph_e = AC.features_from_posteriors(post([0, 6, 6, 0, 9, 9, 8, 8, 0, 16, 0]), VOCAB, s)
        self.assertEqual(nat["sub_win"], 0.0)
        self.assertEqual(eng["sub_win"], 1.0)
        self.assertGreater(eng["llr_seq"], nat["llr_seq"])
        self.assertGreater(eng["en_mass"], nat["en_mass"])
        self.assertEqual(ph_n, [])
        self.assertEqual(sorted(p["cls"] for p in ph_e), ["ich", "r"])
        self.assertLess(eng["gop"], nat["gop"])

    def test_too_short_is_none(self):
        f, ph = AC.features_from_posteriors(post([5, 9]), VOCAB, seq("r", "ɪ", "ç", "t"))
        self.assertIsNone(f)

    def test_source_words_are_no_evidence(self):
        self.assertEqual(AC.source_words("Harrison? No, the freakshow.", "Harrison? Nee, die Freakshow."),
                         {"harrison", "freakshow"})
        # German function words that happen to be English words too are kept as evidence
        self.assertEqual(AC.source_words("What was it?", "Was war es?"), set())
        # a dialogue dash or a curly apostrophe does not hide the shared name
        self.assertEqual(AC.source_words("Harrison is rich.", "-Harrison ist reich."), {"harrison"})
        self.assertEqual(AC.source_words("Harrison's rich.", "Harrison’s reich."), {"harrison's"})
        # a line made only of shared names gives no evidence at all
        s = [dict(p, skip=True, en=None, cls=None) for p in seq("r", "ɪ", "ç", "t")]
        f, ph = AC.features_from_posteriors(post([0, 6, 6, 0, 9, 9, 8, 8, 0, 16, 0]), VOCAB, s)
        self.assertIsNone(f)
        # a skipped name inside a German line: only the German word counts
        s = seq("r", "ɪ", "ç", "t") + [dict(p, skip=True, en=None, cls=None) for p in seq("a", "ɪ")]
        f, ph = AC.features_from_posteriors(post([0, 5, 5, 0, 9, 9, 7, 7, 0, 16, 0, 17, 17, 0, 9, 0]), VOCAB, s)
        self.assertEqual(f["sub_win"], 0.0)
        self.assertEqual(f["n_subst"], 2)


class Model(unittest.TestCase):
    def test_logistic_separates(self):
        rng = np.random.RandomState(0)
        X = np.concatenate([rng.normal(0, 1, (60, 3)), rng.normal(2, 1, (60, 3))])
        y = np.array([0] * 60 + [1] * 60)
        M = AC.fit_logistic(X, y, ["a", "b", "c"])
        z = AT.logits(M, X)
        from dub_bench.analysis import auc
        self.assertGreater(auc(list(z[y == 0]), list(z[y == 1])), 0.9)

    def test_predict_stacks_and_falls_back(self):
        M = dict(layer=8, threshold=0.6,
                 emb=dict(mean=[0.0, 0.0], std=[1.0, 1.0], coef=[2.0, 0.0], bias=0.0),
                 gop=dict(features=["sub_win"], mean=[0.0], std=[1.0], coef=[1.0], bias=0.0),
                 stack=dict(coef=[1.0, 1.0], bias=0.0))
        s, parts = AC.predict({"sub_win": 1.0}, M, np.array([1.0, 5.0]))
        self.assertAlmostEqual(s, 1 / (1 + math.exp(-3.0)), places=6)
        self.assertEqual(set(parts), {"emb", "gop"})
        s2, parts2 = AC.predict(None, M, np.array([1.0, 0.0]))
        self.assertAlmostEqual(s2, 1 / (1 + math.exp(-2.0)), places=6)
        self.assertEqual(AC.predict(None, None, None), (None, {}))
        # a non-finite feature is no verdict (never severity 1.0)
        self.assertEqual(AC.predict({"sub_win": float("nan")}, dict(M, emb=None, stack=None), None)[0], None)
        self.assertEqual(AC.predict({"sub_win": float("-inf")}, dict(M, emb=None, stack=None), None)[0], None)

    def test_infeasible_english_string_is_finite(self):
        # "ʃ t" English-ised by st-rule -> "s t"; with ç>ʃ next to ʃ: equal neighbours the frames can't hold
        s = seq("ç", "ʃ")
        f, _ = AC.features_from_posteriors(post([0, 7, 0, 8, 0, 9, 0]), VOCAB, s)
        self.assertTrue(math.isfinite(f["llr_seq"]))

    def test_shipped_model_loads(self):
        M = AC.load_model_json()
        if M is None:
            self.skipTest("no accent_model.json shipped")
        self.assertIn(M["layer"], AT.LAYERS)
        self.assertIsNone(M["emb"])
        self.assertEqual(M["gop"]["features"], list(AC.FEATURES))
        self.assertEqual(len(M["gop"]["coef"]), len(AC.FEATURES))
        self.assertTrue(0 < M["threshold"] < 1)

    def test_train_end_to_end_on_synthetic_rows(self):
        rng = np.random.RandomState(1)
        with tempfile.TemporaryDirectory() as td:
            p = os.path.join(td, "feats.jsonl")
            os.makedirs(p + ".emb")
            with open(p, "w") as f:
                for i in range(80):
                    y = i % 2
                    cid = f"c{i}"
                    feats = {k: float(rng.normal(y * 0.8, 1)) for k in AC.FEATURES}
                    feats["n_phones"] = 20
                    np.save(AT.emb_path(p + ".emb", cid),
                            rng.normal(y * 0.7, 1, (len(AT.LAYERS), 16)).astype(np.float16))
                    f.write(json.dumps(dict(id=cid, label=y, group=f"s{i // 4}", dur=3.0, features=feats)) + "\n")
            ev, model = AT.train(AT.load_rows(p))
            self.assertEqual(ev["clips"], 80)
            self.assertGreater(ev["judges"]["combined (embedding + pronunciation)"]["auc"], 0.7)
            self.assertIsNone(model["emb"])          # shipped: pronunciation only
            self.assertEqual(model["gop"]["features"], list(AC.FEATURES))
            _, m2 = AT.train(AT.load_rows(p), use_emb=True)
            self.assertEqual(len(m2["emb"]["coef"]), 16)


class LangCheck(unittest.TestCase):
    def test_marker_alias(self):
        from dub_bench import markers as MK
        self.assertEqual(MK.issue_of("translation"), "wrong-language")
        self.assertEqual(MK.issue_of("untranslated English"), "wrong-language")
        self.assertEqual(MK.issue_of("English accent"), "accent")
        self.assertNotEqual(MK.issue_of("transcription wrong"), "wrong-language")
        self.assertEqual(MK.issue_of("mistranslated"), "wrong-language")

    def test_script(self):
        self.assertEqual(LC.text_issues("丢!"), ["script"])
        self.assertEqual(LC.text_issues("Привет, Mickey"), ["script"])
        self.assertEqual(LC.text_issues("Über die Brücke, Straße!"), [])

    def test_english_left_untranslated(self):
        self.assertIn("english", LC.text_issues("I don't even know Carmine Falcone."))
        self.assertIn("english", LC.text_issues("I know.", source="I know."))
        self.assertEqual(LC.text_issues("Oh, Garibaldi.", source="Oh, Garibaldi."), [])
        self.assertEqual(LC.text_issues("Ich kenne Falcone gar nicht."), [])
        self.assertEqual(LC.text_issues("Okay, jetzt reicht's aber, Montoya."), [])
        self.assertEqual(LC.text_issues("..."), ["empty"])

    def test_take(self):
        self.assertEqual(LC.take_issues("Ich bin unschuldig.", "Ich bin unschuldig.", 0.0), [])
        self.assertEqual(LC.take_issues("Ich bin unschuldig.", "I'm innocent", 0.9), ["cer"])
        self.assertEqual(LC.take_issues("Ja", "nein", 1.0), [])  # too short to judge
        self.assertEqual(LC.take_issues("Gut.", "Gut.", 0.0, lid={"de": 0.2, "en": 0.7}), ["lang:en"])


@unittest.skipUnless(os.environ.get("DUB_BENCH_ESPEAK") or __import__("shutil").which("espeak-ng"), "no espeak-ng")
class Phonemize(unittest.TestCase):
    """The phonemiser on real espeak-ng (checkPhase has it)."""

    def test_dashes_numbers_loans(self):
        # subtitle dashes are not options; one entry per text word even when espeak expands a number
        w = AC.phonemize("-Nein! - Ja, 1990 cool.")
        self.assertEqual([x[0] for x in w], [0, 1, 2, 3])
        self.assertEqual(AC.text_words("-Nein! - Ja, 1990 cool."), ["Nein", "Ja", "1990", "cool"])
        self.assertTrue(w[3][2])                       # "cool" read as English: foreign
        self.assertFalse(w[0][2])
        self.assertNotIn("(", "".join(w[3][1]))       # language switch markers are no phones
        self.assertEqual(AC.phonemize(""), [])
        self.assertEqual(AC.phonemize("-f s txt")[0][0], 0)   # never read as espeak options
        # numbers stay whole: "dreitausend", "drei Komma fünf", "zwanzig Prozent"
        self.assertEqual(AC.text_words("Das kostet 3.000 Dollar, 3,5 Kilo, 20% mehr, um 12:30."),
                         ["Das", "kostet", "3.000", "Dollar", "3,5", "Kilo", "20%", "mehr", "um", "12:30"])
        self.assertEqual(len(AC.phonemize("Das kostet 3.000 Dollar, 3,5 Kilo, 20% mehr, um 12:30.")), 10)
        self.assertEqual(AC.text_words("die 50er-Jahre, 20 % mehr"), ["die", "50er-Jahre", "20%", "mehr"])
        self.assertEqual(len(AC.phonemize("die 50er-Jahre, 20 % mehr")), 4)
        # NFD umlauts are one word
        import unicodedata
        self.assertEqual(AC.text_words(unicodedata.normalize("NFD", "Müller")), ["Müller"])

    def test_line_count_guard(self):
        import tempfile
        with tempfile.TemporaryDirectory() as td:
            fake = os.path.join(td, "espeak")
            with open(fake, "w") as f:
                f.write("#!" + (__import__("shutil").which("sh") or "/bin/sh") + "\necho a_b\n")      # one line, whatever the input
            os.chmod(fake, 0o755)
            old = os.environ.get("DUB_BENCH_ESPEAK")
            os.environ["DUB_BENCH_ESPEAK"] = fake
            try:
                with self.assertRaises(ValueError):
                    AC.phonemize("zwei Wörter")
                self.assertEqual(len(AC.phonemize("eins")), 1)
            finally:
                if old is None:
                    del os.environ["DUB_BENCH_ESPEAK"]
                else:
                    os.environ["DUB_BENCH_ESPEAK"] = old

    def test_canonical_skips(self):
        vocab = {p: i for i, p in enumerate(["<pad>", "<s>", "</s>", "<unk>"] + list("abdefghijklmnoprstuvwxyzçʃɾʁɐɪʊɛɔəœøy") +
                                             ["aɪ", "aʊ", "ɔø", "eː", "oː", "iː", "uː", "yː", "øː", "ɑː", "ɹ", "ɚ", "æ", "ɫ", "eɪ", "oʊ", "ɜ", "ɜː", "ts"])}
        seq, _ = AC.canonical("Harrison ist reich", vocab, keep_words={"harrison"})
        self.assertTrue(all(p["skip"] for p in seq if p["word"] == 0))
        self.assertTrue(any(p["en"] for p in seq if p["word"] == 2))   # "reich": r and ç are evidence
        seq, _ = AC.canonical("丢你！", vocab)
        self.assertTrue(all(p["de"] in vocab for p in seq))


if __name__ == "__main__":
    unittest.main()
