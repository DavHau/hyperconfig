"""The echo remover (aec.py) on recorded speech (testdata: a Thai clip as
Sophon's reply, an English one as the user): the reply's echo at an
unknown, moving delay comes out under Sophon's 0.01 speech floor, the user
talking over it passes, and nothing changes while no reply plays.
(tools/voice-bench/aec_bench.py is the wider version with recorded replies,
room noise events and Sophon's turn rule.)"""
import wave
from pathlib import Path

import numpy as np

import aec

SR, F = 16000, 320
HERE = Path(__file__).resolve().parent / "testdata"


def clip(name, level, reps=1):
    """A recorded clip (16 kHz) at p90 `level`, `reps` times in a row."""
    w = wave.open(str(HERE / f"{name}.wav"))
    x = np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float32) / 32768
    if w.getframerate() != SR:
        r = w.getframerate()
        x = np.interp(np.arange(int(len(x) * SR / r)) * r / SR, np.arange(len(x)), x).astype(np.float32)
    x = np.tile(x, reps)
    fr = np.sqrt((x[: len(x) // F * F].reshape(-1, F) ** 2).mean(1))
    return x * (level / np.percentile(fr[fr > fr.max() * 0.05], 90))


def voice(n, rng, level):
    """Speech-like noise: white noise under a 4 Hz syllable envelope."""
    env = (np.sin(np.arange(n) / SR * 2 * np.pi * 4) > -0.3).astype(np.float32)
    x = rng.normal(0, 1, n).astype(np.float32) * env
    x = np.convolve(x, np.ones(4) / 4, mode="same")  # a little low-pass
    fr = np.sqrt((x[: n // F * F].reshape(-1, F) ** 2).mean(1))
    return x * (level / np.percentile(fr[fr > 0], 90))


def frames(x):
    x = x[: len(x) // F * F]
    return np.sqrt((x.reshape(-1, F) ** 2).mean(1))


def run(rem, mic, t0=0.0):
    pcm = np.clip(mic * 32768, -32768, 32767).astype("<i2")
    out = b""
    for i in range(0, len(pcm) // 256 * 256, 256):  # the device's 16 ms frames
        out += rem.process(pcm[i:i + 256].tobytes(), t0 + (i + 256) / SR)
    return np.frombuffer(out, "<i2").astype(np.float32) / 32768


def reply(rng, seconds):
    """Sophon's reply: the Thai clip repeated, at 16 kHz and as the 24 kHz
    PCM16 the device gets."""
    r = clip("th-question", 0.15, reps=4)[: int(seconds * SR)]
    r24 = np.interp(np.arange(int(len(r) * 1.5)) / 1.5, np.arange(len(r)), r)
    return r, np.clip(r24 * 32768, -32768, 32767).astype("<i2").tobytes()


def echo_path(r, n, delay, gain, shift_at=None, shift=0.0):
    d = np.full(n, delay)
    if shift_at is not None:
        d[int(shift_at * SR):] += shift
    y = np.interp(np.arange(n) - d * SR, np.arange(len(r)), r, left=0, right=0)
    h = np.exp(-np.arange(1600) / 300.0) * np.random.default_rng(5).normal(0, 1, 1600)
    h = h / np.sqrt((h ** 2).sum()) * 0.3
    h[0] += 1.0
    return gain * np.convolve(y, h)[:n].astype(np.float32)


def test_echo_at_a_moving_delay_goes_under_sophons_floor():
    rng = np.random.default_rng(1)
    rem = aec.EchoRemover()
    rem.sup.user_floor = 0.05  # the waker's level - nearDb (Device sets it; the waker is known before any reply)
    r, r24 = reply(rng, 6.0)
    pre = 1.0
    rem.played(pre + 0.3, r24)  # scheduled 0.3 s after the stream's start + pre
    n = int((pre + 7.5) * SR)
    rr = np.concatenate([np.zeros(int(pre * SR), np.float32), r])
    # the device plays 0.35 s late and an underrun shifts the rest by 80 ms
    mic = echo_path(rr, n, 0.35, 2.0, shift_at=pre + 3.0, shift=0.08) + rng.normal(0, 0.003, n)
    before = frames(mic)[int((pre + 0.5) * 50):]
    out = frames(run(rem, mic))[int((pre + 0.5) * 50) + 1:]
    assert np.percentile(before, 95) > 0.1  # the echo is loud (as live: p95 up to 0.45)
    assert float(np.mean(out > 0.01)) < 0.02, float(np.mean(out > 0.01))
    assert np.percentile(out, 95) < 0.006, np.percentile(out, 95)


def first_trigger(fr, start=0):
    """Sophon's engine rule: 3 frames in a row over 0.01 = speech_started.
    The frame index of the third, or None."""
    run_ = 0
    for k in range(start, len(fr)):
        run_ = run_ + 1 if fr[k] > 0.01 else 0
        if run_ == 3:
            return k
    return None


def test_user_over_the_reply_reaches_sophon_at_once():
    """Dave talks over a reply as loud at the mic as he is: his speech must
    start a turn in Sophon, mostly within 400 ms, always within 700 ms
    (after that the device stops playing: Device.begin_speech flushes it).
    The echo here: p95 0.16 (live: median 0.01-0.1, p95 0.035-0.45)."""
    lat = []
    for seed, onset in ((2, 3.5), (6, 2.2), (7, 4.4)):
        rng = np.random.default_rng(seed)
        rem = aec.EchoRemover()
        rem.sup.user_floor = 0.05  # the waker's level - nearDb (Device sets it)
        r, r24 = reply(rng, 6.0)
        pre = 1.0
        rem.played(pre + 0.3, r24)
        n = int((pre + 6.5) * SR)
        rr = np.concatenate([np.zeros(int(pre * SR), np.float32), r])
        mic = echo_path(rr, n, 0.3, 1.0) + rng.normal(0, 0.003, n)
        user = clip("en-question", 0.3)[: int(1.5 * SR)]  # p90 -10 dBFS, as Dave at the device
        a = int((pre + onset) * SR)
        mic[a:a + len(user)] += user
        fo = frames(run(rem, mic))
        fu = frames(user)
        u0 = a // F + int(np.argmax(fu > 0.1 * fu.max()))  # the user's first loud frame
        k = first_trigger(fo, int((pre + 0.5) * 50))
        assert k is not None, seed
        assert u0 <= k <= u0 + 35, (seed, (k - u0) * 0.02)  # not before the user, within 700 ms
        lat.append((k - u0) * 0.02)
    assert sorted(lat)[1] <= 0.4, lat  # most within 400 ms (a loud echo over the onset masks the first syllable)


def test_no_reply_no_change():
    rng = np.random.default_rng(3)
    rem = aec.EchoRemover()
    mic = voice(2 * SR, rng, 0.1)
    out = run(rem, mic)
    np.testing.assert_allclose(out[F:F + 20000], mic[:20000], atol=2 / 32768)


def test_flush_ends_the_reference():
    rng = np.random.default_rng(4)
    rem = aec.EchoRemover()
    _, r24 = reply(rng, 4.0)
    rem.played(0.5, r24)
    rem.flushed(1.5)
    assert rem.ref.get(1.0, 1600).any() and not rem.ref.get(1.6, 16000).any()


def test_mic_clock_takes_the_earliest_arrival():
    c = aec.MicClock()
    t = [c.stamp(1.0 + 0.016 * k + (0.03 if k % 3 else 0.0), 256) for k in range(50)]
    # capture times are 16 ms apart, anchored on the undelayed arrivals
    assert abs((t[10] - t[0]) - 0.16) < 1e-6
    assert abs(t[0] - (1.0 - 0.0)) < 0.02


def test_reference_after_a_long_quiet_spell_stays_bounded():
    """A reply an hour after the last one: the reference starts afresh
    instead of padding the gap (memory)."""
    ref = aec.Reference()
    pcm = np.full(2400, 1000, "<i2").tobytes()
    ref.put(10.0, pcm)
    ref.put(3610.0, pcm)
    assert ref.buf.size <= ref.keep
    assert ref.get(3610.0, 100).any() and not ref.get(10.0, 100).any()
