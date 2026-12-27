"""Echo removal for the mic audio forwarded to Sophon while a reply plays.

The Voice PE's XMOS front end cancels most of its own speaker, but a tenth
or more stays in the mic channel the firmware streams (after its AGC at
times as loud as the user: live p95 0.035-0.45 rms). Sophon's engine takes
any 60 ms over max(0.01, 4 x its noise estimate) for the user talking and
stops its reply (its own barge-in), so that residue must go before the
audio reaches it; then Sophon itself decides interruptions (full duplex)
and the listener's level detector is only the fallback (device.py
echoMode 0).

EchoSuppressor: spectral subtraction against the reply as sent (the
reference), laid out on the playback schedule (Device.play_pcm). The echo's
delay is unknown and moves (device queue, network, an underrun): the
prediction per band is the loudest reference energy over a window around
the scheduled time times a learned coupling, which needs no delay estimate.
A linear adaptive canceller (speexdsp MDF, tried here) removes 12-24 dB
with a fixed delay but 1-5 dB once the delay moves by a few ms
(tools/voice-bench/aec_bench.py): not used.
"""
from __future__ import annotations

from collections import deque
from typing import Optional

import numpy as np

SR = 16000
FRAME = 320  # 20 ms

def resample_24_to_16(pcm24: bytes) -> np.ndarray:
    """Reply PCM16 24 kHz -> float32 16 kHz (linear interpolation: the
    reference only has to match the echo's spectrum, which the XMOS and the
    room low-pass anyway)."""
    x = np.frombuffer(pcm24[: len(pcm24) // 2 * 2], "<i2").astype(np.float32)
    if x.size == 0:
        return x
    n = int(round(x.size * 2 / 3))
    return np.interp(np.arange(n) * 1.5, np.arange(x.size), x).astype(np.float32)


class Reference:
    """The reply audio on the listener's clock: samples at 16 kHz from
    absolute time `t0` on (silence where nothing plays)."""

    def __init__(self, keep_s: float = 30.0):
        self.t0: Optional[float] = None
        self.buf = np.zeros(0, np.float32)
        self.keep = int(keep_s * SR)

    def put(self, at: float, pcm24: bytes) -> None:
        """The reply chunk that starts playing at time `at` (seconds)."""
        x = resample_24_to_16(pcm24)
        if x.size == 0:
            return
        if self.t0 is None or at - self.t0 > (self.buf.size + self.keep) / SR:
            # first chunk, or one after a long quiet spell: start afresh
            # (padding the gap with zeros would allocate it all first)
            self.t0, self.buf = at, np.zeros(0, np.float32)
        i = int(round((at - self.t0) * SR))
        if i < 0:  # older than the kept window
            x, i = x[-i:], 0
        end = i + x.size
        if end > self.buf.size:
            self.buf = np.concatenate([self.buf, np.zeros(end - self.buf.size, np.float32)])
        self.buf[i:end] = x
        if self.buf.size > self.keep:
            cut = self.buf.size - self.keep
            self.buf = self.buf[cut:]
            self.t0 += cut / SR

    def get(self, at: float, n: int) -> np.ndarray:
        """n samples from time `at` on."""
        out = np.zeros(n, np.float32)
        if self.t0 is None:
            return out
        i = int(round((at - self.t0) * SR))
        a, b = max(i, 0), min(i + n, self.buf.size)
        if b > a:
            out[a - i:b - i] = self.buf[a:b]
        return out

    def cut(self, at: float) -> None:
        """Nothing plays from time `at` on (the device flushed its queue)."""
        if self.t0 is None:
            return
        i = max(0, int(round((at - self.t0) * SR)))
        self.buf[i:] = 0.0

    def clear(self) -> None:
        self.t0, self.buf = None, np.zeros(0, np.float32)


class MicClock:
    """The capture time of the mic stream's samples on the listener's
    clock, from sample counts (the device's clock) anchored on the earliest
    arrival seen (network jitter only ever delays a frame): stable to a few
    ms where arrival times jitter by tens."""

    def __init__(self):
        self.n = 0
        self.anchor: Optional[float] = None
        self.hist: deque = deque(maxlen=200)

    def stamp(self, now: float, nsamples: int) -> float:
        """The capture time of the first sample of a chunk arriving `now`."""
        start = self.n / SR
        self.n += nsamples
        off = now - self.n / SR  # = anchor if it arrived without delay
        if self.hist and off - min(self.hist) > 0.5:
            # far later than jitter: the stream paused (mic closed between
            # turns); the device's sample count does not cover the pause
            self.hist.clear()
        self.hist.append(off)
        anchor = self.anchor = min(self.hist)
        return anchor + start


class EchoRemover:
    """The mic stream with the device's own reply taken out.

    played(at, pcm24): a reply chunk sent to the device, which it plays from
    time `at` (listener clock). flushed(now): the device dropped what it had
    queued. process(pcm, now) -> the mic chunk that arrived `now`, whole 20
    ms frames out (a remainder waits for the next chunk), delayed by one
    frame (EchoSuppressor's overlap-add). Frames with no reply near pass
    unchanged."""

    gain = 1.0  # on the microphone, ahead of the removal but without clipping (watch.py)

    def __init__(self, late_s: float = 0.25):
        self.ref = Reference()
        self.clock = MicClock()
        self.sup = EchoSuppressor()
        self.pend = b""
        self.pend_t = 0.0  # capture time of pend's first sample
        self.set_late(late_s)

    def set_late(self, late_s: float) -> None:
        """How much later than scheduled the device may play (its queue,
        the network): reference that recent counts as direct echo."""
        self.sup.direct = self.sup.ahead + late_s

    def reset_stream(self) -> None:
        """A new conversation: no audio of the last one carries over (the
        partial frame, the overlap-add tail, the talk state, the reference);
        what was learned about the echo and the room stays."""
        self.ref.clear()
        self.pend = b""
        sup = self.sup
        sup.prev[:] = 0.0
        sup.tail[:] = 0.0
        sup.recent, sup.talk_ms, sup.cap_now, sup.cap_prev = 0, 0.0, False, False

    def played(self, at: float, pcm24: bytes) -> None:
        self.ref.put(at, pcm24)

    def flushed(self, now: float) -> None:
        self.ref.cut(now)

    def process(self, pcm: bytes, now: float) -> bytes:
        n = len(pcm) // 2
        cap = self.clock.stamp(now, n)
        if not self.pend:
            self.pend_t = cap
        self.pend += pcm[: n * 2]
        k = len(self.pend) // (2 * FRAME) * (2 * FRAME)
        if k == 0:
            return b""
        out, self.pend = self.pend[:k], self.pend[k:]
        t = self.pend_t
        self.pend_t = t + k / 2 / SR
        nf = k // (2 * FRAME)
        back, ahead = self.sup.back, self.sup.ahead
        nb, na = int(back * SR), int(ahead * SR)
        # the reference from `back` before the first frame's scheduled
        # playback to `ahead` after the last one's
        win = self.ref.get(t - back, k // 2 + nb + na)
        near = bool(win.any())
        y = np.frombuffer(out, "<i2").astype(np.float32) * np.float32(self.gain)
        res = np.empty_like(y)
        for j in range(nf):
            a = nb + j * FRAME
            seg = win[a - nb: a + FRAME + na] if near else None
            res[j * FRAME:(j + 1) * FRAME] = self.sup.process(y[j * FRAME:(j + 1) * FRAME], seg)
        return np.clip(res, -32768, 32767).astype("<i2").tobytes()


class EchoSuppressor:
    """Residual echo suppression driven by the reference, robust to an
    unknown and moving echo delay (a linear canceller needs the delay steady
    to within a few ms; a device queue underrun or network jitter moves it
    by tens).

    Per 20 ms hop (40 ms windows, 50 % overlap-add, sqrt-Hann), per
    frequency band (BANDS): the echo that can be in the mic now is predicted
    as coupling_b x the loudest reference energy in that band anywhere in
    the delay window (the reply as scheduled, from `back` s before to
    `ahead` s after: a late device, the room's reverberation). Each bin then
    keeps only what is above `over` x that prediction (spectral subtraction,
    gain floor `floor_db`): the echo goes, the user talking over it stays, and
    so does a door or dishes, which the speech gate after this (Silero, on
    the cleaned audio) does not take for speech. The coupling is learned per
    band from the hops that are echo (no band far above the prediction):
    fast up (a louder echo must never pass), slowly down, and kept for the
    connection (same device, room and volume). Until it has seen echo it
    assumes the speaker 8 dB over the reference at the mic; the first 0.5 s
    of echo bring that down fast."""

    HOP = 320
    WIN = 640
    BANDS = np.array([0, 150, 300, 450, 600, 800, 1000, 1250, 1500, 1800, 2200, 2700, 3300, 4000, 5000, 6000, 8001])

    def __init__(self, back_s: float = 0.9, ahead_s: float = 0.12, over: float = 16.0, floor_db: float = -40.0,
                 over_talk: float = 4.0, hang_ms: float = 200.0, detect: float = 3.0):
        self.back, self.ahead, self.over = back_s, ahead_s, over
        # the delay uncertainty (ahead + a late device, 0.35 s) is direct
        # echo; older reference only reverberates, 10 dB per 100 ms
        # (energy: 1 decade per 0.1 s)
        self.direct, self.decay = ahead_s + 0.25, 10.0
        self.over_talk, self.hang, self.detect = over_talk, hang_ms, detect
        self.user_floor = 0.0  # rms: what beats the echo by this much is the user talking (Device: the near floor)
        self.talk_ms = 0.0
        self.recent = 0  # the last 4 hops' 'loud beyond the echo' as bits
        self.target = 0.003  # rms: what is not the user while the reply plays (Sophon's floor is 0.01)
        self.cap_now = self.cap_prev = False  # (the output lags a hop: overlap-add)
        self.gmin = 10 ** (floor_db / 20)
        f = np.fft.rfftfreq(self.WIN, 1 / SR)
        self.band_of = np.clip(np.searchsorted(self.BANDS, f, side="right") - 1, 0, len(self.BANDS) - 2)
        self.nb = len(self.BANDS) - 1
        self.cnt = np.bincount(self.band_of, minlength=self.nb).astype(np.float64)
        self.win = np.sqrt(np.hanning(self.WIN + 1)[:-1]).astype(np.float32)  # periodic: sums to 1 at 50 %
        # until it has seen echo: the speaker 8 dB over the reference at
        # the mic (live, the echo's p95 reached 2.5 x the reply's); learned
        # down within the first second of the first reply
        self.coup = np.full(self.nb, 6.0)
        self.room = np.full(self.nb, 1e3)  # the room's energy per band (int16 scale)
        self.room_hist: deque = deque(maxlen=250)
        self.seen = 0
        self.prev = np.zeros(self.HOP, np.float32)  # the last hop of input
        self.tail = np.zeros(self.HOP, np.float32)  # the overlap still to add
        self.passed = self.cut = 0  # hops near a reply: something above the echo / echo only (logged)

    def fall(self, ratio: np.ndarray, live: np.ndarray) -> np.ndarray:
        """How far the coupling falls in a hop, per band (watch.py differs)."""
        return (0.2 if self.seen < 25 else 0.02) * (ratio - self.coup)

    def band_energy(self, spec2: np.ndarray) -> np.ndarray:
        return np.bincount(self.band_of, weights=spec2, minlength=self.nb) / self.cnt

    def ref_energy(self, ref_win: np.ndarray) -> np.ndarray:
        """The loudest reference energy per band in the window, where audio
        older than `direct` s (before the frame's scheduled time + ahead)
        counts only as the room's reverberation, decaying `decay` dB per
        100 ms: a soft reply right after the reply ended is not taken for
        its echo."""
        k = (len(ref_win) - self.WIN) // self.HOP + 1
        if k <= 0:
            return np.zeros(self.nb)
        idx = np.arange(self.WIN)[None, :] + self.HOP * np.arange(k)[:, None]
        sp = np.abs(np.fft.rfft(ref_win[idx] * self.win, axis=1)) ** 2
        e = np.stack([np.bincount(self.band_of, weights=r, minlength=self.nb) for r in sp]) / self.cnt
        age = (k - 1 - np.arange(k)) * self.HOP / SR  # seconds before the window's newest hop
        w = 10 ** (-np.maximum(0.0, age - self.direct) * self.decay)
        return (e * w[:, None]).max(0)

    def process(self, hop: np.ndarray, ref_win: Optional[np.ndarray]) -> np.ndarray:
        """One 20 ms hop (float, int16 scale) -> 20 ms out, delayed by one
        hop. ref_win: the reference from `back` s before the hop's scheduled
        playback to `ahead` s after (None or all zero: no reply near, the
        audio passes as it is)."""
        x = np.concatenate([self.prev, hop]) * self.win
        self.prev = hop.astype(np.float32)
        X = np.fft.rfft(x)
        m2 = np.abs(X) ** 2
        self.cap_now = False
        if ref_win is None or not ref_win.any():
            m = self.band_energy(m2)
            # the room per band: the 20th percentile of the last 5 s
            # between replies (the floor under speech; the user may talk most
            # of that time), times 4 (an aircon's bursts: 2 x its level)
            self.room_hist.append(m)
            if len(self.room_hist) % 10 == 0 or len(self.room_hist) < 10:
                self.room = 4.0 * np.percentile(np.asarray(self.room_hist), 20, axis=0)
        else:
            m = self.band_energy(m2)
            r = self.ref_energy(ref_win)
            # the reply may still be playing at this frame (its scheduled
            # time within the window's last `ahead` + 0.35 s: a late device),
            # or only its reverberation is left: then the echo is weak and
            # anything over the prediction is let through as it is
            k_tail = int(self.direct * SR) + self.HOP
            playing = bool(ref_win[-k_tail:].any())
            pred = self.coup * r
            live = r > 1e-2 * r.max() + 1e-9  # bands the reply really drives
            # Double talk: what the speech bands (300-3300 Hz) hold beyond
            # the predicted echo, as an rms (Parseval, sqrt-Hann window), at
            # the user's level (Device: nearDb under the waker) = the user is
            # talking over the reply. Then only the predicted echo itself is
            # taken out (over_talk), so their words reach Sophon whole; else
            # the echo is subtracted hard (over), whatever is left of it.
            # band energies, not bins: an echo's harmonics put single bins
            # far over their band's mean
            ex = np.maximum(0.0, m - self.detect * pred - 2.0 * self.room)[2:12] * self.cnt[2:12]
            excess = float(np.sqrt(4.0 * ex.sum()) / self.WIN) / 32768
            echo_rms = float(np.sqrt(4.0 * (pred[2:12] * self.cnt[2:12]).sum()) / self.WIN) / 32768
            above = m > 4 * self.over * pred + 4 * self.room
            # at the user's level, and not just a loud stretch of the echo
            # itself (a reply as loud as the user at the mic: the predicted
            # echo sets the bar too)
            loud = excess >= max(self.user_floor, 0.01, 0.7 * echo_rms)
            # speech lasts: 3 of the last 4 hops (60 ms); a door's thump or a
            # clinking dish is shorter
            self.recent = (self.recent << 1 | int(loud)) & 0xF
            talk = loud and bin(self.recent).count("1") >= 3
            if talk:
                self.talk_ms = self.hang
            elif self.talk_ms > 0:
                self.talk_ms -= 20.0
                talk = True
            # learn only from hops with nothing beyond the predicted echo
            # (not the user's: their first syllables are not `talk` yet)
            quiet = excess < 0.5 * max(self.user_floor, 0.01) and self.recent == 0
            if quiet and not np.any(above[2:12]):
                # echo only: learn how loud it is at the mic, in the bands
                # where it stands clearly above the room (an aircon burst in
                # a band the reply barely drives is not echo)
                live = live & (m > 9.0 * self.room) & (r > 0.05 * r.max())
                ratio = np.where(live, np.maximum(m - self.room, 0.0) / (r + 1e-9), self.coup)
                # up fast (a louder echo must never pass); down slowly: at a
                # word's onset the window's loudest reference is ahead of
                # what has reached the mic yet, and a fast fall there let the
                # rest of the word through
                # (a jump far over the coupling so far is rarely echo: an
                # aircon burst, a thump; it moves it slowly). The first 0.5 s
                # of echo a connection sees: down fast too (from the start
                # value to this device's real coupling)
                up = ratio > self.coup
                rise = np.where(ratio < 4.0 * self.coup, 0.3, 0.01) * (ratio - self.coup)
                self.coup = np.where(live, self.coup + np.where(up, rise, self.fall(ratio, live)), self.coup)
                self.seen += 1
            if talk:
                self.passed += 1
            else:
                self.cut += 1
                self.cap_now = playing
            # how much of the prediction to take out: hard on the echo,
            # just the echo under the user's words; once the reply is over
            # (its scheduled end + the device's lateness) nothing: what is
            # left of the room's reverberation is under Sophon's floor, and a
            # soft follow-up right after the reply must reach it whole
            if not playing:
                return self._out(X)
            f = self.over_talk if talk else self.over
            pb = (f * pred)[self.band_of]
            # per bin: the bin's own energy against its band's prediction
            g = np.clip(1.0 - pb / (m2 + 1e-9), self.gmin, 1.0)
            # bins far above the predicted echo stay exactly as they are
            # (no small loss on the user's words)
            g = np.where(pb < 0.05 * m2, 1.0, g)
            X = X * g
        return self._out(X)

    def _out(self, X: np.ndarray) -> np.ndarray:
        y = np.fft.irfft(X, self.WIN).astype(np.float32) * self.win
        out = self.tail + y[: self.HOP]
        self.tail = y[self.HOP:].copy()
        if self.cap_prev:
            # while the reply plays, only the user talking over it goes to
            # Sophon: what is left of the echo and any other sound (a door,
            # dishes, a burst of the aircon) comes down to `target`. Silero
            # cannot decide this here: it calls the echo's remains speech.
            rms = float(np.sqrt(np.mean(out * out))) / 32768
            if rms > self.target:
                out = out * (self.target / rms)
        self.cap_prev = self.cap_now
        return out
