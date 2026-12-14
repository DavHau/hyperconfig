"""TTS clips (24 kHz) -> the audio bench's mic WAVs (16 kHz mono PCM16):
the speech scaled to the level a talker reaches the Voice PE (p90 -18 dBFS,
'n'), soft (-28 dBFS, 's'), with a bursty aircon-like room underneath (floor
0.018 rms) and 0.6 s of room before/after. The listener-side room noise in
device_bench (ROOM) stays 0: it is in the clip, non-stationary."""
import sys, wave
import numpy as np

src, dst = sys.argv[1], sys.argv[2]
rng = np.random.default_rng(7)
F, SR = 320, 16000


def room(n, floor=0.018):
    k = max(1, n // F + 1)
    env = floor * np.exp(rng.normal(0, 0.35, k))
    env = np.convolve(env, np.ones(5) / 5, mode="same")
    env[rng.random(k) < 0.08] *= 3.0
    return np.concatenate([rng.normal(0, e, F) for e in env])[:n]


import os
for f in sorted(os.listdir(src)):
    if not f.endswith(".raw"):
        continue
    w = wave.open(os.path.join(src, f))
    x = np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float32) / 32768
    r = w.getframerate()
    x = np.interp(np.linspace(0, len(x) - 1, int(len(x) * SR / r)), np.arange(len(x)), x)
    fr = np.sqrt((x[: len(x) // F * F].reshape(-1, F) ** 2).mean(1))
    p90 = np.percentile(fr[fr > fr.max() * 0.05], 90)
    for tag, lvl in (("n", 0.125), ("s", 0.04)):
        s = x * (lvl / p90)
        pad = int(0.6 * SR)
        y = np.concatenate([np.zeros(pad), s, np.zeros(pad)])
        y = y + room(len(y))
        out = os.path.join(dst, f[:-4] + f"-{tag}.wav")
        o = wave.open(out, "w")
        o.setnchannels(1); o.setsampwidth(2); o.setframerate(SR)
        o.writeframes(np.clip(y * 32768, -32768, 32767).astype("<i2").tobytes())
        o.close()
        print(out, round(len(y) / SR, 2), "s")
