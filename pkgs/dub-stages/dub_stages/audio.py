"""Small audio helpers shared by the GPU steps (numpy + soundfile + soxr
via librosa; the rubberband CLI for time stretching)."""
import os
import subprocess
import tempfile

import numpy as np
import soundfile as sf

RUBBERBAND = os.environ.get("DUB_RUBBERBAND", "rubberband")


def read_mono(path, start=None, end=None):
    """(mono float32, sr); start/end in seconds."""
    with sf.SoundFile(path) as f:
        sr = f.samplerate
        if start is not None:
            f.seek(int(start * sr))
        n = -1 if end is None else max(0, int((end - (start or 0)) * sr))
        x = f.read(n, dtype="float32", always_2d=True)
    return x.mean(1), sr


def resample(a, sr, to):
    if sr == to:
        return a.astype(np.float32)
    import librosa
    return librosa.resample(a.astype(np.float32), orig_sr=sr, target_sr=to).astype(np.float32)


def write_atomic(path, a, sr, subtype=None):
    tmp = path + ".part.wav" if path.endswith(".wav") else path + ".part.flac"
    sf.write(tmp, a, sr, subtype=subtype)
    os.replace(tmp, path)


def trim(a, sr, top_db=40):
    """Leading/trailing silence off (20 ms / 30 ms margins)."""
    if len(a) == 0:
        return a
    import librosa
    idx = librosa.effects.split(a, top_db=top_db, frame_length=1024, hop_length=256)
    if len(idx) == 0:
        return a
    return a[max(0, idx[0][0] - int(0.02 * sr)):min(len(a), idx[-1][1] + int(0.03 * sr))]


def stretch(a, sr, factor):
    """Tempo change by `factor` (>1 faster), pitch kept (rubberband R3)."""
    if abs(factor - 1) < 0.02:
        return a
    with tempfile.TemporaryDirectory() as d:
        i, o = os.path.join(d, "i.wav"), os.path.join(d, "o.wav")
        sf.write(i, a, sr, subtype="FLOAT")
        subprocess.run([RUBBERBAND, "-q", "-3", "-T", f"{factor:.4f}", i, o], check=True, capture_output=True,
                       timeout=300)
        y, _ = sf.read(o, dtype="float32")
    return y if y.ndim == 1 else y.mean(1)


def rms(a):
    return float(np.sqrt(np.mean(np.square(a, dtype=np.float64)) + 1e-12)) if len(a) else 0.0
