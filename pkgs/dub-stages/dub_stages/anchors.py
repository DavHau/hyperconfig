"""Per-character voice anchors (recipe A, ./stage.py k_voice): one clean
reference clip per character, used for every line of that character
instead of the line's own clip.

Built once per job, from the whole film in the `transcribe` stage (where
the speaker embeddings exist: lines far from their character's centroid,
i.e. likely mis-attributed, are avoided), or from the first voice chunk
a character appears in for jobs transcribed before anchors existed.
Stored under <job cache>/anchors/: index.json {speaker: {n, src, lines,
dur, text}} and <n>.wav (48 kHz mono); the target-language anchor of the
two-step recipe is added by the voice stage as <n>.<lang>.wav.
File names are numbers, never speaker names (input)."""
import json
import os

import numpy as np

from . import audio, plan

HOP = 0.02


def jload(p, default=None):
    try:
        with open(p) as f:
            return json.load(f)
    except FileNotFoundError:
        return default


def jsave(p, obj):
    tmp = p + ".part"
    with open(tmp, "w") as f:
        json.dump(obj, f, ensure_ascii=False)
    os.replace(tmp, p)


def db(x):
    return 20 * np.log10(max(1e-7, float(x)))


def stats(a, sr):
    """{rms_db, floor_db}: speech loudness and the stem's floor (10th
    percentile of 20 ms frame levels: pauses between words; music or
    effects left in the vocals stem raise it)."""
    n = int(HOP * sr)
    k = len(a) // n
    if k < 3:
        return dict(rms_db=db(audio.rms(a)), floor_db=db(audio.rms(a)))
    fr = np.sqrt((a[:k * n].reshape(k, n).astype(np.float64) ** 2).mean(1) + 1e-12)
    return dict(rms_db=round(db(audio.rms(a)), 2), floor_db=round(db(np.percentile(fr, 10)), 2))


def candidates(lines, read, centrality=None):
    """Anchor candidates per speaker: {speaker: [{key, start, end, dur,
    rms_db, floor_db, central, text}]}. `read(start, end)` -> (mono, sr);
    `centrality` {line index: percentile 0..1 of its similarity to the
    character's centroid}."""
    out = {}
    for i, l in enumerate(lines):
        d = float(l["end"]) - float(l["start"])
        if d < 0.5:
            continue
        a, sr = read(float(l["start"]), float(l["end"]))
        c = dict(key=i, start=float(l["start"]), end=float(l["end"]), dur=round(d, 3),
                 text=l.get("source") or l.get("text") or "", **stats(a, sr))
        if centrality is not None:
            c["central"] = centrality.get(i, 0.5)
        out.setdefault(l.get("speaker") or "?", []).append(c)
    return out


def centrality(lines, X, idx):
    """Percentile rank (0..1) of each embedded line's cosine similarity to
    its speaker's mean embedding. X rows belong to line indices `idx`."""
    by = {}
    for r, i in enumerate(idx):
        by.setdefault(lines[i].get("speaker"), []).append((i, r))
    out = {}
    for _, members in by.items():
        M = np.stack([X[r] for _, r in members])
        M = M / (np.linalg.norm(M, axis=1, keepdims=True) + 1e-9)
        mu = M.mean(0)
        mu /= np.linalg.norm(mu) + 1e-9
        s = M @ mu
        order = s.argsort().argsort()
        for (i, _), o in zip(members, order):
            out[i] = float(o) / max(1, len(members) - 1) if len(members) > 1 else 1.0
    return out


def render(chosen, read, path):
    """Concatenate the chosen segments (time order, 0.25 s gaps, peak
    normalised) into `path`; returns the transcript."""
    parts, sr = [], 48000
    for c in sorted(chosen, key=lambda c: c["start"]):
        s0 = max(0.0, c["start"] - 0.08)
        e0 = c["end"] + 0.12  # chosen lines are at most ANCHOR_SEG_MAX long
        a, sr = read(s0, e0)
        parts += [a, np.zeros(int(0.25 * sr), np.float32)]
    a = np.concatenate(parts[:-1]).astype(np.float32) if parts else np.zeros(sr, np.float32)
    a = a / max(1e-4, float(np.abs(a).max())) * 0.9
    audio.write_atomic(path, a, sr)
    return " ".join(c["text"] for c in sorted(chosen, key=lambda c: c["start"])).strip()


def build(lines, read, adir, centrality_map=None, only=None, src="film", min_total=0.0):
    """Anchors for every speaker (or those in `only`) without one yet.
    A speaker whose material totals less than `min_total` s is skipped
    (the caller falls back to per-line references for now)."""
    os.makedirs(adir, exist_ok=True)
    ip = os.path.join(adir, "index.json")
    idx = jload(ip, {})
    cands = candidates(lines, read, centrality_map)
    changed = False
    for spk, cs in sorted(cands.items()):
        if spk in idx or (only is not None and spk not in only):
            continue
        chosen = plan.anchor_pick(cs)
        tot = plan.anchor_total(chosen)
        if not chosen or tot < min_total:
            continue
        n = max([v["n"] for v in idx.values()] + [-1]) + 1
        text = render(chosen, read, os.path.join(adir, f"{n}.wav"))
        idx[spk] = dict(n=n, src=src, lines=[c["key"] for c in chosen], dur=round(tot, 2), text=text)
        changed = True
    if changed:
        jsave(ip, idx)
    return idx


def reader(path):
    """read(start, end) over a (possibly huge) audio file, mono; a span
    beyond the end reads as silence."""
    import soundfile as sf
    with sf.SoundFile(path) as f:
        sr, n = f.samplerate, f.frames

    def read(s, e):
        s = min(max(0.0, s), n / sr)
        e = min(max(s, e), n / sr)
        if e - s < 1.0 / sr:
            return np.zeros(int(sr * 0.01), np.float32), sr
        return audio.read_mono(path, s, e)
    return read


def array_reader(a, sr):
    """read(start, end) over an in-memory mono signal."""
    def read(s, e):
        return a[int(max(0.0, s) * sr):int(e * sr)], sr
    return read
