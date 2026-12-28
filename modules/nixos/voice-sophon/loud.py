"""The reply made louder for a small speaker (./watch.py).

The watch already plays at full volume, so what is left is the signal: speech
peaks far above its mean, and a speaker of a few millimetres hardly radiates
what is under some 100 Hz, which then only uses up the room below full scale.

    high-pass, presence boost -> compressor -> limiter, 16 kHz

A stream: any pieces in, whole blocks out, DELAY samples late. `boost` 0..1
scales all of it; 0 gives the input back, delayed. What comes out is what the
watch plays, so it is also the echo remover's reference.
"""

from __future__ import annotations

import numpy as np

RATE = 16000
BLOCK = 32  # samples: 2 ms, the gain's grid
TAPS = 161
LOOKAHEAD = 3  # blocks the limiter sees ahead
DELAY = TAPS // 2 + LOOKAHEAD * BLOCK  # 11 ms

CURVE = ((0, -40), (150, -40), (250, -18), (350, -6), (500, 0), (1000, 0), (1800, 4), (2500, 6), (4000, 6), (5500, 3), (8000, 0))
MOST = max(db for _, db in CURVE)
MAKEUP = 16.0  # dB, at and under KNEE
KNEE = -34.0  # dBFS rms: from here up the output rises by 1/RATIO
RATIO = 4.0
FLOOR = -50.0  # under this nothing is lifted, not by the filter either: pauses stay pauses (watch.QUIET_RMS)
ATTACK, RELEASE = 0.5, 0.03  # of the way per block: 3 ms, 65 ms
CEILING = 0.80  # of full scale: Speex overshoots what it is given
OVER = 4  # the limiter looks between the samples too


def _fir(boost: float) -> np.ndarray:
    f = np.fft.rfftfreq(1024, 1 / RATE)
    gain = 10 ** (boost * np.interp(f, *zip(*CURVE)) / 20)
    h = np.roll(np.fft.irfft(gain), TAPS // 2)[:TAPS] * np.hamming(TAPS)
    return h.astype(np.float32)


def _between() -> np.ndarray:
    """OVER - 1 filters: the signal at the points between two samples."""
    n = np.arange(-7, 9)
    return np.stack([np.sinc(n - k / OVER) * np.hamming(n.size + 2)[1:-1] for k in range(1, OVER)]).astype(np.float32)


class Loud:
    BETWEEN = _between()

    def __init__(self, boost: float = 1.0):
        self.boost = min(max(float(boost), 0.0), 1.0)
        self.h = _fir(self.boost)
        self.tail = np.zeros(TAPS - 1, np.float32)
        self.rest = np.zeros(0, np.float32)
        self.wait = np.zeros(LOOKAHEAD * BLOCK, np.float32)  # compressed, not limited yet
        self.edge = np.zeros(self.BETWEEN.shape[1] - 1, np.float32)
        self.level = 0.0  # the compressor's mean square
        self.gain = 1.0  # the compressor's, at the end of the last block
        self.caps = [1.0] * (LOOKAHEAD + 1)  # what each waiting block allows
        self.cap = 1.0

    def __call__(self, x: np.ndarray) -> np.ndarray:
        """int16 scale in and out."""
        x = np.concatenate([self.rest, x]).astype(np.float32)
        n = x.size // BLOCK * BLOCK
        self.rest = x[n:]
        if not n:
            return x[:0]
        x = np.concatenate([self.tail, x[:n]])
        self.tail = x[-(TAPS - 1):]
        blocks = np.convolve(x, self.h, mode="valid").reshape(-1, BLOCK)
        return np.concatenate([self._limit(self._compress(b)) for b in blocks])

    def flush(self) -> np.ndarray:
        """The last DELAY samples, and the part of a block still waiting."""
        return self(np.zeros(DELAY + BLOCK - 1, np.float32))

    def _compress(self, b: np.ndarray) -> np.ndarray:
        now = float((b * b).mean())
        self.level += (ATTACK if now > self.level else RELEASE) * (now - self.level)
        db = 10 * np.log10(self.level / 32768 ** 2 + 1e-12)
        gain = MAKEUP - max(0.0, db - KNEE) * (1 - 1 / RATIO)
        speech = min(1.0, max(0.0, (db - FLOOR) / 10))
        gain = speech * gain - (1 - speech) * MOST
        before, self.gain = self.gain, 10 ** (self.boost * gain / 20)
        return b * np.linspace(before, self.gain, BLOCK + 1, dtype=np.float32)[1:]

    def _limit(self, b: np.ndarray) -> np.ndarray:
        x = np.concatenate([self.edge, b])
        self.edge = x[-self.edge.size:]
        peak = max(float(np.abs(b).max()), *(float(np.abs(np.convolve(x, h, mode="valid")).max()) for h in self.BETWEEN))
        most = CEILING * 32768 if self.boost else 32768.0
        self.caps = self.caps[1:] + [min(1.0, most / max(peak, 1.0))]
        before = self.cap
        # down in time for each block in sight, up slowly
        self.cap = min(before * 1.01, self.caps[0], *(before + (c - before) / k for k, c in enumerate(self.caps) if k))
        self.wait = np.concatenate([self.wait, b])
        out, self.wait = self.wait[:BLOCK], self.wait[BLOCK:]
        return np.clip(out * np.linspace(before, self.cap, BLOCK + 1, dtype=np.float32)[1:], -most, most)
