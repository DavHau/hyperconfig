"""Synthetic faults for validating the detector without Dave: from a
clean dub track (the official German dub's vocals, or one of ours) make a
faulty copy with known faults at known lines, and the truth file the
`validate` command scores the audit's flags against.

  drop    the line's speech silenced                       -> missing
  swap    the line's speech replaced by another character's
          speech (gain matched, cut/padded to the slot)    -> tone / wrong-voice / speaker
  accent  the line re-synthesised from its German text with an
          English-only voice (Piper en_US, $DUB_BENCH_PIPER_EN), gain matched
                                                           -> accent

Pure placement logic here (numpy); the Piper call is a subprocess."""
import json
import os
import random
import subprocess
import tempfile

import numpy as np

from . import analysis as A

SR = 16000
FAULTS = ("drop", "swap", "accent")
EXPECT = {"drop": {A.MISSING}, "swap": {A.TONE, A.WRONG_VOICE, A.SPEAKER}, "accent": {A.ACCENT}}


def choose(lines, rows, n_per, seed=1, min_s=1.5, faults=FAULTS):
    """Lines for the faults: enough speech in the clean track, at least
    two lines apart from each other (a fault must not leak into the next
    fault's line). {fault: [ids]}."""
    rng = random.Random(seed)
    order = sorted(lines, key=lambda l: l["start"])
    pos = {l["id"]: k for k, l in enumerate(order)}
    cand = [l["id"] for l in order if (rows.get(l["id"]) or {}).get("speech_s", 0) >= min_s]
    rng.shuffle(cand)
    used, out = set(), {f: [] for f in faults}
    for f in faults:
        for i in cand:
            if len(out[f]) >= n_per:
                break
            if any(abs(pos[i] - pos[u]) < 2 for u in used):
                continue
            if f == "swap" and len({l["speaker"] for l in lines}) < 2:
                pass  # single speaker: swap in an unrelated voice (donor from another track) instead
            out[f].append(i)
            used.add(i)
    return out


def place(x, seg, s, e, fade=0.01):
    """x with [s, e) (samples) replaced by seg (cut or zero-padded),
    short fades at both ends."""
    y = x.copy()
    n = e - s
    a = np.zeros(n, np.float32)
    a[:min(n, len(seg))] = seg[:n]
    f = min(n // 2, int(fade * SR))
    if f:
        a[:f] *= np.linspace(0, 1, f, dtype=np.float32)
        a[-f:] *= np.linspace(1, 0, f, dtype=np.float32)
    y[s:e] = a
    return y


def gain_to(seg, target_db):
    cur = A.rms_db(seg)
    return (seg * (10 ** ((target_db - cur) / 20))).astype(np.float32) if cur > -100 else seg


def piper(text, model, out_wav):
    exe = os.environ.get("DUB_BENCH_PIPER", "piper")
    subprocess.run([exe, "--model", model, "--output_file", out_wav], input=text.encode(), check=True,
                   capture_output=True, timeout=120)


def inject(clean_path, lines, rows, speech, out_dir, n_per=4, seed=1, piper_en=None, donor=None, faults=FAULTS):
    """Write <out_dir>/faulty.flac (16 kHz) and truth.json."""
    import soundfile as sf
    from .features import load16
    x = load16(clean_path)
    by = {l["id"]: l for l in lines}
    win = A.line_windows(lines, len(x) / SR)
    if "accent" in faults and not piper_en:
        faults = tuple(f for f in faults if f != "accent")
    pick = choose(lines, rows, n_per, seed, faults=faults)
    truth = []
    rng = random.Random(seed + 7)
    dx = load16(donor) if donor else None
    for f, ids in pick.items():
        for i in ids:
            lo, hi = win[i]
            iv = A.speech_in(speech, lo, hi)
            if not iv:
                continue
            s, e = int(iv[0][0] * SR), int(iv[-1][1] * SR)
            lvl = A.rms_db(x[s:e])
            if f == "drop":
                x = place(x, np.zeros(0, np.float32), s, e)
            elif f == "swap":
                others = [l for l in lines if l["speaker"] != by[i]["speaker"]
                          and (rows.get(l["id"]) or {}).get("speech_s", 0) >= 1.0]
                if others:
                    d = rng.choice(others)
                    div = A.speech_in(speech, *win[d["id"]])
                    seg = np.concatenate([x[int(a * SR):int(b * SR)] for a, b in div])
                    src = f"line {d['id']} ({d['speaker']})"
                elif dx is not None:
                    st = rng.randrange(0, max(1, len(dx) - (e - s)))
                    seg, src = dx[st:st + (e - s)], f"donor {os.path.basename(donor)} @{st / SR:.1f}s"
                else:
                    continue
                x = place(x, gain_to(seg, lvl), s, e)
            elif f == "accent":
                text = by[i].get("final_text") or by[i].get("text") or ""
                if not text.strip():
                    continue
                with tempfile.TemporaryDirectory() as td:
                    w = os.path.join(td, "a.wav")
                    piper(text, piper_en, w)
                    seg, sr = sf.read(w, dtype="float32", always_2d=True)
                    seg = seg.mean(1)
                    if sr != SR:
                        import librosa
                        seg = librosa.resample(seg, orig_sr=sr, target_sr=SR)
                n = max(e - s, min(len(seg), int((hi - lo) * SR)))
                e = min(len(x), s + n)
                src = f"piper {os.path.basename(piper_en)}: {text[:60]}"
                x = place(x, gain_to(seg, lvl), s, e)
            truth.append(dict(fault=f, line=i, start=round(s / SR, 3), end=round(e / SR, 3), speaker=by[i]["speaker"],
                              expect=sorted(EXPECT[f]), src=locals().get("src", "")))
    os.makedirs(out_dir, exist_ok=True)
    sf.write(os.path.join(out_dir, "faulty.flac"), x, SR)
    with open(os.path.join(out_dir, "truth.json"), "w") as fh:
        json.dump(dict(clean=os.path.abspath(clean_path), faults=truth), fh, indent=1)
    return truth


def recall(truth, flags, tol=0.5):
    """Per fault type: injected faults found (a flag of an expected issue
    on the line or within tol s of its span), and the flags on clean
    lines (false alarms). {fault: (found, n)}, extra flags list."""
    res = {}
    hit_flags = set()
    for t in truth:
        ok = False
        for k, f in enumerate(flags):
            if f["issue"] in t["expect"] and (f.get("line") == t["line"] or
                                              (f["start"] <= t["end"] + tol and f["end"] >= t["start"] - tol)):
                ok = True
                hit_flags.add(k)
        c = res.setdefault(t["fault"], [0, 0])
        c[0] += ok
        c[1] += 1
    faulty_lines = {t["line"] for t in truth}
    extra = [f for k, f in enumerate(flags) if k not in hit_flags and f.get("line") not in faulty_lines
             and f["issue"] != "missing-minor"]
    return {k: tuple(v) for k, v in res.items()}, extra
