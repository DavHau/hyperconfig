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


def tempo(raw_s, target_s):
    """Rubberband tempo factor that fits a take into its slot, clamped."""
    f = raw_s / max(0.2, target_s)
    return min(TEMPO_MAX, max(TEMPO_MIN, f))


def take_key(t, target_s):
    """Sort key of a scored take {cer, sim, raw_s}: lower is better."""
    over = 1 if t["raw_s"] / max(0.2, target_s) > OVERRUN_PICK else 0
    return (min(3, int(t["cer"] / CER_BUCKET)), over, -t["sim"])


def pick(takes, target_s):
    """The best scored take of a line, or None."""
    ok = [t for t in takes if t.get("cer") is not None]
    return min(ok, key=lambda t: take_key(t, target_s)) if ok else None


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
