"""Accent judge for German speech: does this German line sound native, or
like an English speaker reading German? Language ID cannot tell (German
words with English phonetics are still German to it); this judge scores
pronunciation, as computer-assisted pronunciation training does.

How: a multilingual IPA phoneme recogniser (wav2vec2 XLSR-53 fine-tuned on
Common Voice with espeak phonemes, facebook/wav2vec2-xlsr-53-espeak-cv-ft)
gives per-frame phoneme posteriors. The known German text is phonemised
with espeak-ng (de) and force-aligned (CTC Viterbi). Each German phone that
an English speaker typically replaces (r -> ɹ, ç -> ʃ, x -> k, umlauts ->
English vowels, long eː/oː -> eɪ/oʊ, a -> æ, l -> ɫ, initial ʃt/ʃp -> st/sp,
the -er schwa -> ɚ) is compared in its own aligned segment with its English
substitute: the share of those phones where the English one wins and their
mean log-likelihood ratio are the core accent evidence. Around them:
goodness of pronunciation (GOP, aligned phone vs the best phone per
segment), the whole-line CTC likelihood of the German vs the English-ised
phone sequence, and the posterior mass on English-only vs German-only
phones (text-free). A logistic model over these features (accent_model.json
next to this file, trained by `dub-bench accent-train` on Common Voice
German speakers who mark their accent as American/British/Canadian German
against native speakers) maps them to P(English-accented) = `severity`.

Pipeline API (one model in memory, fp32; measured on vit's RTX 5080: 1.3 GB
peak, 0.04 s per line, 5 s to load):
    from dub_bench.accent import AccentJudge
    j = AccentJudge()                                   # cuda if available
    r = j.score(wav16k_float32_mono, "Ich kenne Falcone gar nicht.",
                source="I don't even know Carmine Falcone.")   # source optional
    r["severity"]   # 0..1, P(English-accented); r["accented"] = severity >= threshold
    r["phones"]     # the English-sounding phones: [{text, de, en, cls, llr, t}]
`score_file(path, text)` reads and resamples any audio file. Needs espeak-ng
(PATH or $DUB_BENCH_ESPEAK). The pooled hidden state (`layers=`, `emb` in
the model) is supported for experiments but not shipped: it separates the
human corpora best and scores a native studio dub as accented (it hears
the recording, not the accent).
"""
import json
import math
import os
import re
import shutil
import subprocess

import numpy as np

SR = 16000
PIN = ("facebook/wav2vec2-xlsr-53-espeak-cv-ft", "2c733782da5604684829819a5eb744c193fe9398")
MODEL_JSON = os.path.join(os.path.dirname(os.path.abspath(__file__)), "accent_model.json")
FRAME_S = 0.02

# German phone (espeak-ng de, as the recogniser's vocabulary writes it) -> what an English speaker
# says instead, with a class name for the report
SUBST = {
    "r": ("ɹ", "r"), "ɾ": ("ɹ", "r"), "ʁ": ("ɹ", "r"), "ɐ": ("ɚ", "er"), "ɜ": ("ɚ", "er"),
    "ç": ("ʃ", "ich"), "x": ("k", "ach"),
    "y": ("uː", "umlaut"), "yː": ("uː", "umlaut"), "ʏ": ("ʊ", "umlaut"), "øː": ("ɜː", "umlaut"),
    "œ": ("ɜː", "umlaut"), "ɔø": ("ɔɪ", "umlaut"),
    "eː": ("eɪ", "long-vowel"), "oː": ("oʊ", "long-vowel"),
    "a": ("æ", "a"), "l": ("ɫ", "l"),
}
# phones a German speaker does not use and an English one does (text-free evidence)
EN_ONLY = ("ɹ", "ɚ", "æ", "ɫ", "w", "θ", "ð", "ʌ", "oʊ", "eɪ", "ɑːɹ", "ɔːɹ", "ɪɹ", "ɛɹ", "ʊɹ", "aɪɚ", "aɪə", "ɝ", "əʊ")
DE_ONLY = ("ç", "x", "ʁ", "y", "yː", "ʏ", "øː", "œ", "ɔø", "pf", "ɐ", "r", "ɾ")
CLASSES = ("r", "er", "ich", "ach", "umlaut", "long-vowel", "a", "l", "st")
FEATURES = ("sub_win", "sub_llr", "llr_seq", "gop", "gop_low", "en_mass", "de_mass", "per") + tuple(
    f"win_{c}" for c in ("r", "er", "ich", "umlaut", "long-vowel", "a", "l"))

_STRESS = re.compile("[ˈˌ\u200d-]")


def espeak_bin():
    return os.environ.get("DUB_BENCH_ESPEAK") or shutil.which("espeak-ng") or "espeak-ng"


_SWITCH = re.compile(r"\([a-z]{2,3}\)")


def text_words(text):
    """The words of a line as the judge counts them: NFC, numbers whole
    ("3.000", "3,5", "12:30", "20%": espeak reads each as one word),
    punctuation dropped, dashes of subtitle dialogue and quotes stripped."""
    import unicodedata
    t = unicodedata.normalize("NFC", text or "").replace("’", "'")
    t = re.sub(r"(\d) %", r"\1%", t)
    # a number keeps its unit/suffix ("20%", "50er-Jahre", "2er"), espeak reads such a token as one word
    toks = re.findall(r"\d+(?:[.,:]\d+)*(?:%|[^\W\d_]+(?:-\w+)*)?|[\w'-]+", t)
    return [w.strip("-'") for w in toks if w.strip("-'")]


def phonemize(text, voice="de"):
    """[(word index, [phones], foreign)] of a text, one entry per word of
    text_words(text) (index = position there): espeak-ng IPA, phones split
    by '_', stress marks dropped. foreign: espeak read the word in another
    language ("(en)k uː l(de)" for "cool"). The words go to espeak on stdin,
    one per line (never argv: "-Nein" would be options), and come back one
    line each, so numbers or abbreviations expanding to several words stay
    on their word."""
    words = text_words(text)
    if not words:
        return []
    out = subprocess.run([espeak_bin(), "-q", "--ipa", "--sep=_", "-v", voice], input="\n".join(words) + "\n",
                         capture_output=True, text=True, encoding="utf-8", timeout=60, check=True).stdout.split("\n")
    if out and out[-1] == "":
        out = out[:-1]
    if len(out) != len(words):
        # espeak broke the one-line-per-word promise: no per-word mapping, no verdict on this text
        raise ValueError(f"espeak-ng gave {len(out)} lines for {len(words)} words")
    res = []
    for wi in range(len(words)):
        line = out[wi] if wi < len(out) else ""
        foreign = bool(_SWITCH.search(line))
        ph = [_STRESS.sub("", p) for p in _SWITCH.sub(" ", line).replace(" ", "_").split("_")]
        ph = [p for p in ph if p]
        if ph:
            res.append((wi, ph, foreign))
    return res


def to_vocab(phones, vocab):
    """Map espeak phones onto the recogniser's tokens: as is, else without
    length mark, else character by character (unknowns dropped)."""
    out = []
    for p in phones:
        if p in vocab:
            out.append(p)
        elif p.rstrip("ː") in vocab:
            out.append(p.rstrip("ː"))
        else:
            out += [c for c in p if c in vocab]
    return out


def canonical(text, vocab, keep_words=()):
    """German canonical phones of a text: list of dicts {word, de, en, cls,
    skip} (en: the English substitute or None). Words in keep_words
    (lowercase; names and loan words the English source line has too:
    "Harrison", "Freakshow") are said the English way by native actors as
    well: their phones are aligned but count as no evidence (skip)."""
    seq = []
    words = phonemize(text, "de")
    wtxt = [w.lower() for w in text_words(text)]
    keep = {w.lower() for w in keep_words}
    for wi, ph, foreign in words:
        toks = to_vocab(ph, vocab)
        # a name/loan word the English line shares, or one espeak itself reads as English: no evidence
        skip = foreign or (wi < len(wtxt) and wtxt[wi] in keep)
        for k, p in enumerate(toks):
            en, cls = SUBST.get(p, (None, None))
            # word-initial ʃt / ʃp: English readers say st / sp
            if p == "ʃ" and k == 0 and len(toks) > 1 and toks[1] in ("t", "p"):
                en, cls = "s", "st"
            if (en is not None and en not in vocab) or skip:
                en, cls = None, None
            seq.append(dict(word=wi, de=p, en=en, cls=cls, skip=skip))
    return seq, words


def source_words(source, text=""):
    """Words of the German line that also stand in its English source line
    (names and loan words: "Harrison", "Freakshow"), German function words
    excepted ("was", "die", "will"), for canonical(keep_words=...)."""
    from .langcheck import DE_WORDS
    src = {w.lower() for w in text_words(source) if len(w) >= 3}
    de = {w.lower() for w in text_words(text)}
    return (src & de) - DE_WORDS


# ---- CTC on log posteriors (numpy; T frames x C tokens, blank = 0) ----------------------------

def ctc_logprob(lp, ids, blank=0):
    """log P(ids | lp) summed over all CTC paths (forward algorithm)."""
    T = lp.shape[0]
    ext = [blank]
    for i in ids:
        ext += [i, blank]
    S = len(ext)
    if T == 0 or not ids:
        return -math.inf
    a = np.full(S, -np.inf)
    a[0] = lp[0, ext[0]]
    if S > 1:
        a[1] = lp[0, ext[1]]
    ext = np.array(ext)
    skip = np.zeros(S, bool)
    skip[2:] = (ext[2:] != blank) & (ext[2:] != ext[:-2])
    for t in range(1, T):
        prev1 = np.concatenate([[-np.inf], a[:-1]])
        prev2 = np.concatenate([[-np.inf, -np.inf], a[:-2]])
        prev2 = np.where(skip, prev2, -np.inf)
        a = np.logaddexp(np.logaddexp(a, prev1), prev2) + lp[t, ext]
    return float(np.logaddexp(a[-1], a[-2]) if S > 1 else a[-1])


def ctc_align(lp, ids, blank=0):
    """Viterbi alignment: per token of ids its (first frame, last frame)
    (None for tokens that got no frame, impossible when T >= len)."""
    T = lp.shape[0]
    ext = [blank]
    for i in ids:
        ext += [i, blank]
    ext = np.array(ext)
    S = len(ext)
    d = np.full((T, S), -np.inf)
    bp = np.zeros((T, S), np.int16)
    d[0, 0] = lp[0, ext[0]]
    if S > 1:
        d[0, 1] = lp[0, ext[1]]
    skip = np.zeros(S, bool)
    skip[2:] = (ext[2:] != blank) & (ext[2:] != ext[:-2])
    for t in range(1, T):
        c0 = d[t - 1]
        c1 = np.concatenate([[-np.inf], c0[:-1]])
        c2 = np.where(skip, np.concatenate([[-np.inf, -np.inf], c0[:-2]]), -np.inf)
        st = np.stack([c0, c1, c2])
        arg = st.argmax(0)
        d[t] = st.max(0) + lp[t, ext]
        bp[t] = arg
    if not np.isfinite(d[-1, -1]) and (S == 1 or not np.isfinite(d[-1, -2])):
        return [None] * len(ids)   # the sequence does not fit into T frames
    s = S - 1 if S == 1 or d[-1, -1] >= d[-1, -2] else S - 2
    path = np.zeros(T, int)
    for t in range(T - 1, -1, -1):
        path[t] = s
        s -= bp[t, s]
    segs = [None] * len(ids)
    for t, s in enumerate(path):
        if s % 2 == 1:
            k = s // 2
            segs[k] = (t, t) if segs[k] is None else (segs[k][0], t)
    return segs


def edit_distance(a, b):
    d = list(range(len(b) + 1))
    for i in range(1, len(a) + 1):
        prev, d[0] = d[0], i
        for j in range(1, len(b) + 1):
            cur = d[j]
            d[j] = min(d[j] + 1, d[j - 1] + 1, prev + (a[i - 1] != b[j - 1]))
            prev = cur
    return d[-1]


def features_from_posteriors(lp, vocab, seq):
    """The judge's features from frame log posteriors lp (T x C) and the
    canonical sequence (canonical()). Pure numpy: unit-testable."""
    inv = {v: k for k, v in vocab.items()}
    ids = [vocab[p["de"]] for p in seq]
    T = lp.shape[0]
    f = {}
    if not ids or T < len(ids) + 2:
        return None, []
    segs = ctc_align(lp, ids)
    phones, wins, llrs, cls_w = [], [], [], {}
    gops = []
    for p, sg, i in zip(seq, segs, ids):
        if sg is None:
            continue
        a, b = sg
        blk = lp[a:b + 1]
        g = float(blk[:, i].mean() - blk[:, 1:].max(1).mean())
        if not p.get("skip"):
            gops.append(g)
        if p["en"] is None:
            continue
        # the segment widened by a frame: an English phone may sit just beside the German one's frames
        lo, hi = max(0, a - 1), min(T, b + 2)
        w = lp[lo:hi]
        e = vocab[p["en"]]
        # the best frame of each candidate in the segment: English phone vs German phone
        llr = float(np.max(w[:, e]) - np.max(w[:, i]))
        llrs.append(llr)
        wins.append(llr > 0)
        cls_w.setdefault(p["cls"], []).append(llr > 0)
        if llr > 0:
            phones.append(dict(word=p["word"], de=p["de"], en=p["en"], cls=p["cls"], llr=round(llr, 2),
                               t=round(a * FRAME_S, 2)))
    if not gops:
        return None, []
    en_seq = [vocab[p["en"]] if p["en"] else vocab[p["de"]] for p in seq]
    n = len(ids)
    # an English-ised string can be CTC-infeasible (a substitution makes two equal neighbours that the
    # frames cannot separate): then it explains nothing, -10 per phone at most, like sub_llr
    a, b = ctc_logprob(lp, en_seq), ctc_logprob(lp, ids)
    f["llr_seq"] = float(np.clip((a - b) / n, -10, 10)) if np.isfinite(a) and np.isfinite(b) else -10.0
    f["gop"] = float(np.mean(gops))
    f["gop_low"] = float(np.mean(np.array(gops) < -2.0))
    f["sub_win"] = float(np.mean(wins)) if wins else 0.0
    f["sub_llr"] = float(np.mean(np.clip(llrs, -10, 10))) if llrs else -10.0
    for c in ("r", "er", "ich", "umlaut", "long-vowel", "a", "l"):
        v = cls_w.get(c)
        f[f"win_{c}"] = float(np.mean(v)) if v else float(f["sub_win"])
    post = np.exp(lp)
    speech = post[:, 0] < 0.5
    nb = post[speech][:, 1:].sum(1) + 1e-9 if speech.any() else None
    en_i = [vocab[x] for x in EN_ONLY if x in vocab]
    de_i = [vocab[x] for x in DE_ONLY if x in vocab]
    f["en_mass"] = float((post[speech][:, en_i].sum(1) / nb).mean()) if nb is not None else 0.0
    f["de_mass"] = float((post[speech][:, de_i].sum(1) / nb).mean()) if nb is not None else 0.0
    # free decoding vs canonical: phone error rate
    g = lp.argmax(1)
    hyp = [int(x) for k, x in enumerate(g) if x != 0 and (k == 0 or x != g[k - 1])]
    f["per"] = edit_distance(hyp, ids) / n
    f["n_phones"] = n
    f["n_subst"] = len(llrs)
    f["free"] = " ".join(inv.get(x, "?") for x in hyp)
    return f, phones


def load_model_json(path=MODEL_JSON):
    if not path:
        return None
    try:
        with open(path) as fh:
            return json.load(fh)
    except FileNotFoundError:
        return None


def _logit(x, M):
    x = np.asarray(x, float)
    return float(np.dot((x - np.array(M["mean"])) / np.array(M["std"]), M["coef"]) + M["bias"])


def _sig(z):
    return 1.0 / (1.0 + math.exp(-max(-40.0, min(40.0, z))))


def predict(f, M, emb=None):
    """P(English-accented) under the trained model M (accent_model.json):
    a logistic over the pooled phoneme-model hidden state (`emb`, text-free)
    and one over the pronunciation features (`f`, needs the text), stacked.
    Either part alone when the other is missing. Returns (severity, parts)."""
    if M is None:
        return None, {}
    parts = {}
    if emb is not None and M.get("emb"):
        parts["emb"] = _logit(emb, M["emb"])
    if f is not None and M.get("gop"):
        parts["gop"] = _logit([f[k] for k in M["gop"]["features"]], M["gop"])
    parts = {k: v for k, v in parts.items() if math.isfinite(v)}   # a broken feature is no verdict
    if not parts:
        return None, parts
    st = M.get("stack")
    if st and "emb" in parts and "gop" in parts:
        z = st["coef"][0] * parts["emb"] + st["coef"][1] * parts["gop"] + st["bias"]
    else:
        z = parts.get("emb", parts.get("gop"))
    return _sig(z), {k: round(_sig(v), 4) for k, v in parts.items()}


def fit_logistic(X, y, features, l2=1.0, iters=3000, lr=0.1, w=None):
    """Plain L2 logistic regression (standardised features, gradient
    descent); w: per-sample weights (balance classes / speakers)."""
    X = np.asarray(X, float)
    y = np.asarray(y, float)
    w = np.ones(len(y)) if w is None else np.asarray(w, float)
    w = w / w.mean()
    mu, sd = X.mean(0), X.std(0) + 1e-6
    Z = (X - mu) / sd
    c = np.zeros(Z.shape[1])
    b = 0.0
    for _ in range(iters):
        p = 1 / (1 + np.exp(-(Z @ c + b)))
        g = Z.T @ (w * (p - y)) / len(y) + l2 * c / len(y)
        c -= lr * g
        b -= lr * float(np.mean(w * (p - y)))
    return dict(features=list(features), mean=mu.tolist(), std=sd.tolist(), coef=c.tolist(), bias=b)


class AccentJudge:
    """Load once, score many lines. device: 'cuda', 'cpu' or None (auto)."""

    def __init__(self, device=None, model_json=MODEL_JSON, hf_cache=None, fp16=None):
        import torch
        from transformers import Wav2Vec2FeatureExtractor, Wav2Vec2ForCTC
        self.torch = torch
        if device is None:
            device = "cuda" if torch.cuda.is_available() and os.environ.get("DUB_BENCH_CPU") != "1" else "cpu"
        self.device = device
        d = snapshot(hf_cache)
        with open(os.path.join(d, "vocab.json")) as fh:
            self.vocab = json.load(fh)
        self.fe = Wav2Vec2FeatureExtractor.from_pretrained(d)
        fp16 = False if fp16 is None else fp16   # the calibration ran in fp32; 1.2 GB on the card
        self.m = Wav2Vec2ForCTC.from_pretrained(d, dtype=torch.float16 if fp16 else torch.float32).to(device).eval()
        self.M = load_model_json(model_json)
        self.layer = (self.M or {}).get("layer", 8)

    def posteriors(self, wav, layers=()):
        """Frame log posteriors (T x C) and, for each requested hidden
        layer, its mean over speech frames (an utterance embedding)."""
        t = self.torch
        x = self.fe(wav.astype(np.float32), sampling_rate=SR, return_tensors="pt").input_values
        x = x.to(self.device, self.m.dtype)
        with t.inference_mode():
            o = self.m(x, output_hidden_states=bool(layers))
            lg = o.logits[0].float()
            lp = t.log_softmax(lg, -1)
            emb = {}
            if layers:
                sp = lp[:, 0].exp() < 0.5
                if int(sp.sum()) < 3:
                    sp = t.ones_like(sp)
                for k in layers:
                    h = o.hidden_states[k][0].float()
                    emb[k] = h[sp].mean(0).cpu().numpy()
        return lp.cpu().numpy(), emb

    def features(self, wav, text, layers=(), source=None):
        """(features, English-sounding phones, words, {layer: embedding});
        features need the text, embeddings only the audio. source: the
        English original line (its names/loan words are no evidence). A
        text espeak-ng cannot map word by word gives no features (no
        verdict) instead of an exception: the pipeline calls this per take."""
        try:
            seq, words = canonical(text or "", self.vocab, source_words(source, text) if source else ())
        except (ValueError, subprocess.SubprocessError):   # a missing espeak-ng (OSError) still fails loudly
            seq, words = [], []
        if len(wav) < int(0.3 * SR):
            return None, [], words, {}
        lp, emb = self.posteriors(wav, layers)
        if not seq:
            return None, [], words, emb
        f, ph = features_from_posteriors(lp, self.vocab, seq)
        return f, ph, words, emb

    def score(self, wav, text, source=None):
        """{severity, accented, threshold, parts, features, phones} of one
        German line (16 kHz mono float32, the line's German text, optionally
        the English source line: names and loan words it shares with the
        German text are not held against the take)."""
        layers = (self.layer,) if (self.M or {}).get("emb") else ()
        f, ph, words, emb = self.features(wav, text, layers=layers, source=source)
        sev, parts = predict(f, self.M, emb.get(self.layer))
        thr = (self.M or {}).get("threshold", 0.5)
        wtxt = text_words(text)
        for p in ph:
            p["text"] = wtxt[p["word"]] if p["word"] < len(wtxt) else None
        return dict(severity=None if sev is None else round(sev, 4),
                    accented=None if sev is None else sev >= thr, threshold=thr, parts=parts,
                    features=None if f is None else {k: (round(v, 4) if isinstance(v, float) else v) for k, v in f.items()},
                    phones=sorted(ph, key=lambda p: -p["llr"])[:8])

    def score_file(self, path, text, start=None, end=None, source=None):
        return self.score(load16(path, start, end), text, source)


def snapshot(hf_cache=None):
    from huggingface_hub import snapshot_download
    cache = hf_cache or os.path.join(os.environ.get("DUB_BENCH_HF", "/var/lib/dub-bench/hf"), "hub")
    return snapshot_download(PIN[0], revision=PIN[1], cache_dir=cache,
                             allow_patterns=["*.json", "pytorch_model.bin", "*.safetensors"])


def load16(path, start=None, end=None):
    import soundfile as sf
    try:
        info = sf.info(path)
        sr0 = info.samplerate
        a = int(start * sr0) if start else 0
        b = int(end * sr0) if end else -1
        x, sr = sf.read(path, start=a, stop=None if b < 0 else b, dtype="float32", always_2d=True)
    except Exception:
        import librosa
        x, sr = librosa.load(path, sr=None, mono=False, offset=start or 0.0,
                             duration=None if end is None else end - (start or 0.0))
        x = np.atleast_2d(x).T
    x = x.mean(1)
    if sr != SR:
        import librosa
        x = librosa.resample(x, orig_sr=sr, target_sr=SR)
    return x.astype(np.float32)


def code_version():
    """A hash of everything that decides a severity: this module and
    langcheck (phone tables, features, function words), the model file's
    bytes, the phoneme model's pin and the espeak-ng build."""
    import hashlib
    from . import langcheck
    h = hashlib.sha1(PIN[1].encode())
    for p in (os.path.abspath(__file__), os.path.abspath(langcheck.__file__), MODEL_JSON):
        try:
            with open(p, "rb") as fh:
                h.update(fh.read())
        except FileNotFoundError:
            h.update(b"-")
    h.update(os.path.realpath(shutil.which(espeak_bin()) or espeak_bin()).encode())
    return h.hexdigest()[:12]


def track_scores(path, windows, texts, speech, cache_path, log=print, device=None, min_s=1.0, sources=None):
    """The judge on every line window of a track (16 kHz speech inside the
    window, `speech` = the track's VAD intervals), cached in cache_path
    keyed by windows, texts, sources, min_s, the model file and the judge's
    code. {line id: score()} for lines with >= min_s s of speech; a line
    the judge fails on gets severity None (logged), never the whole audit."""
    from . import analysis as A
    from .features import gather, load16 as load_track
    M = load_model_json()
    if M is None:
        log(f"  accent judge: no model ({MODEL_JSON}), no accent scores")
        return {}
    key = dict(windows={k: [round(a, 3), round(b, 3)] for k, (a, b) in windows.items()},
               texts={k: texts.get(k) for k in windows}, sources={k: (sources or {}).get(k) for k in windows},
               model=M.get("version_id"), model_threshold=M.get("threshold"), code=code_version(), min_s=min_s,
               mtime=os.path.getmtime(path))
    if os.path.exists(cache_path):
        with open(cache_path) as fh:
            old = json.load(fh)
        if old.get("key") == key:
            return old["rows"]
    x = load_track(path)
    J = AccentJudge(device=device)
    rows = {}
    for k, (lo, hi) in windows.items():
        iv = A.speech_in(speech, lo, hi)
        if A.total(iv) < min_s:
            continue
        try:
            r = J.score(gather(x, iv), texts.get(k), (sources or {}).get(k))
        except Exception as e:  # one odd line (text espeak can't read, ...) must not end the audit
            log(f"  accent judge, line {k}: {e!r}"[:300])
            r = dict(severity=None, accented=None, error=repr(e)[:200])
        r.pop("features", None)
        rows[k] = r
    del J
    try:
        import torch
        torch.cuda.empty_cache()
    except Exception:
        pass
    # a failed line (OOM, espeak timeout under load) is not cached: the next audit tries it again
    if not any("error" in r for r in rows.values()):
        with open(cache_path + ".part", "w") as fh:
            json.dump(dict(key=key, rows=rows), fh, ensure_ascii=False)
        os.replace(cache_path + ".part", cache_path)
    log(f"  {os.path.basename(path)}: accent judge done ({len(rows)} lines)")
    return rows
