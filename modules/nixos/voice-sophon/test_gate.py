"""The listener's speech gate with the REAL speech model (Silero via
pysilero-vad) on recorded speech (synthetic TTS clips in testdata/, EN and
TH), mixed into a bursty aircon-like room: soft speech must pass uncut and
the room between words must stay under Sophon's 0.01 floor
(tools/voice-bench/gate_bench.py is the wider version with Sophon's turn
rule)."""
import wave
from pathlib import Path

import numpy as np
import pytest
from pysilero_vad import SileroVoiceActivityDetector

import device as d

F = 320
HERE = Path(__file__).resolve().parent / "testdata"


def room(n, floor, rng):
    k = n // F + 1
    env = floor * np.exp(rng.normal(0, 0.35, k))
    env = np.convolve(env, np.ones(5) / 5, mode="same")
    env[rng.random(k) < 0.08] *= 3.0
    return np.concatenate([rng.normal(0, e, F) for e in env])[:n]


def frames_rms(x):
    x = x[: len(x) // F * F]
    return np.sqrt((x.reshape(-1, F) ** 2).mean(1))


@pytest.mark.parametrize("clip", ["en-question", "th-question"])
@pytest.mark.parametrize("level", [0.125, 0.04, 0.022])  # -18, -28, -33 dBFS (p90)
def test_real_speech_model_passes_soft_speech_and_holds_the_room(clip, level):
    rng = np.random.default_rng(3)
    w = wave.open(str(HERE / f"{clip}.wav"))
    s = np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float32) / 32768
    fr = frames_rms(s)
    s = s * (level / np.percentile(fr[fr > fr.max() * 0.05], 90))
    floor = 0.018
    pre = room(4 * 16000, floor, rng)
    x = np.concatenate([pre, s + room(len(s), floor, rng), room(2 * 16000, floor, rng)])
    x = x[: len(x) // F * F]
    g = d.NoiseGate(vad=SileroVoiceActivityDetector())
    out = np.frombuffer(g.process(np.clip(x * 32768, -32768, 32767).astype("<i2").tobytes()), "<i2")
    lag = d.NoiseGate.LOOKAHEAD * F
    out = np.concatenate([out[lag:], np.zeros(lag, np.int16)]).astype(np.float32) / 32768
    a, b = len(pre) // F, (len(pre) + len(s)) // F
    sv = frames_rms(s)[: b - a]
    gin, gout = frames_rms(x)[a:b], frames_rms(out)[a:b]
    voiced = sv >= max(np.percentile(sv, 90) / 4, floor)
    cut = int(np.sum(gout[voiced] / np.maximum(gin[voiced], 1e-9) < 0.5))
    assert cut <= max(1, int(voiced.sum() * 0.03)), (cut, int(voiced.sum()))
    between = frames_rms(out)[25:a - 5]  # the room before the speech, the line filled
    assert float(np.mean(between > 0.01)) < 0.02, float(np.mean(between > 0.01))
