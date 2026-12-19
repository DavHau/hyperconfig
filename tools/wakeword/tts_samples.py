#!/usr/bin/env python3
"""Extra 'Okay Diggi' (or, with arg `hey`, 'Hey Diggi') speakers from vit's local TTS API (Kokoro EN, Supertonic DE/EN).

Writes 16 kHz mono wavs to <out>/<voice>__<n>.wav. Sequential requests with a
short pause: the same service answers Home Assistant.
"""
import io, json, sys, time, urllib.request, pathlib
import numpy as np, soundfile as sf
from scipy.signal import resample_poly
from math import gcd

API = "http://127.0.0.1:10201"
TEXTS = ["Okay Diggi", "Okay, Diggi", "Okeh Diggi", "Okay Diggi!", "Okay Diggi?", "Okay, Diggi."]
if sys.argv[2:3] == ["hey"]:
    TEXTS = ["Hey Diggi", "Hey, Diggi", "Hei Diggi", "Hey Diggi!", "Hey Diggy?", "Hey, Diggi."]
# Thai voices (`hey th`): Thai spellings; the last 4 Wayu voices stay out (bench_clips.py)
TH = ["เฮ ดิ๊กกี้", "เฮ้ ดิกกี้", "เฮ้ ดิ๊กกี้!", "เฮ ดิกกี้", "เฮ้, ดิ๊กกี้", "เฮย์ ดิ๊กกี้"]
TH_HELD = ["wayu_thai/f_young_clear", "wayu_thai/f_mid_warm", "wayu_thai/m_young_clear", "wayu_thai/f_elderly_soft"]
out = pathlib.Path(sys.argv[1]); out.mkdir(parents=True, exist_ok=True)
voices = json.load(urllib.request.urlopen(API + "/voices"))["languages"]
jobs = []
if sys.argv[3:] == ["th"]:
    for v in voices["th"]["voices"]:
        if v["id"] not in TH_HELD:
            jobs += [("th", v["id"], i, t) for i, t in enumerate(TH)]
for lang in (() if sys.argv[3:] == ["th"] else ("en", "de")):
    for v in voices[lang]["voices"]:
        if v["engine"] not in ("kokoro82", "supertonic"):
            continue
        for i, t in enumerate(TEXTS):
            jobs.append((lang, v["id"], i, t))
print(len(jobs), "requests", flush=True)
for lang, vid, i, t in jobs:
    p = out / f"{lang}_{vid.replace('/', '-')}__{i}.wav"
    if p.exists():
        continue
    req = urllib.request.Request(API + "/preview", method="POST",
                                 data=json.dumps({"lang": lang, "voice": vid, "text": t}).encode(),
                                 headers={"content-type": "application/json"})
    try:
        w, sr = sf.read(io.BytesIO(urllib.request.urlopen(req, timeout=60).read()), dtype="float32")
    except Exception as e:
        print("fail", vid, t, e, flush=True); continue
    if w.ndim > 1:
        w = w.mean(1)
    g = gcd(sr, 16000)
    w = resample_poly(w, 16000 // g, sr // g)
    # trim leading/trailing near-silence, keep 100 ms margin
    nz = np.flatnonzero(np.abs(w) > 0.01 * np.abs(w).max())
    if len(nz):
        w = w[max(0, nz[0] - 1600): nz[-1] + 1600]
    sf.write(p, (np.clip(w, -1, 1) * 32767).astype(np.int16), 16000)
    time.sleep(0.3)
print("tts-done", flush=True)
