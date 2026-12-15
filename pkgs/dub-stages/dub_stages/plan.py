"""Pure decision logic of the dubbing stages (standard library only, unit
tested in the package's checkPhase): segment merging, line splitting at
pauses, diarization windows, reference-line choice, syllable budgets,
translation batches, take selection and the shortening criterion."""
import hashlib
import re
import unicodedata

# Speaking-rate targets (syllables per second) for the first translation;
# the A/B found 5.5 syl/s Thai still ~1.3x too long for every TTS.
RATE = {"th": 4.5, "de": 5.0}
DEFAULT_RATE = 5.0
LANG_NAMES = {"th": "Thai", "de": "German", "en": "English", "zh": "Chinese", "ja": "Japanese",
              "es": "Spanish", "fr": "French"}

# take selection (recipe H): intelligible first (CER bucket), then fits the
# slot, then voice similarity
CER_BUCKET = 0.15
OVERRUN_PICK = 1.3      # a take this much longer than its slot loses to one that fits
OVERRUN_SHORTEN = 1.25  # the chosen take still this long: shorten the text
TEMPO_MIN, TEMPO_MAX = 0.8, 1.25


def windows(duration, size=300.0):
    """[(start, end)] of fixed windows covering [0, duration]; a last piece
    shorter than a quarter window joins the one before."""
    out, s = [], 0.0
    while s < duration:
        e = min(duration, s + size)
        if duration - e < size / 4:
            e = duration
        out.append((round(s, 3), round(e, 3)))
        s = e
    return out


def merge_segments(segs, gap=0.4, min_len=0.25, max_len=25.0):
    """Diarization turns -> utterances: same speaker with a gap under `gap`
    s joined, shorter than `min_len` dropped, longer than `max_len` cut
    into equal pieces (the ASR's comfortable length)."""
    merged = []
    for s in sorted(segs, key=lambda s: s["start"]):
        if merged and merged[-1]["spk"] == s["spk"] and s["start"] - merged[-1]["end"] < gap:
            merged[-1]["end"] = max(merged[-1]["end"], s["end"])
        else:
            merged.append(dict(s))
    out = []
    for s in merged:
        d = s["end"] - s["start"]
        if d < min_len:
            continue
        n = max(1, int(-(-d // max_len)))
        for i in range(n):
            out.append(dict(s, start=s["start"] + d * i / n, end=s["start"] + d * (i + 1) / n))
    return out


def split_words(words, pause=0.7):
    """Aligned words [{w, s, e}] -> groups split at pauses >= `pause` s."""
    if not words:
        return []
    groups, cur = [], [words[0]]
    for w in words[1:]:
        if w["s"] - cur[-1]["e"] >= pause:
            groups.append(cur)
            cur = [w]
        else:
            cur.append(w)
    groups.append(cur)
    return groups


def ref_lines(line, lines, min_total=3.0, max_total=10.0):
    """The lines whose original audio forms the clone reference of `line`:
    the line itself, extended with the nearest lines of the same speaker
    until `min_total` s (never beyond `max_total`), in time order."""
    chosen, tot = [line], line["end"] - line["start"]
    others = sorted((o for o in lines if o.get("speaker") == line.get("speaker") and o is not line),
                    key=lambda o: abs(o["start"] - line["start"]))
    for o in others:
        if tot >= min_total:
            break
        d = o["end"] - o["start"]
        if tot + d > max_total:
            continue
        chosen.append(o)
        tot += d
    return sorted(chosen, key=lambda o: o["start"])


_THAI = re.compile(r"[\u0E00-\u0E7F]")
_VOWELS = re.compile(r"[aeiouyäöüàâéèêëîïôûùœæáíóúñAEIOUYÄÖÜÀÂÉÈÊËÎÏÔÛÙŒÆÁÍÓÚ]+")
_CJK = re.compile(r"[\u3040-\u30ff\u3400-\u9fff]")


def syllables(text, lang, thai_tokenize=None):
    """Spoken syllables of a line: Thai via `thai_tokenize` (pythainlp's
    syllable_tokenize), CJK one per character, else vowel groups."""
    if not text:
        return 0
    if lang == "th" and thai_tokenize is not None:
        t = re.sub(r"[^\u0E00-\u0E7FA-Za-z0-9]", "", text)
        return len([s for s in thai_tokenize(t) if s.strip()]) if t else 0
    if lang in ("zh", "ja"):
        return len(_CJK.findall(text)) + len(_VOWELS.findall(text))
    return len(_VOWELS.findall(text))


# Scripts a line of the target language may be written in (letters only;
# digits, punctuation and symbols always pass). A translation in another
# script ("丢你!" copied from a Cantonese curse the ASR wrote in Chinese)
# is sent back to the LLM once, then stripped of the foreign letters.
SCRIPTS = {"de": ("LATIN",), "en": ("LATIN",), "fr": ("LATIN",), "es": ("LATIN",), "th": ("THAI", "LATIN"),
           "ja": ("CJK", "HIRAGANA", "KATAKANA", "HALFWIDTH KATAKANA", "LATIN", "FULLWIDTH LATIN"),
           "zh": ("CJK", "LATIN", "FULLWIDTH LATIN")}
# letters every script may carry: modifier letters (ʼ, 々), unit and
# ordinal signs (µ, º, ª)
NEUTRAL = set("µºª")


def foreign_letters(text, lang):
    """Letters of `text` outside the target language's scripts (empty for
    a language without a script rule)."""
    ok = SCRIPTS.get(lang)
    if not ok or not text:
        return ""
    bad = []
    for ch in text:
        if unicodedata.category(ch) not in ("Lu", "Ll", "Lt", "Lo") or ch in NEUTRAL:
            continue
        name = unicodedata.name(ch, "")
        if not any(name.startswith(s) for s in ok):
            bad.append(ch)
    return "".join(bad)


def strip_foreign(text, lang):
    """`text` without letters outside the target scripts (spacing tidied)."""
    bad = set(foreign_letters(text, lang))
    if not bad:
        return text
    t = "".join(ch for ch in text if ch not in bad)
    t = re.sub(r"\s+", " ", t).strip()
    t = re.sub(r"[,;:]\s*([!?.])", r"\1", t)
    return "" if not any(unicodedata.category(c)[0] in "LN" for c in t) else t


def budget(duration, lang):
    return max(1, round(duration * RATE.get(lang, DEFAULT_RATE)))


def off_budget(n, b, rel=0.25, absolute=3):
    return n > 0 and abs(n - b) / b > rel and abs(n - b) >= absolute


def batches(items, size=120):
    return [items[i:i + size] for i in range(0, len(items), size)]


def text_key(text):
    return hashlib.sha256(text.encode()).hexdigest()[:12]


def _norm(t):
    t = unicodedata.normalize("NFC", t).lower()
    return "".join(ch for ch in t if unicodedata.category(ch)[0] in "LMN")


def _edit(a, b):
    d = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        p, d[0] = d[0], i
        for j, cb in enumerate(b, 1):
            p, d[j] = d[j], min(d[j] + 1, d[j - 1] + 1, p + (ca != cb))
    return d[-1]


def error_rate(ref, hyp, lang):
    """CER for scripts without word spaces (th, zh, ja), WER otherwise."""
    if lang in ("th", "zh", "ja"):
        r, h = _norm(ref), _norm(hyp)
    else:
        r = [_norm(w) for w in ref.split() if _norm(w)]
        h = [_norm(w) for w in hyp.split() if _norm(w)]
    return _edit(r, h) / max(1, len(r))


# ---- voice anchors (recipe A) ---------------------------------------------------
# One clean reference per character for every line of that character (the
# line's own clip changes per line and carries its English prosody into the
# take: accent and tone jumped from line to line). Picked once per job from
# the character's longest, least noisy lines at their usual loudness
# (shouted or whispered lines make a skewed voice), 8-15 s together.
ANCHOR_MIN_S, ANCHOR_TARGET_S, ANCHOR_MAX_S = 8.0, 11.0, 15.0
ANCHOR_SEG_MIN, ANCHOR_SEG_MAX = 1.2, 12.0

# A neutral sentence per target language, spoken once per character with the
# English anchor as reference; the take with the least English accent becomes
# the reference of all later lines (two-step anchor: the accent is removed
# at the source, not line by line).
ANCHOR_TEXT = {
    "de": "Ich habe heute lange darüber nachgedacht, und am Ende ist die Antwort ganz einfach. "
          "Wir machen es Schritt für Schritt, in aller Ruhe.",
    "th": "เรื่องนี้คิดมาทั้งวันแล้ว และคำตอบก็ง่ายกว่าที่คิดไว้มาก ค่อย ๆ ทำไปทีละขั้นก็พอ",
}
ACCENT_BAD = 0.5   # P(source language) of a take at or above which it counts as accented


def anchor_score(c, median_db):
    """Quality of an anchor candidate {dur, rms_db, floor_db}: long enough
    to carry the voice, clean (stem noise floor far below the speech:
    little music or effects left in the vocals stem), at the character's
    median loudness (neutral energy). Higher is better."""
    snr = c["rms_db"] - c["floor_db"]
    return (2.0 * min(c["dur"], 5.0) / 5.0 + min(max(snr, 0.0), 40.0) / 20.0
            - abs(c["rms_db"] - median_db) / 4.0 - (0.5 if c.get("central", 1.0) < 0.5 else 0.0))


def anchor_pick(cands, target=ANCHOR_TARGET_S, cap=ANCHOR_MAX_S):
    """Candidates [{key, dur, rms_db, floor_db, ...}] of one character ->
    the chosen ones (best first until `target` s, never beyond `cap`).
    Segments outside [ANCHOR_SEG_MIN, ANCHOR_SEG_MAX] s are skipped; a
    character with only shorter lines gets its longest few."""
    if not cands:
        return []
    # longer lines are never cut: the clip's transcript must match it (VoxCPM2
    # continues the reference audio after its text)
    ok = [c for c in cands if ANCHOR_SEG_MIN <= c["dur"] <= ANCHOR_SEG_MAX] or \
        sorted((c for c in cands if c["dur"] <= ANCHOR_SEG_MAX), key=lambda c: -c["dur"])[:4]
    if not ok:
        return []
    dbs = sorted(c["rms_db"] for c in ok)
    med = dbs[len(dbs) // 2]
    out, tot = [], 0.0
    for c in sorted(ok, key=lambda c: -anchor_score(c, med)):
        if tot >= target:
            break
        d = min(c["dur"], ANCHOR_SEG_MAX)
        if tot + d > cap and out:
            continue
        out.append(c)
        tot += d
    return out


def anchor_total(chosen):
    return sum(min(c["dur"], ANCHOR_SEG_MAX) for c in chosen)


def anchor_take_key(t):
    """Sort key of a candidate German/Thai anchor take {cer, sim, p_src}:
    intelligible, then without source-language accent, then like the actor."""
    p = t.get("p_src")
    return (min(3, int(t["cer"] / CER_BUCKET)), 0 if p is None else round(p, 1), -t["sim"])


def model_choice(per_model, min_lines=4):
    """{model: [line scores (line_score) of that model's best take per
    line]} of one character -> the model to use for all its lines, or None
    (both models not yet heard on `min_lines` lines). Lower mean wins."""
    n = min((len(v) for v in per_model.values()), default=0)
    if len(per_model) < 2 or n < min_lines:
        return None
    return min(sorted(per_model), key=lambda m: sum(per_model[m]) / max(1, len(per_model[m])))


def line_score(t):
    """Score of a model's best take on one line (lower is better): CER
    bucket first, accent (P(source)), voice similarity."""
    if t is None:
        return 3.0
    return min(3, int(t["cer"] / CER_BUCKET)) + 1.5 * (t.get("p_src") or 0.0) - (t.get("sim") or 0.0)


def gain_target(orig_rms, speaker_median_rms, floor_db=10.0):
    """RMS the dubbed line is matched to: the original line's, but never
    more than `floor_db` below the character's median (a line the
    separation left weak in the vocals stem was dubbed inaudibly quiet)."""
    return max(orig_rms, speaker_median_rms * 10 ** (-floor_db / 20))


def min_duration(n_syllables):
    """Shortest duration (s) worth asking OmniVoice for: a slot of 0.2 s
    gave empty takes for "Hi." and the line went missing. ~0.16 s per
    syllable (the fastest the rubberband fit can make of 5 syl/s) + 0.15."""
    return 0.15 + 0.16 * max(1, n_syllables)


def tempo(raw_s, target_s):
    """Rubberband tempo factor that fits a take into its slot, clamped."""
    f = raw_s / max(0.2, target_s)
    return min(TEMPO_MAX, max(TEMPO_MIN, f))


def take_key(t, target_s, accent=False):
    """Sort key of a scored take {cer, sim, raw_s[, p_src]}: lower is
    better. With `accent`, a take that sounds like the source language
    (P(source) >= ACCENT_BAD) loses to one that doesn't within the same
    error bucket and fit."""
    over = 1 if t["raw_s"] / max(0.2, target_s) > OVERRUN_PICK else 0
    if not accent:
        return (min(3, int(t["cer"] / CER_BUCKET)), over, -t["sim"])
    p = t.get("p_src")
    bad = 1 if p is not None and p >= ACCENT_BAD else 0
    sim = t["sim"] if t.get("sim_anchor") is None else 0.5 * (t["sim"] + t["sim_anchor"])
    return (min(3, int(t["cer"] / CER_BUCKET)), over, bad, -(sim - 0.3 * (p or 0.0)))


def pick(takes, target_s, accent=False, model=None):
    """The best scored take of a line, or None. `model`: the character's
    model; its takes win unless none of them is intelligible (CER bucket
    0-1) while another model's is."""
    ok = [t for t in takes if t.get("cer") is not None]
    if not ok:
        return None
    if model:
        mine = [t for t in ok if t.get("model") == model]
        good = [t for t in mine if t["cer"] < 2 * CER_BUCKET]
        if good or (mine and not any(t["cer"] < 2 * CER_BUCKET for t in ok)):
            ok = mine
    return min(ok, key=lambda t: take_key(t, target_s, accent))


def needs_retry(best):
    """A line without an intelligible take (none at all, or CER >= 45 %):
    worth one extra round of takes before it is given up."""
    return best is None or best["cer"] >= 3 * CER_BUCKET


def shrink_request(line, best, round_no):
    """A shortening request for the LLM if the chosen take still overruns
    its slot, else None. Asks for 115 % / ratio of the current length."""
    if best is None:
        return None
    target = line["end"] - line["start"]
    ratio = best["raw_s"] / max(0.2, target)
    if ratio <= OVERRUN_SHORTEN:
        return None
    return {"id": line["id"], "en": line.get("source", ""), "current": best["text"], "slot_s": round(target, 2),
            "spoken_s": round(best["raw_s"], 2), "must_shrink_to_pct": max(30, int(100 * 1.15 / ratio)),
            "round": round_no}


def cluster_choice(scores, tolerance=0.03):
    """{k: silhouette} -> the largest k scoring within `tolerance` of the
    best: an actor split in two clusters (calm/shouting) is merged back by
    the cast step, two actors in one cluster can't be split any more."""
    if not scores:
        return 1
    best = max(scores.values())
    return max(k for k, s in scores.items() if s >= best - tolerance)


def short_line_clusters(lines):
    """Lines without a cluster (too short to embed) take the majority
    cluster of their diarization label, else the nearest line's."""
    from collections import Counter
    by_diar = {}
    for l in lines:
        if l.get("cluster") is not None:
            by_diar.setdefault(l["diar"], Counter())[l["cluster"]] += 1
    known = [l for l in lines if l.get("cluster") is not None]
    for l in lines:
        if l.get("cluster") is not None:
            continue
        c = by_diar.get(l["diar"])
        if c:
            l["cluster"] = c.most_common(1)[0][0]
        elif known:
            l["cluster"] = min(known, key=lambda o: abs(o["start"] - l["start"]))["cluster"]
        else:
            l["cluster"] = 0
    return lines


def apply_cast(lines, mapping, characters):
    """Rename cluster labels to characters: mapping {cluster: name},
    characters {name: {gender, ...}}; unknown clusters keep a label."""
    for l in lines:
        c = str(l["cluster"])
        name = mapping.get(c) or f"Speaker {c}"
        l["speaker"] = name
        l["gender"] = (characters.get(name) or {}).get("gender", "unknown")
    return lines


def extract_json(text, kind="["):
    """The first JSON array/object in an LLM answer (fenced or not)."""
    import json
    if not text:
        raise ValueError("empty answer")
    o, c = (kind, "]" if kind == "[" else "}")
    i, j = text.find(o), text.rfind(c)
    if i < 0 or j < i:
        raise ValueError("no JSON in answer")
    return json.loads(text[i:j + 1])
