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

# Room talk (talk-de.raw: ~10 s of two people talking German, 2026-12-15
# 14:53): talk-de-n.wav at the normal level (device_bench's ~N: scales it
# under the waker), and en-on-f.wav = "turn on the aircon" at Dave's level
# at the device (p90 -13 dBFS) with that talk 20 dB under it (0.022 rms:
# over Sophon's 0.01 end-of-turn floor, under the gate's waker-relative
# one) right after and on for ~40 s with 0.25 s pauses (14:42-like: far
# talk kept Sophon's turn open and the request went unanswered).
if os.path.exists(os.path.join(src, "talk-de.raw")) and os.path.exists(os.path.join(src, "en-on.raw")):
    def norm(name, lvl):
        w = wave.open(os.path.join(src, name))
        x = np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float32) / 32768
        x = np.interp(np.linspace(0, len(x) - 1, int(len(x) * SR / w.getframerate())), np.arange(len(x)), x)
        fr = np.sqrt((x[: len(x) // F * F].reshape(-1, F) ** 2).mean(1))
        return x * (lvl / np.percentile(fr[fr > fr.max() * 0.05], 90))
    pad = np.zeros(int(0.6 * SR))
    talk = norm("talk-de.raw", 0.125)
    cmd = norm("en-on.raw", 0.22)
    # en-on-o.wav: the same request, then that talk AT the waker's level
    # (14:53: the AGC lifted far talk to -12 dBFS, Dave -10): only the
    # speaker gate (device.py -> speaker.py) can keep it from Sophon
    for name, y in (("talk-de-n.wav", np.concatenate([pad, talk, pad])),
                    ("en-on-f.wav", np.concatenate([pad, cmd, np.zeros(int(0.25 * SR))]
                                                    + [talk * (0.022 / 0.125), np.zeros(int(0.25 * SR))] * 3 + [pad])),
                    ("en-on-o.wav", np.concatenate([pad, cmd, np.zeros(int(0.4 * SR))]
                                                    + [talk * (0.22 / 0.125), np.zeros(int(0.4 * SR))] * 2 + [pad]))):
        y = y + room(len(y))
        o = wave.open(os.path.join(dst, name), "w")
        o.setnchannels(1); o.setsampwidth(2); o.setframerate(SR)
        o.writeframes(np.clip(y * 32768, -32768, 32767).astype("<i2").tobytes())
        o.close()
        print(os.path.join(dst, name), round(len(y) / SR, 2), "s")
