"""Pure decision logic of the dub audit (numpy only, unit tested on
synthetic data in ../tests): speech intervals, missing-voice runs, line
windows, calibration against a reference track, tone/accent/speaker flags
and the per-issue summary. The models that produce the inputs (VAD,
speaker embeddings, language ID) live in ./features.py; this file never
loads one, so every threshold here is testable without a GPU.

Conventions: times in seconds relative to the section; an interval is a
(start, end) tuple; an embedding is an L2-normalised numpy vector; a
"track" is one rendition of the section's dialogue: `orig` (the English
vocals stem), `ref` (the official German dub's vocals, optional) and
`ours` (our dialogue stem, voice.flac)."""
import math

import numpy as np

# issue types (also the marker types compare-markers maps onto)
MISSING, TONE, ACCENT, SPEAKER, WRONG_VOICE, TIMING = "missing", "tone", "accent", "speaker", "wrong-voice", "timing"
ISSUES = (MISSING, TONE, ACCENT, SPEAKER, WRONG_VOICE, TIMING)

MIN_MISSING = 0.5     # a silence this long where the original speaks
MIN_EMBED_S = 1.0     # speech needed for a speaker embedding / language ID
DUR_BINS = (0.0, 2.0, 4.0, math.inf)


# ---- intervals -----------------------------------------------------------------

def merge(iv, gap=0.0):
    """Sorted union; intervals closer than `gap` s are joined."""
    out = []
    for s, e in sorted((float(a), float(b)) for a, b in iv if b > a):
        if out and s - out[-1][1] <= gap:
            out[-1] = (out[-1][0], max(out[-1][1], e))
        else:
            out.append((s, e))
    return out


def dilate(iv, pad):
    return merge([(s - pad, e + pad) for s, e in iv])


def clip(iv, lo, hi):
    return [(max(s, lo), min(e, hi)) for s, e in iv if min(e, hi) > max(s, lo)]


def subtract(a, b):
    """a minus b (both lists of intervals)."""
    b = merge(b)
    out = []
    for s, e in merge(a):
        cur = s
        for bs, be in b:
            if be <= cur or bs >= e:
                continue
            if bs > cur:
                out.append((cur, bs))
            cur = max(cur, be)
            if cur >= e:
                break
        if cur < e:
            out.append((cur, e))
    return out


def total(iv):
    return float(sum(e - s for s, e in iv))


def overlap(iv, lo, hi):
    return total(clip(merge(iv), lo, hi))


# ---- energy VAD (tests, and a fallback without silero) -------------------------

def energy_vad(x, sr, frame=0.02, rel_db=-35.0, floor_db=-55.0, min_speech=0.15, min_gap=0.2):
    """Speech intervals of a mono signal by frame energy: frames above
    max(floor_db, loudest-frames level + rel_db) dBFS."""
    n = max(1, int(frame * sr))
    m = len(x) // n
    if m == 0:
        return []
    f = np.asarray(x[:m * n], np.float64).reshape(m, n)
    db = 10 * np.log10(np.mean(f * f, 1) + 1e-12)
    thr = max(floor_db, float(np.percentile(db, 99)) + rel_db)
    on = db > thr
    iv, start = [], None
    for i, v in enumerate(on):
        if v and start is None:
            start = i
        elif not v and start is not None:
            iv.append((start * frame, i * frame))
            start = None
    if start is not None:
        iv.append((start * frame, m * frame))
    iv = merge(iv, min_gap)
    return [(round(s, 3), round(e, 3)) for s, e in iv if e - s >= min_speech]


def rms_db(x):
    return float(10 * np.log10(np.mean(np.square(np.asarray(x, np.float64))) + 1e-12)) if len(x) else -120.0


# ---- line windows ------------------------------------------------------------

def line_windows(lines, duration, pre=0.25, post=0.6):
    """Per line the window in which a dub track's rendition of it is looked
    for: from a little before the original start to a little after its
    end, never into the next line's start (another speaker may talk
    there). {id: (lo, hi)}"""
    ls = sorted(lines, key=lambda l: l["start"])
    out = {}
    for i, l in enumerate(ls):
        nxt = ls[i + 1]["start"] if i + 1 < len(ls) else duration
        hi = max(l["end"], min(l["end"] + post, nxt))
        out[l["id"]] = (max(0.0, l["start"] - pre), min(duration, hi))
    return out


def speech_in(speech, lo, hi):
    """The speech intervals of a track inside a window."""
    return clip(merge(speech), lo, hi)


# ---- missing voices ---------------------------------------------------------------

def missing_runs(orig_speech, ours_speech, duration, ref_speech=None, min_len=MIN_MISSING, pad=0.1,
                 region_gap=0.3):
    """Stretches where the original speaks and our dub is silent.
    Each run: {start, end, len, region: (s, e) the original's utterance,
    whole: ours is silent over the entire utterance, tail: the run ends
    the utterance right after our speech (a shorter German line, usually
    natural), ref_cover: share of the run the reference dub speaks (None
    without reference)}. Only runs >= min_len."""
    regions = merge(orig_speech, region_gap)
    ours = dilate(ours_speech, pad)
    out = []
    for rs, re_ in regions:
        gaps = subtract([(rs, re_)], ours)
        voiced_in_region = overlap(ours, rs, re_) > 0.05
        for s, e in gaps:
            if e - s < min_len:
                continue
            tail = voiced_in_region and e >= re_ - 1e-6 and overlap(ours, max(rs, s - 0.4), s) > 0
            head = voiced_in_region and s <= rs + 1e-6 and overlap(ours, e, min(re_, e + 0.4)) > 0
            r = dict(start=round(s, 3), end=round(e, 3), len=round(e - s, 3), region=(round(rs, 3), round(re_, 3)),
                     whole=not voiced_in_region, tail=bool(tail), head=bool(head))
            r["ref_cover"] = None if ref_speech is None else round(overlap(ref_speech, s, e) / (e - s), 3)
            out.append(r)
    return out


def missing_is_issue(run, tail_min=1.2):
    """A run Dave would hear as a missing voice: the whole utterance
    silent, or a gap inside it, or a tail/head longer than tail_min s.
    Runs where the official dub is silent as well (ref_cover < 0.3) are
    kept but marked as likely non-dialogue by the caller."""
    if run["whole"]:
        return True
    if run["tail"] or run["head"]:
        return run["len"] >= tail_min
    return True


def runs_lines(run, lines):
    """Ids of the lines a missing run overlaps (by time), best first."""
    hits = []
    for l in lines:
        o = min(run["end"], l["end"]) - max(run["start"], l["start"])
        if o > 0:
            hits.append((o, l["id"]))
    return [i for _, i in sorted(hits, reverse=True)]


def trace_missing(run, lines_by_id, line_ids, diar, chunks):
    """The stage that lost a missing run, from the run's artifacts.
    lines_by_id: provenance per line (text, final_text, winner, chunk...);
    diar: diarization intervals of the transcribe stage (None unknown);
    chunks: [(start, end)] voice chunks. Returns (stage, detail)."""
    if not line_ids:
        if diar is not None and overlap(diar, run["start"], run["end"]) < 0.25 * run["len"]:
            return "not diarized", "no diarization turn covers the speech"
        return "not transcribed", "diarized speech without a script line (ASR empty or dropped)"
    l = lines_by_id[line_ids[0]]
    if not str(l.get("text") or "").strip():
        return "empty translation", "the line has no translated text"
    w = l.get("winner")
    if l.get("voiced") is False or (l.get("winner_known") and not w):
        return "all takes rejected", f"{l.get('n_scored', '?')} scored takes, none picked"
    slots = [(lines_by_id[i]["start"], lines_by_id[i]["end"]) for i in line_ids]
    if overlap(slots, run["start"], run["end"]) < 0.5 * run["len"]:
        return "not transcribed", (f"{run['len'] - overlap(slots, run['start'], run['end']):.2f}s of the original's "
                                   f"speech lie outside every script line (ASR/aligner timing at line {l['id']})")
    for cs, ce in chunks or []:
        if l["start"] < ce <= run["start"] + 1e-6 or (cs < l["end"] and l["start"] < cs and run["start"] >= cs):
            return "chunk boundary", f"line {l['id']} crosses the chunk boundary at {ce if l['start'] < ce else cs:.2f}s"
    if w and run["start"] >= l["start"] + float(w.get("fit_s") or 0) - 0.05 and not run["whole"]:
        return "take too short", f"winning {w.get('model')} take is {w.get('fit_s')}s for a {l['end'] - l['start']:.2f}s slot"
    if w and w.get("fit_s") and float(w["fit_s"]) < 0.75 * (l["end"] - l["start"]) and not run["whole"]:
        return "take too short", (f"winning {w.get('model')} take is {w.get('fit_s')}s (tempo {w.get('tempo')}) "
                                  f"for a {l['end'] - l['start']:.2f}s slot: pauses or words of the original not spoken")
    if l.get("buried"):
        return "mix (buried)", f"dub {l.get('dub_vs_bg_db')} dB under the background"
    if w and w.get("fit_s") and not run["whole"]:
        return "pause inside the take", (f"the {w.get('model')} take ({w.get('fit_s')}s for a "
                                         f"{l['end'] - l['start']:.2f}s slot) is silent where the original speaks")
    return "mix", "a take was picked but the dialogue stem is silent there"


# ---- embeddings: tone and speakers ----------------------------------------------

def cos_dist(a, b):
    return float(1.0 - np.dot(a, b) / (np.linalg.norm(a) * np.linalg.norm(b) + 1e-9))


def unit(v):
    v = np.asarray(v, np.float64)
    return v / (np.linalg.norm(v) + 1e-12)


def tone_metrics(lines, emb):
    """Per line: distance to its character's centroid (leave-one-out),
    jump from the previous line of the same character, nearest other
    character's centroid and the margin (own - other: > 0 = sounds more
    like someone else). lines: [{id, speaker, start}], emb: {id: vec or
    None}. Characters with < 3 embedded lines get no centroid metrics."""
    by = {}
    for l in sorted(lines, key=lambda l: l["start"]):
        if emb.get(l["id"]) is not None:
            by.setdefault(l["speaker"], []).append(l["id"])
    sums = {c: np.sum([unit(emb[i]) for i in ids], 0) for c, ids in by.items()}
    out = {}
    for c, ids in by.items():
        prev = None
        for i in ids:
            e = unit(emb[i])
            m = {}
            if len(ids) >= 3:
                m["dist"] = cos_dist(e, sums[c] - e)
            if prev is not None:
                m["jump"] = cos_dist(e, unit(emb[prev]))
            others = [(cos_dist(e, sums[o]), o) for o, oi in by.items() if o != c and len(oi) >= 2]
            if others and "dist" in m:
                d, o = min(others)
                m["other"], m["other_dist"] = o, d
                m["margin"] = m["dist"] - d
            out[i] = m
            prev = i
    return out


def dur_bin(d):
    for i in range(len(DUR_BINS) - 1):
        if DUR_BINS[i] <= d < DUR_BINS[i + 1]:
            return i
    return len(DUR_BINS) - 2


def p95_threshold(values, q=95.0, min_n=8):
    v = [float(x) for x in values if x is not None and not math.isnan(float(x))]
    if len(v) < min_n:
        return None
    return float(np.percentile(v, q))


def calibrate(metric_rows, keys, q=95.0, by_duration=True, min_n=8):
    """Thresholds from a calibration track (the official dub, else the
    original): {key: {"all": thr, bin: thr}} with per-duration-bin
    thresholds where a bin has >= min_n values (short lines vary more)."""
    out = {}
    for k in keys:
        allv = [r.get(k) for r in metric_rows]
        d = {"all": p95_threshold(allv, q, min_n)}
        if by_duration:
            for b in range(len(DUR_BINS) - 1):
                t = p95_threshold([r.get(k) for r in metric_rows if dur_bin(r["speech_s"]) == b], q, min_n)
                if t is not None:
                    d[b] = t
        out[k] = d
    return out


def threshold(cal, key, speech_s):
    d = cal.get(key) or {}
    return d.get(dur_bin(speech_s), d.get("all"))


def flag_line(row, cal, accent_thr=None, margin_thr=None, min_s=MIN_EMBED_S):
    """Flags of one line of a dub track: [(issue, score, why)].
    row: {speech_s, dist, jump, margin, other, p_en, accent_jump}."""
    out = []
    s = row.get("speech_s") or 0.0
    if s < min_s:
        return out
    td, tj = threshold(cal, "dist", s), threshold(cal, "jump", s)
    if row.get("dist") is not None and td is not None and row["dist"] > td:
        if row.get("jump") is None or tj is None or row["jump"] > tj:
            out.append((TONE, row["dist"] - td, f"centroid distance {row['dist']:.2f} > {td:.2f}"
                        + (f", jump {row['jump']:.2f} > {tj:.2f}" if row.get("jump") is not None and tj else "")))
    if margin_thr is not None and row.get("margin") is not None and row["margin"] > margin_thr:
        out.append((WRONG_VOICE, row["margin"] - margin_thr,
                    f"closer to {row.get('other')} than to own voice (margin {row['margin']:.2f} > {margin_thr:.2f})"))
    if accent_thr is not None and row.get("p_en") is not None and row["p_en"] > accent_thr:
        out.append((ACCENT, row["p_en"] - accent_thr, f"P(en) {row['p_en']:.2f} > {accent_thr:.2f}"))
    return out


def accent_threshold(ref_scores, accented_scores=None, q=95.0, fallback=0.5, min_n=8):
    """The P(en) above which a German line counts as English-accented:
    the official dub's p95; with deliberately accented lines, halfway to
    their median when that lies above (a less trigger-happy cut). Without
    a reference: `fallback`. Returns (threshold, how)."""
    r = p95_threshold(ref_scores, q, min_n)
    if r is None:
        return fallback, f"fixed {fallback} (no calibration track)"
    if accented_scores:
        a = float(np.median([x for x in accented_scores if x is not None]))
        if a > r:
            return (r + a) / 2, f"midway ref p95 {r:.3f} / accented median {a:.3f}"
    return r, f"ref p95 {r:.3f}"


def auc(neg, pos):
    """P(score of a positive > score of a negative): separability of a
    detector score between a clean set and a faulty one."""
    neg = [x for x in neg if x is not None]
    pos = [x for x in pos if x is not None]
    if not neg or not pos:
        return None
    w = sum((p > n) + 0.5 * (p == n) for p in pos for n in neg)
    return float(w / (len(pos) * len(neg)))


# ---- who speaks when --------------------------------------------------------------

def agglomerative(X, k):
    """Average-linkage cosine clustering into k groups (numpy only, fine
    for a few hundred lines). Returns labels 0..k-1."""
    X = np.array([unit(x) for x in X])
    n = len(X)
    if n == 0:
        return []
    k = max(1, min(k, n))
    clusters = {i: [i] for i in range(n)}
    S = X @ X.T
    while len(clusters) > k:
        keys = list(clusters)
        best, pair = -9.0, None
        for a in range(len(keys)):
            for b in range(a + 1, len(keys)):
                ia, ib = clusters[keys[a]], clusters[keys[b]]
                s = float(S[np.ix_(ia, ib)].mean())
                if s > best:
                    best, pair = s, (keys[a], keys[b])
        a, b = pair
        clusters[a] += clusters.pop(b)
    lab = np.zeros(n, int)
    for j, (_, members) in enumerate(sorted(clusters.items(), key=lambda kv: min(kv[1]))):
        lab[members] = j
    return lab.tolist()


def map_clusters(our_labels, ref_labels):
    """Map reference voice clusters to our characters by co-occurrence
    (greedy on the largest counts, one-to-one), confusion matrix
    {ours: {ref_cluster: n}}, and the mapping {ref_cluster: ours}."""
    conf = {}
    for o, r in zip(our_labels, ref_labels):
        conf.setdefault(o, {}).setdefault(r, 0)
        conf[o][r] += 1
    pairs = sorted(((n, o, r) for o, d in conf.items() for r, n in d.items()), reverse=True)
    m, used = {}, set()
    for n, o, r in pairs:
        if r not in m and o not in used:
            m[r] = o
            used.add(o)
    return conf, m


SPEAKER_MARGIN = 0.05  # closer to another character's centroid than to its own, by this much


def wrong_character(ids, speakers, margins_by_track, margin=SPEAKER_MARGIN):
    """Lines given to the wrong character: in EVERY track (the English
    original, the official dub; each one actor per character, independent
    of our TTS) the line's voice is closer to the same other character's
    centroid than to its own by > margin. margins_by_track: {track: {id:
    tone_metrics row}}. Returns {id: (ours, other)}. (Clustering the
    reference and mapping clusters by overlap merges similar voices, e.g.
    two deep male actors; that mapping is shown as a confusion matrix only.)"""
    out = {}
    for i in ids:
        ms = [m.get(i, {}) for m in margins_by_track.values()]
        if ms and all(x.get("margin") is not None and x["margin"] > margin for x in ms) and \
                len({x.get("other") for x in ms}) == 1:
            out[i] = (speakers[i], ms[0]["other"])
    return out


# ---- summary ----------------------------------------------------------------------

def rates(flags, n_lines, issues=ISSUES):
    """{issue: (count, rate per line)} counting lines once per issue."""
    out = {}
    for k in issues:
        ids = {f.get("line") for f in flags if f["issue"] == k}
        n = len(ids) if ids != {None} else len([f for f in flags if f["issue"] == k])
        out[k] = (n, round(n / max(1, n_lines), 3))
    return out
