#!/usr/bin/env python3
"""Offline wake word bench in noise, run the way the Voice PE runs micro_wake_word.

  wake_bench.py detect <out.json> <clips_dir> <movie audio>... [--quick]
  wake_bench.py fa <out.json> <features mmap dir>... [--audio <wav dir>...]

Same chain as the device (ESPHome 2026.11 micro_wake_word): the TFLite micro
frontend (pymicro-features: 30 ms window, 10 ms step, 40 channels, noise
reduction + PCAN, the same C code), features quantized with the firmware's
integer formula, the int8 streaming model invoked every 3 features, detection
= sum of the last <window> uint8 outputs > cutoff * window, and after a
detection the firmware's reset (window zeroed, ~100 feature slices ignored).
The VAD model (cutoff 0.3, as in the realtime package) gates detections.
Every trial is ONE continuous stream (frontend and model state carry over):
4 s of the room's background, then optionally 1-5 s of someone else talking,
then the wake phrase, then 1.5 s; the background runs through all of it.

detect: recall per condition (background kind x SNR, preceding talk) for each
model and a list of cutoffs. fa: false accepts per hour on long recordings
(microWakeWord's dinner-party feature sets: DiPCo / CHiME-6 far-field
chatter, fed as features; or wav dirs, fed through the frontend).
"""
import glob, json, os, sys, random, zlib
import numpy as np, soundfile as sf
from ai_edge_litert.interpreter import Interpreter
from pymicro_features import MicroFrontend

SR = 16000
MODELS = json.loads(os.environ.get("WB_MODELS", "{}"))  # name -> {path, window, cutoffs:[u8...]}
VAD = os.environ.get("WB_VAD")  # vad.tflite (cutoff 0.3 = 76, window 5)
VAD_CUT, VAD_WIN = 76, 5
IGNORE = 100  # MIN_SLICES_BEFORE_DETECTION (features)


def frontend(x):
    """float audio -> uint16-like frontend values (as the firmware sees them)."""
    fe = MicroFrontend(); out = []
    b = (np.clip(x, -1, 1) * 32767).astype("<i2").tobytes()
    i = 0
    while i + 320 <= len(b):
        r = fe.process_samples(b[i:i + 320]); i += r.samples_read * 2
        if r.features:
            out.append(r.features)
    # pymicro_features returns value / 25.6
    return np.rint(np.array(out, dtype=np.float64) * 25.6).astype(np.int32)


def quant(f):
    """The firmware's int8 input: ((f * 256) + 333) / 666 - 128 in integer math."""
    v = (f.astype(np.int64) * 256 + 333) // 666 - 128
    return np.clip(v, -128, 127).astype(np.int8)


class Model:
    def __init__(s, path):
        s.it = Interpreter(model_path=path); s.it.allocate_tensors()
        s.inp = s.it.get_input_details()[0]; s.out = s.it.get_output_details()[0]
        s.stride = s.inp["shape"][1]

    def probs(s, q):
        """uint8 output per inference over int8 features q (n, 40); fresh state."""
        s.it.reset_all_variables()
        n = len(q) // s.stride; p = np.zeros(n, np.int32)
        for j in range(n):
            s.it.set_tensor(s.inp["index"], q[j * s.stride:(j + 1) * s.stride][None]); s.it.invoke()
            p[j] = int(s.it.get_tensor(s.out["index"])[0][0])
        return p


def detect(p, cutoff, win, vad=None, start=0):
    """Firmware detection over a uint8 sequence; returns inference indices of accepts."""
    hist = np.zeros(win, np.int64); k = -1; ign = -IGNORE; hits = []; blocked = 0
    vh = np.zeros(VAD_WIN, np.int64); vk = -1
    for j in range(len(p)):
        k = (k + 1) % win; hist[k] = p[j]
        if vad is not None:
            vk = (vk + 1) % VAD_WIN; vh[vk] = vad[j]
        if p[j] < cutoff:
            ign = min(ign + 3, 0)
        if ign < 0 or j < start:
            continue
        if hist.sum() > cutoff * win:
            if vad is not None and not vh.sum() > VAD_CUT * VAD_WIN:
                blocked += 1; continue
            hits.append(j); hist[:] = 0; ign = -IGNORE
    return hits, blocked


def load(p):
    x, sr = sf.read(p, dtype="float32", always_2d=True)
    x = x.mean(1)
    if sr != SR:
        from scipy.signal import resample_poly
        from math import gcd
        g = gcd(sr, SR); x = resample_poly(x, SR // g, sr // g).astype(np.float32)
    return x


def active_rms(x):
    f = x[: len(x) // 160 * 160].reshape(-1, 160)
    e = np.sqrt((f ** 2).mean(1) + 1e-12)
    m = e > e.max() * 0.1
    return float(np.sqrt((e[m] ** 2).mean())) if m.any() else 1e-6


def db(x):
    return 10 ** (x / 20)


class Room:
    """Background sources: babble from TTS talk clips, a TV (movie mix), pink floor."""

    def __init__(s, talk, movies, rirs, rng):
        s.talk, s.rng, s.rirs = talk, rng, rirs
        s.movies = [load(m) for m in movies]

    def talk_stream(s, n, avoid=""):
        out = np.zeros(0, np.float32)
        while len(out) < n:
            pool = [t for t in s.talk if avoid not in t[0]] if avoid else s.talk
            c = pool[s.rng.integers(len(pool))][1]
            c = c / active_rms(c)
            out = np.concatenate([out, c, np.zeros(int(s.rng.uniform(0.1, 0.6) * SR), np.float32)])
        o = s.rng.integers(0, max(1, len(out) - n))
        return out[o:o + n]

    def babble(s, n, voices=4):
        x = sum(s.reverb(s.talk_stream(n)) for _ in range(voices))
        return x / (np.sqrt((x ** 2).mean()) + 1e-9)

    def tv(s, n):
        m = s.movies[s.rng.integers(len(s.movies))]
        o = s.rng.integers(0, len(m) - n - 1)
        x = m[o:o + n].copy()
        return x / (np.sqrt((x ** 2).mean()) + 1e-9)

    def reverb(s, x):
        if not s.rirs:
            return x
        h = s.rirs[s.rng.integers(len(s.rirs))]
        from scipy.signal import fftconvolve
        y = fftconvolve(x, h)[: len(x)]
        return (y * (np.sqrt((x ** 2).mean()) / (np.sqrt((y ** 2).mean()) + 1e-9))).astype(np.float32)

    def floor(s, n, level_db=-66):
        from scipy.signal import lfilter
        w = s.rng.standard_normal(n).astype(np.float32)
        y = lfilter([0.05], [1, -0.95], w).astype(np.float32)  # pink-ish room floor
        return y / (np.sqrt((y ** 2).mean()) + 1e-9) * db(level_db)


def trial(room, wake, cond, rng):
    """One stream; returns audio, wake start/end sample."""
    lvl = db(cond.get("level", -26))
    w = wake / active_rms(wake) * lvl
    if cond.get("far"):
        w = room.reverb(w)
    lead = int(4.0 * SR)
    pre = np.zeros(0, np.float32)
    if cond.get("pre"):
        n = int(rng.uniform(*cond["pre"]) * SR)
        pre = room.reverb(room.talk_stream(n)) * lvl * db(cond.get("pre_db", 0))
        pre = np.concatenate([pre, np.zeros(int(rng.uniform(0.15, 0.5) * SR), np.float32)])
    tail = int(1.5 * SR)
    n = lead + len(pre) + len(w) + tail
    x = room.floor(n)
    s0 = lead + len(pre)
    x[lead:lead + len(pre)] += pre
    x[s0:s0 + len(w)] += w
    if cond.get("bg"):
        bg = room.babble(n) if cond["bg"] == "babble" else room.tv(n)
        x += bg * lvl * db(-cond["snr"])
    return x, s0, s0 + len(w)


CONDS = [{"name": "clean"},
         {"name": "soft clean (-38 dBFS)", "level": -38},
         {"name": "far clean (reverb)", "far": 1}]
for bg in ("babble", "tv"):
    for snr in (20, 10, 5, 0):
        CONDS.append({"name": f"{bg} {snr} dB", "bg": bg, "snr": snr})
CONDS += [
    {"name": "after talk 1-5 s (same level)", "pre": (1, 5), "pre_db": 0},
    {"name": "after talk 1-5 s (-6 dB)", "pre": (1, 5), "pre_db": -6},
    {"name": "after talk 1-5 s (+6 dB, louder)", "pre": (1, 5), "pre_db": 6},
    {"name": "after talk + babble 10 dB", "pre": (1, 5), "pre_db": 0, "bg": "babble", "snr": 10},
    {"name": "far + babble 10 dB", "far": 1, "bg": "babble", "snr": 10},
    {"name": "far + tv 10 dB", "far": 1, "bg": "tv", "snr": 10},
    {"name": "soft + babble 10 dB", "level": -38, "bg": "babble", "snr": 10},
]


def run_detect(out, clips, movies, quick=False):
    rng = np.random.default_rng(7)
    talk = [(os.path.basename(f), load(f)) for f in sorted(glob.glob(f"{clips}/talk/*.wav"))]
    rirs = [load(f) for f in sorted(glob.glob(os.environ.get("WB_RIRS", "/nonexistent") + "/*.wav"))]
    rirs = [h / (np.abs(h).max() + 1e-9) for h in rirs]
    room = Room(talk, movies, rirs, rng)
    models = {k: (Model(v["path"]), v) for k, v in MODELS.items()}
    vad = Model(VAD) if VAD else None
    sets = json.loads(os.environ.get("WB_SETS", "{}"))  # set name -> [dirs]; model name -> set
    res = {}
    for mname, (m, spec) in models.items():
        files = []
        for d in sets[spec["set"]]:
            files += sorted(glob.glob(f"{d}/*.wav"))
        if quick:
            files = files[::4]
        wakes = [(f, load(f)) for f in files]
        for c in CONDS:
            reps = int(c.get("reps", 1))
            hits = {cu: 0 for cu in spec["cutoffs"]}; early = {cu: 0 for cu in spec["cutoffs"]}; blk = 0; n = 0
            peaks = []; per = []
            for f, wv in wakes:
                for _ in range(reps):
                    # same trial for every model: seed from (condition, clip, rep) only
                    seed = zlib.crc32(f"{c['name']}|{os.path.basename(f)}|{_}".encode())
                    room.rng = tr = np.random.default_rng(seed)
                    x, s0, s1 = trial(room, wv, c, tr)
                    q = quant(frontend(x))
                    p = m.probs(q)
                    vp = vad.probs(q) if vad else None
                    a = s0 // 160 // m.stride; b = (s1 + SR) // 160 // m.stride
                    sw = np.convolve(p, np.ones(spec["window"], int), "full")[: len(p)] / spec["window"]
                    peaks.append(float(sw[a:b].max()) / 255)
                    got = []
                    for cu in spec["cutoffs"]:
                        h, bl = detect(p, cu, spec["window"], vp, start=0)
                        if any(a <= j <= b for j in h):
                            hits[cu] += 1; got.append(cu)
                        if any(j < a for j in h):
                            early[cu] += 1
                        blk += bl
                    per.append([os.path.relpath(f, os.path.dirname(os.path.dirname(f))), peaks[-1], got])
                    n += 1
            res.setdefault(mname, {})[c["name"]] = {
                "n": n, "recall": {str(cu): hits[cu] / n for cu in spec["cutoffs"]},
                "early_fa": {str(cu): early[cu] for cu in spec["cutoffs"]},
                "vad_blocked": blk, "peak_median": float(np.median(peaks)), "per": per}
            print(mname, c["name"], n, {cu: f"{hits[cu]/n:.2f}" for cu in spec["cutoffs"]},
                  "peak~%.2f" % np.median(peaks), flush=True)
    json.dump(res, open(out, "w"), indent=1)


def run_fa(out, feat_dirs, audio_dirs):
    from mmap_ninja.ragged import RaggedMmap
    models = {k: (Model(v["path"]), v) for k, v in MODELS.items()}
    vad = Model(VAD) if VAD else None
    streams = []
    for d in feat_dirs:
        r = RaggedMmap(d)
        streams += [(d, np.asarray(r[i]).astype(np.int32)) for i in range(len(r))]
    for d in audio_dirs:
        for f in sorted(glob.glob(f"{d}/**/*.wav", recursive=True)):
            streams.append((d, frontend(load(f))))
    res = {}
    by_src = {}
    for src, f in streams:
        by_src.setdefault(src, []).append(f)
    for src, fs in by_src.items():
        hours = sum(len(f) for f in fs) / 100 / 3600
        for mname, (m, spec) in models.items():
            fa = {cu: 0 for cu in spec["cutoffs"]}
            for f in fs:
                q = quant(f); p = m.probs(q); vp = vad.probs(q) if vad else None
                for cu in spec["cutoffs"]:
                    fa[cu] += len(detect(p, cu, spec["window"], vp)[0])
            res.setdefault(mname, {})[src] = {"hours": hours, "fa_per_h": {str(cu): fa[cu] / hours for cu in spec["cutoffs"]},
                                              "fa": {str(cu): fa[cu] for cu in spec["cutoffs"]}}
            print(mname, os.path.basename(src.rstrip("/")), f"{hours:.2f} h",
                  {cu: f"{fa[cu]}" for cu in spec["cutoffs"]}, flush=True)
    json.dump(res, open(out, "w"), indent=1)


if __name__ == "__main__":
    mode, out = sys.argv[1], sys.argv[2]
    rest = [a for a in sys.argv[3:] if not a.startswith("--")]
    if mode == "detect":
        run_detect(out, rest[0], rest[1:], quick="--quick" in sys.argv)
    else:
        i = sys.argv.index("--audio") if "--audio" in sys.argv else len(sys.argv)
        run_fa(out, [a for a in sys.argv[3:i] if not a.startswith("--")], sys.argv[i + 1:])
