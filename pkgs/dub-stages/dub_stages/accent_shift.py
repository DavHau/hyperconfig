"""Accent shift of Confucius4's T2S condition (recipe S, docs/ai-dubbing.md "Accent").

Recipe N takes a line's delivery from the line's own ENGLISH clip: its w2v-BERT features are pooled by the T2S
speaker encoder into one condition vector, and that vector carries the clip's language (English pronunciation
habits) as well as its energy and emotion. Measured on the Batman reference scene: replacing only that prompt by a
native German clip brings Gordon's accent-judge median from 0.50 to 0.38 (official dub 0.36), replacing the voice
(style vector, reference mel) changes nothing. The shift keeps the line's own prompt and moves its condition by the
difference between native target-language speech and English film speech:

    shift = mean cond(native German speech) - mean cond(English film dialogue)

both means over many speakers, so the direction is language, not anyone's voice or delivery. The vector ships with
the package (accent_shift_<lang>.npy, float32, 1280 values; built by build() from Common Voice German natives, CC0,
and the English dialogue of the bench's reference films; no audio is recoverable from a mean)."""
import os

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))


def path(lang):
    return os.path.join(HERE, f"accent_shift_{lang}.npy")


def digest(lang):
    """Short hash of the vector file (take keys, so a new vector never reuses old takes)."""
    import hashlib
    with open(path(lang), "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()[:8]


def vector(lang):
    """The shift for target language `lang` (numpy float32 [1280]) or None."""
    p = path(lang)
    if not os.path.exists(p):
        return None
    v = np.load(p).astype(np.float32).reshape(-1)
    if not np.all(np.isfinite(v)):
        raise ValueError(f"{p}: non-finite values")
    return v


def mean_condition(model, clips):
    """Mean T2S condition vector (numpy) of audio files `clips` under c4tts.C4 `model`."""
    acc, n = None, 0
    for c in clips:
        v = np.asarray(model.condition(model.semantic(c)).reshape(-1).cpu().numpy(), np.float64)
        acc = v if acc is None else acc + v
        n += 1
    if acc is None:
        raise ValueError("no clips")
    return acc / n, n


def build(model, target_clips, english_clips):
    """shift = mean cond(target) - mean cond(English), float32."""
    t, _ = mean_condition(model, target_clips)
    e, _ = mean_condition(model, english_clips)
    return (t - e).astype(np.float32)
