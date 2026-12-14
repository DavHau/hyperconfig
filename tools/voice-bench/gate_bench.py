"""The listener's real NoiseGate (device.py, real Silero) on recorded speech
(TTS WAVs) mixed into a bursty aircon-like room, then Sophon's engine turn
rule (gateway.py Sess.feed). Per case: does the turn end (seconds after the
speech) and how many of the speech's voiced frames the gate cut (pass: the turn ends and at most 3 % of them, 1 at least).
usage: gate_bench.py <dir with device.py> <wav dir>"""
import sys, wave
import numpy as np

sys.path.insert(0, sys.argv[1])
import device as d  # noqa: E402

SR, F = 16000, 320
rng = np.random.default_rng(1)


def room(sec, floor):
    n = max(1, int(sec * SR / F))
    env = floor * np.exp(rng.normal(0, 0.35, n))
    env = np.convolve(env, np.ones(5) / 5, mode="same")
    env[rng.random(n) < 0.08] *= 3.0
    return np.concatenate([rng.normal(0, e, F) for e in env])


def engine_release(x, speech_end_s):
    noise, in_utt, voiced, sil = 0.003, False, 0, 0
    for k in range(len(x) // F):
        r = float(np.sqrt(np.mean(x[k * F:(k + 1) * F] ** 2)))
        v = r > max(0.01, 4 * noise)
        if not in_utt:
            if v:
                voiced += 1
                if voiced >= 3:
                    in_utt, sil = True, 0
            else:
                voiced = 0
                noise = 0.98 * noise + 0.02 * min(r, 0.05)
            continue
        sil = 0 if v else sil + 20
        if sil >= 2000:
            t = (k + 1) * F / SR
            return round(t - speech_end_s, 2) if t > speech_end_s else "split"
    return None


def case(path, p90_target, floor):
    w = wave.open(path)
    s = np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float32) / 32768
    fr = np.sqrt((s[: len(s) // F * F].reshape(-1, F) ** 2).mean(1))
    s = s * (p90_target / np.percentile(fr[fr > fr.max() * 0.05], 90))
    pre, post = room(4, floor), room(5, floor)
    x = np.concatenate([pre, s + room(len(s) / SR + 0.05, floor)[: len(s)], post])
    g = d.NoiseGate()
    x = x[: len(x) // F * F]
    out = np.frombuffer(g.process(np.clip(x * 32768, -32768, 32767).astype("<i2").tobytes()), "<i2").astype(np.float32) / 32768
    lag = getattr(d.NoiseGate, "LOOKAHEAD", 0) * F  # the gate's delay line
    out = np.concatenate([out[lag:], np.zeros(lag, np.float32)])
    a, b = len(pre) // F, (len(pre) + len(s)) // F
    gin = np.sqrt((x[a * F:b * F].reshape(-1, F) ** 2).mean(1))
    gout = np.sqrt((out[a * F:b * F].reshape(-1, F) ** 2).mean(1))
    sv = fr[: b - a] * (p90_target / np.percentile(fr[fr > fr.max() * 0.05], 90))  # the speech's level as mixed
    # voiced = the speech's own level is in its top range AND not under the
    # room (speech buried in the room noise is no gate's to keep)
    vo = sv >= max(np.percentile(sv, 90) / 4, floor)
    cut = int(np.sum((gout[vo] / np.maximum(gin[vo], 1e-9)) < 0.5))
    between = np.sqrt((out[: len(pre) // F * F].reshape(-1, F) ** 2).mean(1))[25:]
    return engine_release(out, (len(pre) + len(s)) / SR), cut, int(vo.sum()), float(np.mean(between > 0.01))


ok = n = 0
for floor in (0.008, 0.018):
    for name, lvl in (("normal -18 dB", 0.125), ("soft -28 dB", 0.04), ("soft -33 dB", 0.022)):
        for wav in ("en-n0", "de-n0", "th-n0", "tomorrow-n0"):
            rel, cut, nv, leak = case(f"{sys.argv[2]}/{wav}.wav", lvl, floor)
            good = isinstance(rel, float) and cut <= max(1, nv * 0.03)
            ok += good
            n += 1
            print(f"room {floor} {name:14s} {wav:12s} turn ends {rel} s after speech, gate cut {cut}/{nv}, "
                  f"room frames over 0.01: {leak:.0%} {'OK' if good else 'FAIL'}")
print(f"{ok}/{n} OK")
