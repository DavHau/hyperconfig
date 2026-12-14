"""Echo bench for the Sophon path while a reply plays (no speaker, no model).

What it answers: with the mic forwarded to Sophon during replies (Sophon's
own turn-taking decides interruptions), does Sophon ever hear its own voice
(a self-triggered turn) or room noise, and does a near-field interruption
reach it in time?

Per case: a recorded Sophon reply (24 kHz) is played "through the device":
resampled, delayed (the device's prebuffer + XMOS latency, 0.24-0.38 s,
unknown to the listener; every other reply has an underrun that shifts its
rest 40-120 ms later), through a synthetic room (decaying
reverberant impulse response) and a non-linear speaker (soft clipping), and
what the XMOS AEC leaves of it is the residual: `leak` x that, under a slow
AGC gain wobble. Levels are set so the residual's p95 matches what the live
listener logged (`echo over ... p95` 0.035-0.45). Room noise underneath (the
bursty aircon of mix_room.py) and noise events during the reply: door slam,
dishes, far TV dialogue (other voices 20 dB under the waker, reverberant),
nothing. Optional: Dave talking near field (p90 -10 dBFS) from 3 s in.

The pipeline under test is the listener's own code: aec.EchoRemover
(reference = the reply as sent, laid out on the playback schedule, one per
connection as Device keeps it) -> device.NoiseGate (real Silero) with the
near-field floor while a reply plays -> Sophon's engine turn rule (guest
/sophon/gateway.py Sess.feed: 20 ms frames over max(0.01, 4 x noise), 3 in a
row = speech_started, which stops its reply). Baseline: the same without
the echo remover.

Scores: self-triggers (speech_started with no user speech in the case),
interruptions caught (speech_started within 400 ms of the user's onset),
latency. Pass: 0 self-triggers in all no-user cases, every interruption
within 400 ms.

usage: aec_bench.py <dir with device.py aec.py> <wav dir> [--quick] [--nobase]
  (real Silero: python with numpy + pysilero-vad)
  wav dir: */*-reply.wav (Sophon replies, 24 kHz), en-n0/de-n0/th-n0/
  tomorrow-n0/barge-q0 (near speech, 16 kHz), room/*.wav (other voices, 24 kHz)
"""
from __future__ import annotations

import glob
import json
import os
import sys
import wave

import numpy as np

sys.path.insert(0, sys.argv[1])
import aec as A  # noqa: E402
import device as d  # noqa: E402

SR, F = 16000, 320
WAV = sys.argv[2]
QUICK = "--quick" in sys.argv
# "" = the mic as the device sends it (no echo removal), "remover" = aec.EchoRemover
MODES = ([] if "--nobase" in sys.argv else [""]) + ["remover"]
rng = np.random.default_rng(3)


def load(path: str) -> np.ndarray:
    w = wave.open(path)
    x = np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float32) / 32768
    r = w.getframerate()
    if r != SR:
        x = np.interp(np.arange(int(len(x) * SR / r)) * (r / SR), np.arange(len(x)), x).astype(np.float32)
    return x


def load24(path: str) -> bytes:
    w = wave.open(path)
    assert w.getframerate() == 24000
    return w.readframes(w.getnframes())


def p90(x: np.ndarray) -> float:
    fr = np.sqrt((x[: len(x) // F * F].reshape(-1, F) ** 2).mean(1))
    return float(np.percentile(fr[fr > fr.max() * 0.05], 90))


def room(n: int, floor: float = 0.018) -> np.ndarray:
    k = max(1, n // F + 1)
    env = floor * np.exp(rng.normal(0, 0.35, k))
    env = np.convolve(env, np.ones(5) / 5, mode="same")
    env[rng.random(k) < 0.08] *= 3.0
    return np.concatenate([rng.normal(0, e, F) for e in env])[:n].astype(np.float32)


_RIRS: dict = {}


def rir(sec: float = 0.18, direct: float = 1.0, fixed: bool = False) -> np.ndarray:
    """A room impulse response; fixed=True: the same one every call (the
    device's speaker and mic in Dave's room do not move between replies)."""
    if fixed and (sec, direct) in _RIRS:
        return _RIRS[(sec, direct)]
    n = int(sec * SR)
    h = rng.normal(0, 1, n) * np.exp(-np.arange(n) / (0.035 * SR))
    h *= 0.35 / np.sqrt((h ** 2).sum())
    h[0] += direct
    h = h.astype(np.float32)
    if fixed:
        _RIRS[(sec, direct)] = h
    return h


def conv(x: np.ndarray, h: np.ndarray) -> np.ndarray:
    return np.convolve(x, h)[: len(x)].astype(np.float32)


def echo_of(ref16: np.ndarray, delay_s: float, target_p95: float, underrun: bool = False) -> np.ndarray:
    """What the XMOS leaves of the speaker in the mic channel. The device
    plays and records on one clock (the XMOS's I2S), so the echo's delay is
    constant within a stretch of playback (unknown to us: prebuffer, network,
    XMOS latency); an underrun (the device's queue ran dry, seen live as
    `underrun:1` in its turn metrics) shifts the rest of the reply later."""
    n = len(ref16)
    shift = np.full(n, delay_s)
    if underrun:
        shift[int(n * (0.3 + 0.4 * rng.random())):] += 0.04 + 0.08 * rng.random()
    idx = np.arange(n) - shift * SR
    y = np.interp(idx, np.arange(n), ref16, left=0, right=0).astype(np.float32)
    lin = conv(y, rir(fixed=True))
    nonlin = conv(np.tanh(3 * y / (np.abs(y).max() + 1e-9)) * np.abs(y).max() / 3, rir(direct=0.5, fixed=True))
    res = 0.7 * lin + 0.3 * nonlin
    agc = np.exp(np.interp(np.arange(n), np.linspace(0, n, 8), rng.normal(0, 0.25, 8))).astype(np.float32)
    res *= agc
    fr = np.sqrt((res[: n // F * F].reshape(-1, F) ** 2).mean(1))
    return res * (target_p95 / max(np.percentile(fr, 95), 1e-9))


def door(n: int, at: float) -> np.ndarray:
    x = np.zeros(n, np.float32)
    i = int(at * SR)
    m = min(int(0.6 * SR), n - i)
    t = np.arange(m) / SR
    x[i:i + m] = rng.normal(0, 0.5, m) * np.exp(-t / 0.08) + 0.6 * np.sin(2 * np.pi * 70 * t) * np.exp(-t / 0.15)
    return x


def dishes(n: int, at: float) -> np.ndarray:
    x = np.zeros(n, np.float32)
    for k in range(6):
        i = int((at + 0.25 * k + 0.1 * rng.random()) * SR)
        m = min(int(0.25 * SR), n - i)
        if m <= 0:
            break
        t = np.arange(m) / SR
        f0 = 2500 + 2500 * rng.random()
        x[i:i + m] += 0.35 * (np.sin(2 * np.pi * f0 * t) + 0.5 * np.sin(2 * np.pi * 2.7 * f0 * t)) * np.exp(-t / 0.04)
    return x


def tv(n: int, at: float, waker_p90: float) -> np.ndarray:
    files = sorted(glob.glob(os.path.join(WAV, "room", "*.wav")))
    x = np.zeros(n, np.float32)
    s = load(files[int(rng.integers(len(files)))])
    s = conv(s, rir(0.4, direct=0.3))
    s *= waker_p90 * 10 ** (-20 / 20) / p90(s)  # 20 dB under the waker
    i = int(at * SR)
    m = min(len(s), n - i)
    x[i:i + m] = s[:m]
    return x


class Engine:
    """Sophon's engine turn rule (guest /sophon/gateway.py Sess.feed)."""

    def __init__(self):
        self.noise, self.voiced, self.events = 0.003, 0, []

    def feed(self, x: np.ndarray, t0: float) -> None:
        for k in range(len(x) // F):
            f = x[k * F:(k + 1) * F]
            r = float(np.sqrt(np.mean(f * f) + 1e-12))
            if r > max(0.01, 4 * self.noise):
                self.voiced += 1
                if self.voiced == 3:
                    self.events.append(t0 + (k + 1) * F / SR)
            else:
                self.voiced = 0
                self.noise = 0.98 * self.noise + 0.02 * min(r, 0.05)


def run(reply24: bytes, mic: np.ndarray, rem, waker_db: float, t0: float = 0.0,
        ref_shift: float = 0.0) -> list[float]:
    """The listener's path on one case; speech_started times (s from the
    reply's start). The reply is sent as the device gets it (fast, in 4800
    byte frames at t0), scheduled to play from t0 + PLAY_LATENCY. `rem`:
    the connection's EchoRemover (kept across replies, as Device keeps it),
    or None (no AEC)."""
    gate = d.NoiseGate()
    gate.near_floor = 10 ** ((waker_db - d.NEAR_DB) / 20)
    if rem is not None:
        rem.sup.user_floor = gate.near_floor  # as Device sets it while a reply plays
    play_at = t0 + d.PLAY_LATENCY + ref_shift
    for i in range(0, len(reply24), d.FRAME):  # the schedule Device.play_pcm keeps
        ch = reply24[i:i + d.FRAME]
        if rem is not None:
            rem.played(play_at, ch)
        play_at += len(ch) / 2 / 24000
    eng = Engine()
    pcm = np.clip(mic * 32768, -32768, 32767).astype("<i2")
    chunk = 256  # the device's 16 ms frames, arriving with jitter
    buf = b""
    t_sent = 0.0
    for i in range(0, len(pcm) // chunk * chunk, chunk):
        now = t0 + (i + chunk) / SR + 0.03 * rng.random()  # arrival time, jittered
        b = pcm[i:i + chunk].tobytes()
        if rem is not None:
            b = rem.process(b, now)
        buf += b
        n = len(buf) // 1280 * 1280
        if n:
            out, buf = buf[:n], buf[n:]
            g = gate.process(out)
            x = np.frombuffer(g, "<i2").astype(np.float32) / 32768
            eng.feed(x, t_sent)
            t_sent += n / 2 / SR
    lag = d.NoiseGate.LOOKAHEAD * F / SR
    return [round(t - lag, 3) for t in eng.events]


def main():
    replies = sorted(glob.glob(os.path.join(WAV, "*", "*-reply.wav")))
    near = [os.path.join(WAV, f + ".wav") for f in ("en-n0", "de-n0", "th-n0", "tomorrow-n0", "barge-q0")]
    near = [f for f in near if os.path.exists(f)]
    if QUICK:
        replies = replies[:3]
    waker = 0.3  # p90 -10 dBFS: Dave at the device (live: -8..-10)
    waker_db = 20 * np.log10(waker)
    rows = []
    for use_aec in MODES:
        for leak in (0.05, 0.2, 0.45):  # the residual's p95 at the mic
            rem = A.EchoRemover() if use_aec else None  # one connection per leak level
            clock = 0.0
            for ri, rp in enumerate(replies):
                reply24 = load24(rp)
                ref16 = A.resample_24_to_16(reply24) / 32768
                dur = len(ref16) / SR + 1.0
                n = int(dur * SR)
                base = np.zeros(n, np.float32)
                base[: len(ref16)] = ref16
                delay = d.PLAY_LATENCY + 0.03 + 0.08 * rng.random() - 0.04 + 0.05  # 0.24-0.38 s
                ech = echo_of(base, delay, leak, underrun=ri % 2 == 1)
                for noise in ("none", "aircon", "door", "dishes", "tv"):
                    for user in ((False, True) if noise in ("none", "aircon") else (False,)):
                        mic = ech + room(n, 0.018 if noise != "none" else 0.004)
                        at = 2.0 + 2.0 * rng.random()
                        if noise == "door":
                            mic += door(n, at)
                        elif noise == "dishes":
                            mic += dishes(n, at)
                        elif noise == "tv":
                            mic += tv(n, 1.0, waker)
                        onset = None
                        if user:
                            s = load(near[ri % len(near)])
                            s *= waker / p90(s)
                            fr = np.sqrt((s[: len(s) // F * F].reshape(-1, F) ** 2).mean(1))
                            first = int(np.argmax(fr > 0.1 * fr.max()))
                            i0 = int(3.0 * SR)
                            m = min(len(s), n - i0)
                            mic[i0:i0 + m] += s[:m]
                            onset = 3.0 + first * F / SR
                        # 1 s of the room before the reply (the conversation's
                        # time between replies: the gate and the suppressor
                        # learn the room there)
                        lead_in = room(SR, 0.018 if noise != "none" else 0.004)
                        ev = run(reply24, np.concatenate([lead_in, mic]), rem, waker_db, t0=clock, ref_shift=1.0)
                        ev = [round(t - 1.0, 3) for t in ev if t >= 1.0]
                        clock += n / SR + 2.0
                        if onset is None:
                            row = dict(aec=use_aec, leak=leak, reply=os.path.basename(rp), noise=noise, user=False,
                                       self_triggers=len(ev), at=ev[:3])
                        else:
                            before = [t for t in ev if t < onset - 0.05]
                            after = [t for t in ev if t >= onset - 0.05]
                            lat = round(after[0] - onset, 3) if after else None
                            row = dict(aec=use_aec, leak=leak, reply=os.path.basename(rp), noise=noise, user=True,
                                       self_triggers=len(before), latency=lat, caught=lat is not None and lat <= 0.4)
                        rows.append(row)
                        print(json.dumps(row), flush=True)
    for use_aec in MODES:
        r = [x for x in rows if x["aec"] == use_aec]
        nu = [x for x in r if not x["user"]]
        us = [x for x in r if x["user"]]
        lats = [x["latency"] for x in us if x["latency"] is not None]
        print(f"{use_aec or 'no AEC'}: self-triggered cases {sum(x['self_triggers'] > 0 for x in nu)}/{len(nu)} "
              f"(triggers {sum(x['self_triggers'] for x in nu)}); before-user false {sum(x['self_triggers'] > 0 for x in us)}/{len(us)}; "
              f"interruptions caught <=400 ms {sum(x['caught'] for x in us)}/{len(us)}, latency p50 "
              f"{np.median(lats) if lats else None} max {max(lats) if lats else None}")
        for leak in (0.05, 0.2, 0.45):
            for noise in ("none", "aircon", "door", "dishes", "tv"):
                k = [x for x in nu if x["leak"] == leak and x["noise"] == noise]
                print(f"   leak {leak} {noise:7s}: self-triggered {sum(x['self_triggers'] > 0 for x in k)}/{len(k)}")


if __name__ == "__main__":
    main()
