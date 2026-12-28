"""The Pebble watch as a second kind of device of the Voice PE's listener.

    watch <-Bluetooth-> phone app <-wss, its enrolled key-> ../pebble-link's
    daemon <-unix socket-> this (/v1/watch) -> device.Device -> Sophon

The conversation (one Sophon session, whom it answers, goodbye, silence,
time cap, tool calls) is device.Device, unchanged. This file is what differs
in the hardware: WatchSocket stands where the Voice PE's WebSocket is and
turns the firmware protocol Device speaks into the watch's messages.
It runs as a process of its own (default.nix, voice-sophon-watch), so that
nothing the watch does can slow down or stop the Voice PE's listener.

One connection is one conversation. Messages are binary, little endian, byte
0 the type, byte 1 the session number the watch chose; the phone passes them
on unchanged (Pebble endpoint 0xda1e, PebbleOS voice_link):
  up:   01 START   version flags battery   (flags: 1 audible, 2 full duplex, 4 shows text)
        02 AUDIO   seq:u16 count {len bytes}    20 ms Speex wideband frames
        03 STOP    reason
        04 PLAYED  stream frames:u16 queued:u16 up_seq:u16
                   samples into that reply frame:u16, into that microphone frame:u16
  down: 81 STATE   state reason        (every 2 s at least: a sign of life)
        82 AUDIO   stream seq:u16 count {len bytes}
        83 FLUSH   stream
        84 END     stream frames:u16
        85 TEXT    flags UTF-8       (flags: 1 begins anew; what a FLUSH stops goes from the display too)

What the hardware changes:
  - No wake word: the double tap is the wake. It is on its owner's wrist, so
    outside a reply every voice goes on, at any level (Everyone, classify),
    and quiet ones are made louder (Loudness).
  - Speex both ways (Bluetooth carries no PCM), 24 -> 16 kHz for the reply.
  - The watch queues 2 s of reply only, so it is paced: AHEAD frames beyond
    what the watch reports as played.
  - No echo canceller in the watch, and its speaker sits next to the
    microphone. The remover (aec.py) gets the reply laid out on the
    microphone's own time: PLAYED says which reply frame played while which
    microphone frame was recorded, so Bluetooth and mobile data do not move
    the echo. It starts from a much stronger echo than the Voice PE's.
    echoMode 0 = the watch closes its microphone while it speaks.
  - A tiny speaker, at full volume already: the reply is made louder and
    clearer (loud.py), ahead of the echo's reference. How much follows the
    noise at the microphone (boost): in a quiet room nothing, in a street
    all of `loud`. More echo makes a soft voice over the reply harder to
    hear, and at night louder is worse.
  - It has a display: the reply is shown as it is spoken (Caption), there
    and on the phone. A word goes out when its turn to be said comes, so
    what was not said is never shown, and the displays only add to the end.
"""

from __future__ import annotations

import asyncio
import ctypes
import json
import logging
import os
import re
import struct
import time
import unicodedata
from collections import deque
from typing import Optional

import numpy as np
from aiohttp import WSMsgType, web

import aec
import device
import loud

log = logging.getLogger("voice-sophon.watch")

START, AUDIO, STOP, PLAYED = 1, 2, 3, 4
STATE, DOWN_AUDIO, FLUSH, END, TEXT = 0x81, 0x82, 0x83, 0x84, 0x85
ANEW = 1  # flag of TEXT
CONNECTING, LISTENING, THINKING, SPEAKING, ENDED = 1, 2, 3, 4, 5
GOODBYE, SILENCE, TIME_CAP, BUSY, UNREACHABLE, ENGINE, NO_ANSWER, LOST, VERSION, STOPPED = range(1, 11)
NOT_ALLOWED = 12
MIC_PAUSED = 1  # the reason in STATE speaking: the watch closes its microphone meanwhile

RATE = 16000
SAMPLES = 320  # a frame: 20 ms
FPS = RATE // SAMPLES
SPEEX_ENV = "VOICE_SOPHON_SPEEX"
QUALITY = 8  # 27.8 kbit/s, 70 bytes a frame
FRAMES_PER_MESSAGE = 8
AHEAD = 50  # frames sent beyond what was played (1 s; the watch holds 100)
QUIET_RMS = 0.003 * 32768
QUIET_FRAMES = 15  # Sophon pads replies with silence (19 s after "The TV is on."): no pause is played longer than this
CLOSE_AFTER = 0.25  # s without reply audio: this stream ends (the lead-in; the answer is another one)
LIFE_S = 2.0
LOST_S = 6.0
STUCK_S = 4.0  # a stream the watch reports nothing about for this long is given up
MAX_GAP = 100  # missing microphone frames that are filled in; more is a pause, not a loss
MAX_MSG = 2048
MAX_FRAMES = 8  # in a message; the watch sends 2
EARLY_S = 15.0  # more microphone audio than time has passed, by this much, is no microphone (the phone dials for up to
# 10 s and then sends what was said meanwhile at once)
SEND_S = 5.0
UNANSWERED_S = 30.0  # speech that gets no answer (a television) delays the end for silence by this much,
LAST_WORD_S = 30.0  # and by at most this much more while somebody speaks or spoke less than
ANSWER_S = 8.0  # ago: what Sophon needs to begin an answer
MAX_CONNS = 4

# Over device.OPTS; the deployed values are watch.tuning in default.nix.
OPTS = {
    "followUpOpenDelay": 0.0,  # nothing to wait for: PLAYED says when the reply is over
    "playLatency": 0.5,  # until the first PLAYED corrects it
    "echoLate": 0.05,  # PLAYED is exact to the sample; the Voice PE's queue is a guess
    "loud": 1.0,  # the most loud.py may do to the reply: 0 = as Sophon speaks, 1 = all of it
    "loudNoise": 0.004,  # rms of the surroundings (after GAIN) from which it does that; a quarter of it: nothing. 0 = always
}
GAIN = 6.0  # the watch's microphone is quiet (Dave's voice: 0.01 rms); Loudness does the rest
# The speaker's energy at the microphone (after GAIN) over the reply's, before any echo
# was heard (32 dB). It falls to the real value in the first second.
# Too high costs a missed interruption, too low lets Sophon hear itself.
COUPLING = 1600.0

HERE = ("a speaker in\nhis house in Chiang Mai.", "the watch on\nhis wrist; he may be away from home.")


def reason_of(why: str) -> int:
    """device.Device's words for the end of a conversation -> STATE's reason."""
    for start, reason in (
        ("goodbye", GOODBYE), ("no speech", SILENCE), ("conversation idle", SILENCE), ("conversation max", TIME_CAP),
        ("listening cap", TIME_CAP), ("no answer", NO_ANSWER), ("connection lost", LOST), ("stopped", STOPPED),
        ("replaced", STOPPED),
    ):
        if why.startswith(start):
            return reason
    return NO_ANSWER if "without an answer" in why else ENGINE


# --- codec ------------------------------------------------------------------


class Speex:
    """libspeex, wideband."""

    lib = None

    @classmethod
    def load(cls):
        if cls.lib is None:
            lib = ctypes.CDLL(os.environ[SPEEX_ENV])
            p, i = ctypes.c_void_p, ctypes.c_int
            for name, res, args in (
                ("speex_lib_get_mode", p, [i]), ("speex_encoder_init", p, [p]), ("speex_decoder_init", p, [p]),
                ("speex_encoder_destroy", None, [p]), ("speex_decoder_destroy", None, [p]),
                ("speex_encoder_ctl", i, [p, i, p]), ("speex_decoder_ctl", i, [p, i, p]),
                ("speex_bits_init", None, [p]), ("speex_bits_destroy", None, [p]), ("speex_bits_reset", None, [p]),
                ("speex_bits_read_from", None, [p, ctypes.c_char_p, i]), ("speex_bits_write", i, [p, p, i]),
                ("speex_encode_int", i, [p, p, p]), ("speex_decode_int", i, [p, p, p]),
            ):
                f = getattr(lib, name)
                f.restype, f.argtypes = res, args
            cls.lib = lib
        return cls.lib

    def __init__(self, encoder: bool):
        lib = self.load()
        kind = "encoder" if encoder else "decoder"
        self.bits = ctypes.create_string_buffer(128)  # SpeexBits is 48 bytes
        self.state = getattr(lib, f"speex_{kind}_init")(lib.speex_lib_get_mode(1))
        self.ctl = getattr(lib, f"speex_{kind}_ctl")
        self.destroy = getattr(lib, f"speex_{kind}_destroy")
        lib.speex_bits_init(self.bits)

    def set(self, request: int, value: int) -> None:
        self.ctl(self.state, request, ctypes.byref(ctypes.c_int(value)))

    def __del__(self):
        if getattr(self, "state", None):
            self.destroy(self.state)
            self.lib.speex_bits_destroy(self.bits)
            self.state = None


class Encoder(Speex):
    def __init__(self, quality: int = QUALITY, bitrate: int = 0):
        super().__init__(True)
        self.set(4, quality)
        self.set(16, 5)  # complexity
        if bitrate:
            self.set(18, bitrate)

    def __call__(self, pcm: np.ndarray) -> bytes:
        x = np.ascontiguousarray(pcm, "<i2").copy()  # the encoder writes into its input
        assert x.size == SAMPLES
        self.lib.speex_bits_reset(self.bits)
        self.lib.speex_encode_int(self.state, x.ctypes.data, self.bits)
        out = ctypes.create_string_buffer(256)
        n = self.lib.speex_bits_write(self.bits, out, 256)
        return out.raw[:n]


class Decoder(Speex):
    def __init__(self):
        super().__init__(False)
        self.set(0, 1)  # perceptual enhancement

    def __call__(self, frame: Optional[bytes]) -> bytes:
        """None: a lost frame, concealed."""
        out = np.zeros(SAMPLES, "<i2")
        if frame:
            self.lib.speex_bits_read_from(self.bits, frame, len(frame))
        if self.lib.speex_decode_int(self.state, self.bits if frame else None, out.ctypes.data) != 0:
            out[:] = 0
        return out.tobytes()


class Resampler:
    """24 -> 16 kHz, as a stream (low-pass at 7.4 kHz, 1.3 ms delay)."""

    TAPS = 129

    def __init__(self):
        n = np.arange(self.TAPS) - self.TAPS // 2
        h = np.sinc(2 * 7400 / 48000 * n) * np.kaiser(self.TAPS, 7.0)
        self.h = (2 * h / h.sum()).astype(np.float32)
        self.tail = np.zeros(self.TAPS - 1, np.float32)  # at 48 kHz
        self.phase = 0

    def __call__(self, pcm24: np.ndarray) -> np.ndarray:
        if pcm24.size == 0:
            return pcm24
        up = np.zeros(2 * pcm24.size, np.float32)
        up[::2] = pcm24
        x = np.concatenate([self.tail, up])
        self.tail = x[-(self.TAPS - 1):]
        y = np.convolve(x, self.h, mode="valid")
        out = y[self.phase::3]
        self.phase = (self.phase - y.size) % 3
        return out


# --- echo -------------------------------------------------------------------


class MicTime:
    """Time counted in microphone samples (aec.MicClock guesses it from arrivals)."""

    def __init__(self):
        self.n = 0

    def stamp(self, _now: float, nsamples: int) -> float:
        start = self.n / RATE
        self.n += nsamples
        return start


def louder(pcm: bytes) -> bytes:
    x = np.frombuffer(pcm[: len(pcm) // 2 * 2], "<i2").astype(np.float32) * GAIN
    return np.clip(x, -32768, 32767).astype("<i2").tobytes()


class WatchSuppressor(aec.EchoSuppressor):
    """Starts far higher than the Voice PE's, so it falls differently:
    - only as far as the loudest echo of the last second: a single hop's
      ratio is far too low where the reply gets louder, and an echo this
      strong then passes for the user talking, which stops the learning;
    - fast for a second of echo in each band, not of time: a band that kept
      the start value would swallow the user talking over the reply."""

    def __init__(self):
        super().__init__()
        self.coup[:] = COUPLING
        self.fast = np.full(self.nb, 50)
        self.ahead = 0.04
        self.over_talk = 2.0
        self.ratios: deque = deque(maxlen=50)

    def fall(self, ratio: np.ndarray, live: np.ndarray) -> np.ndarray:
        self.ratios.append(np.where(live, ratio, 0.0))
        rate = np.where(self.fast > 0, 0.2, 0.02)
        self.fast -= live & (self.fast > 0)
        return rate * (np.minimum(self.coup, np.max(self.ratios, axis=0)) - self.coup)


class WatchEcho(aec.EchoRemover):
    """The reference is laid out by what the watch says it played (lay)."""

    gain = GAIN  # not in the watch: a clipped echo is harder to remove

    def __init__(self, late_s: float):
        super().__init__(late_s=late_s)
        self.clock = MicTime()
        self.sup = WatchSuppressor()
        self.set_late(late_s)

    def played(self, at: float, pcm24: bytes) -> None:
        pass  # sent, not played yet

    def audible(self) -> bool:
        """The reply sounded within the last 0.5 s."""
        return bool(self.ref.get(self.clock.n / RATE - 0.5, RATE // 2).any())

    def flushed(self, now: float) -> None:
        # what the watch plays until the FLUSH arrives is still echo
        self.ref.cut(self.clock.n / RATE + 0.5)

    def lay(self, frame: int, reply: list, offset: int = 0) -> None:
        """reply (16 kHz frames) plays from microphone frame `frame` + offset samples on; nothing after it."""
        at = max(0, frame * SAMPLES + offset)
        ref = self.ref
        ref.cut(at / RATE)
        if not reply:
            return
        x = np.concatenate(reply)
        if ref.t0 is None or at / RATE - ref.t0 > (ref.buf.size + ref.keep) / RATE:
            ref.t0, ref.buf = at / RATE, np.zeros(0, np.float32)
        i = at - int(round(ref.t0 * RATE))
        if i < 0:
            x, i = x[-i:], 0
        if i + x.size > ref.buf.size:
            ref.buf = np.concatenate([ref.buf, np.zeros(i + x.size - ref.buf.size, np.float32)])
        ref.buf[i:i + x.size] = x
        if ref.buf.size > ref.keep:
            cut = ref.buf.size - ref.keep
            ref.buf = ref.buf[cut:]
            ref.t0 += cut / RATE


# --- the reply on its way to the watch ----------------------------------------


class Stream:
    """One uninterrupted piece of reply audio."""

    def __init__(self, number: int, boost: float = 0.0):
        self.number = number
        self.boost = boost
        self.encode = Encoder()
        self.resample = Resampler()
        self.loud = loud.Loud(boost) if boost > 0 else None
        self.rest = np.zeros(0, np.float32)
        self.pcm: list[np.ndarray] = []  # every frame, the echo's reference
        self.frames: list[bytes] = []
        self.sent = self.played = 0
        self.quiet = 0  # silent frames in a row
        self.closed = False  # complete
        self.end_sent = False
        self.at = self.report = time.monotonic()  # the last audio in; the last PLAYED (or frame sent)
        self.first_sent: Optional[float] = None
        self.started: Optional[float] = None

    def add(self, pcm24: bytes) -> None:
        self.at = time.monotonic()
        x = np.frombuffer(pcm24[: len(pcm24) // 2 * 2], "<i2").astype(np.float32)
        y = self.resample(x)
        self._frames(np.concatenate([self.rest, self.loud(y) if self.loud else y]))

    def _frames(self, x: np.ndarray) -> None:
        n = x.size // SAMPLES
        for k in range(n):
            f = np.clip(x[k * SAMPLES:(k + 1) * SAMPLES], -32768, 32767)
            silent = float(np.sqrt((f * f).mean())) < QUIET_RMS
            self.quiet = self.quiet + 1 if silent else 0
            if self.quiet > QUIET_FRAMES:
                continue
            self.pcm.append(np.zeros_like(f) if silent else f)  # silence makes no echo
            self.frames.append(self.encode(f))
        self.rest = x[n * SAMPLES:]

    def close(self) -> None:
        if not self.closed:
            self.closed = True
            if self.loud:
                self._frames(np.concatenate([self.rest, self.loud.flush()]))
            if self.rest.size:
                self._frames(np.pad(self.rest, (0, SAMPLES - self.rest.size)))

    @property
    def left(self) -> int:
        return len(self.frames) - self.played


class Said:
    """The text of one response of Sophon, and the reply frames that speak it."""

    PER_S = 15.0  # weight spoken in a second, until this one is complete

    def __init__(self, turn: int, response: Optional[str]):
        self.turn, self.response = turn, response
        self.text = ""
        self.start: Optional[int] = None  # the first frame, counted over all streams
        self.frames = 0
        self.complete = False
        self.shown = 0  # characters sent
        self.begun = False  # words were sent
        self.part = 0  # where the transcript that is coming in begins

    def whole(self, transcript: str) -> None:
        """A transcript is complete; a response can have several."""
        text = self.text[:self.part] + transcript
        if transcript and text.startswith(self.text[:self.shown]):
            self.text = text
        self.part = len(self.text)

    @staticmethod
    def weight(c: str) -> float:
        """How long a character takes to say, in letters."""
        return 8.0 if c in ".!?:" else 4.0 if c in ",;" else 4.0 if c.isdigit() else 0.0 if unicodedata.combining(c) else 1.0

    def due(self, frame: float) -> int:
        """How many characters are spoken when `frame` is at the speaker: whole words."""
        if self.start is None or frame <= self.start:
            return 0
        weights = np.cumsum([self.weight(c) for c in self.text])
        if not weights.size:
            return 0
        frames = self.frames if self.complete else max(self.frames, weights[-1] / self.PER_S * FPS)
        n = int(np.searchsorted(weights, weights[-1] * (frame - self.start) / max(frames, 1), side="right"))
        end = self.text.find(" ", n) + 1 or (len(self.text) if self.complete else 0)
        if 0 < end <= n + 30:
            return end  # with the word being said
        begin = self.text.rfind(" ", 0, n) + 1
        if not end and n - begin <= 30:
            return begin  # more of this word may come
        while 0 < n < len(self.text) and unicodedata.category(self.text[n])[0] == "M":
            n += 1  # no spaces (Thai): not between a letter and its marks
        return n


class Caption:
    """What the watch and the phone show of the reply."""

    LEAD = 0.4  # s a word is sent before it is spoken: the way to the display
    EVERY = 0.25  # s between messages
    MOST = 150  # bytes in one

    def __init__(self):
        self.said: deque[Said] = deque(maxlen=20)
        self.now: Optional[Said] = None  # whose audio comes in
        self.over: deque[str] = deque(maxlen=20)  # ids of dropped responses, whose last events may still come
        self.turn = 0  # whose text is on the display
        self.at = 0.0

    def begin(self, turn: int, response: Optional[str]) -> None:
        self.said.append(Said(turn, response))

    def of(self, response: Optional[str]) -> Optional[Said]:
        """Sophon may begin a response before the last words of another one."""
        newest = self.said[-1] if self.said else None
        if newest is not None and newest.response is None and response not in self.over:
            newest.response = response  # its beginning did not say
        return newest if response is None else next((s for s in self.said if s.response == response), None)

    def spoken(self, first: int, frames: int) -> None:
        """Reply frames are on their way to the speaker."""
        s = self.now
        if s is not None:
            s.start = first if s.start is None else s.start
            s.frames = first + frames - s.start

    def drop(self, everything: bool = True) -> None:
        """Not everything: a response none of whose audio came yet stays, it is still going to be spoken."""
        keep = [s for s in self.said if s.start is None and not everything]
        self.over.extend(s.response for s in self.said if s.response and s not in keep)
        self.said = deque(keep, maxlen=self.said.maxlen)
        self.now = self.now if self.now in self.said else None

    def pieces(self, frame: float) -> list[bytes]:
        """TEXT payloads that are due with `frame` at the speaker."""
        out = []
        for s in self.said:
            n = s.due(frame)
            text, s.shown = "".join(c if c.isprintable() else " " for c in s.text[s.shown:n]), max(s.shown, n)
            if not text.strip():
                continue
            anew, self.turn = s.turn != self.turn, s.turn
            if not s.begun:
                s.begun, text = True, ("" if anew else " ") + text.lstrip()  # after the last response of the same turn
            while text:
                part = text.encode()[: self.MOST].decode(errors="ignore")
                out.append(bytes([ANEW if anew else 0]) + part.encode())
                text, anew = text[len(part):], False
        while self.said and self.said[0].complete and self.said[0].shown >= len(self.said[0].text) and len(self.said) > 1:
            self.said.popleft()
        return out


class WatchSocket:
    """What device.Device takes for the Voice PE's WebSocket."""

    def __init__(self, ws: web.WebSocketResponse, session: int):
        self.ws, self.session = ws, session
        self.d: "WatchDevice" = None  # type: ignore[assignment]  (WatchDevice sets it)
        self.phase = "listening"
        self.ready = False  # Sophon's session is open
        self.streams: deque[Stream] = deque()
        self.number = 0
        self.last_state = (0, 0)
        self.state_at = 0.0
        self.final: Optional[int] = None  # the reason of the end, once it is decided
        self.wakeup = asyncio.Event()
        self.lock = asyncio.Lock()
        self.transport = None
        self.starts: list[float] = []  # s from a stream's first frame sent to its first PLAYED
        self.starved = 0
        self.boosts: list[float] = []
        self.caption = Caption()
        self.total = 0  # reply frames of all streams so far
        self.done = 0  # of these, in streams that are over

    @property
    def closed(self) -> bool:
        return self.ws.closed or self.final is not None

    async def send(self, kind: int, payload: bytes) -> None:
        if not self.ws.closed:
            try:
                await asyncio.wait_for(self.ws.send_bytes(bytes([kind, self.session]) + payload), SEND_S)
            except ConnectionError:  # the reader notices
                pass
            except asyncio.TimeoutError:  # a peer that does not read would keep its place for ever
                if self.transport is not None:
                    self.transport.abort()

    # device.Device's side

    async def send_str(self, s: str) -> None:
        ev = json.loads(s)
        if ev.get("type") != "phase" or ev.get("followup") is False:
            return  # errors and the end: WatchDevice.end_conversation
        self.phase = ev["value"]
        if self.phase == "listening":  # as the firmware: the queued reply is dropped
            await self.flush()
        await self.show()

    async def send_bytes(self, pcm24: bytes) -> None:
        if not self.streams or self.streams[-1].closed:
            self.number = self.number % 255 + 1
            self.streams.append(Stream(self.number, self.d.boost()))
            self.boosts.append(self.streams[-1].boost)
        s = self.streams[-1]
        before = len(s.frames)
        s.add(pcm24)
        self.caption.spoken(self.total, len(s.frames) - before)
        self.total += len(s.frames) - before
        self.wakeup.set()

    # the watch's side

    async def flush(self) -> None:
        async with self.lock:
            if self.streams and self.streams[0].sent:
                await self.send(FLUSH, bytes([self.streams[0].number]))
            self.streams.clear()
            self.done = self.total
            self.caption.drop(everything=False)  # an interruption is cancel_response()

    def state(self) -> tuple[int, int]:
        if self.streams:
            return SPEAKING, 0 if self.d.echo_mode else MIC_PAUSED
        if not self.ready:
            return CONNECTING, 0
        # "replying" with nothing to play: between the lead-in and the answer, or just after the answer
        busy = self.phase == "thinking" or self.phase == "replying" and not self.d.answered
        return (THINKING if busy else LISTENING), 0

    async def show(self) -> None:
        s, now = self.state(), time.monotonic()
        if self.final is None and (s != self.last_state or now - self.state_at >= LIFE_S):
            self.last_state, self.state_at = s, now
            await self.send(STATE, bytes(s))

    def finish(self, reason: int) -> None:
        """The end; a goodbye is still sent and played, anything else stops at once."""
        if self.final is None:
            self.final = reason
            if reason != GOODBYE:
                self.streams.clear()
                self.caption.drop()
            self.wakeup.set()

    def left_s(self) -> float:
        return sum(s.left for s in self.streams) / FPS

    async def run(self) -> None:
        """Paces the reply, shows the state, ends the connection."""
        end_by = None
        while not self.ws.closed:
            async with self.lock:
                await self.pump()
                await self.say()
            if self.final is None:
                await self.show()
            else:
                end_by = end_by or time.monotonic() + 15
                if not any(s.sent < len(s.frames) or not s.end_sent for s in self.streams) or time.monotonic() > end_by:
                    await self.say(everything=True)  # the watch plays the goodbye alone
                    await self.send(STATE, bytes([ENDED, self.final]))
                    return
            self.wakeup.clear()
            try:
                await asyncio.wait_for(self.wakeup.wait(), 0.05 if self.streams else 0.25)
            except asyncio.TimeoutError:
                pass

    async def say(self, everything: bool = False) -> None:
        """The words that are being spoken go to the displays."""
        now = time.monotonic()
        if not everything and now - self.caption.at < Caption.EVERY:
            return
        frame = float(self.done)
        if everything:
            frame = float("inf")
        elif self.streams:
            s = self.streams[0]
            if s.started is not None:
                frame += min(s.played + (now - s.report + Caption.LEAD) * FPS, s.sent)
        elif not self.d.replying:
            frame = float("inf")  # all of it was played
        for m in self.caption.pieces(frame):
            self.caption.at = now
            await self.send(TEXT, m)

    async def pump(self) -> None:
        now = time.monotonic()
        if self.streams and (now - self.streams[-1].at > CLOSE_AFTER or self.final is not None):
            s = self.streams[-1]
            before = len(s.frames)
            s.close()
            self.total += len(s.frames) - before
        while self.streams:
            s = self.streams[0]
            # Not in the middle of a message: a few frames now are worth less than full messages later.
            while s.sent < len(s.frames) and s.sent - s.played < AHEAD:
                part = s.frames[s.sent:s.sent + FRAMES_PER_MESSAGE]
                if s.first_sent is None:
                    s.first_sent = now
                if s.sent == s.played:
                    s.report = now
                await self.send(DOWN_AUDIO, struct.pack("<BHB", s.number, s.sent & 0xFFFF, len(part))
                                + b"".join(bytes([len(f)]) + f for f in part))
                s.sent += len(part)
            if s.closed and s.sent == len(s.frames) and not s.end_sent:
                s.end_sent = True
                await self.send(END, struct.pack("<BH", s.number, len(s.frames) & 0xFFFF))
            if not (s.end_sent and s.played >= len(s.frames)):
                if s.sent == s.played or now - s.report < STUCK_S:
                    return
                log.warning("%s the watch reports nothing about its speaker: %d of %d frames", self.d.peer, s.played, s.sent)
            self.streams.popleft()
            self.done += len(s.frames)

    def on_played(self, number: int, frames: int, queued: int, mic_frame: Optional[int],
                  offset: int = 0) -> None:
        s = self.streams[0] if self.streams else None
        if s is None or s.number != number or frames > s.sent:
            return  # of a reply that was dropped
        now = time.monotonic()
        if s.started is None and s.first_sent is not None:
            s.started = now
            self.starts.append(now - s.first_sent)
        if queued == 0 and s.played < frames < len(s.frames):
            self.starved += 1
        s.played, s.report = max(s.played, frames), now
        if mic_frame is not None and self.d.echo is not None:
            self.d.echo.lay(mic_frame, s.pcm[frames:s.sent] if queued else [], offset)
        self.d.serves()
        # Device's clock of the reply: silence, follow-up window and echo depend on when it is over
        self.d.play_end = now + self.left_s()
        self.wakeup.set()


# --- the conversation ---------------------------------------------------------


class Loudness:
    """The user's words at one level towards Sophon, whose detector starts at
    0.01 rms: an arm's distance and a soft voice are far apart. Starts high
    and falls at once, so a soft first word is not lost and a loud one is not
    clipped; rises slowly. What the noise gate calls room stays as it is.
    Once the user's level is known the gain stops at what they need, so a
    television far under them is not made as loud as they are."""

    TARGET = 0.1  # rms of a loud frame
    MOST = 8.0
    RISE = 1.012  # per 20 ms of speech: 5 dB/s
    USUAL = 0.6  # of TARGET: where the user's usual level ends up

    def __init__(self):
        self.gain = 4.0

    def __call__(self, frame: np.ndarray, speech: bool, usual_db: Optional[float] = None) -> np.ndarray:
        if not speech or not frame.size:
            return frame
        most = self.MOST if usual_db is None else min(self.MOST, max(1.0, self.USUAL * self.TARGET / 10 ** (usual_db / 20)))
        before = min(self.gain, most)
        rms, peak = float(np.sqrt((frame * frame).mean())) / 32768, float(np.abs(frame).max()) / 32768
        self.gain = min(before * self.RISE, most, max(1.0, self.TARGET / max(rms, 1e-6)), max(1.0, 0.9 / max(peak, 1e-6)))
        return frame * np.linspace(min(before, 0.99 / max(peak, 1e-6)), self.gain, frame.size, dtype=np.float32)


class Everyone:
    """Where Device has the speaker gate: on the owner's wrist, after a
    double tap, every voice goes on. That gate kept the owner out (0.12-0.34
    against their own first words) and cut sentences. Over a reply the echo
    remover alone decides, and nothing is made louder (nor what it left);
    in the reply's silent parts the user is heard as usual."""

    off, refs = True, ()

    def __init__(self, usual_db=lambda: None, echo=lambda: False):
        self.louder, self.usual_db, self.echo = Loudness(), usual_db, echo

    def wake(self) -> None:
        pass

    async def process(self, frames: list, playing: bool = False) -> list:
        playing = playing and self.echo()
        return [(f if playing else self.louder(f, speech, self.usual_db()), meta, False) for f, speech, meta in frames]


class WatchDevice(device.Device):
    tunable = (*device.TUNABLE, "loud", "loudNoise")

    def __init__(self, bridge, sock: WatchSocket, peer: str, opts: Optional[dict] = None, wakes: Optional[deque] = None,
                 learned: Optional[dict] = None):
        super().__init__(bridge, sock, peer, {**OPTS, **(opts or {})}, wakes=wakes)  # type: ignore[arg-type]
        self.sock = sock
        sock.d = self
        self.echo = WatchEcho(self.echo_late)
        # what an earlier conversation learned about this watch's echo
        self.learned = learned if learned is not None else {}
        if peer in self.learned:
            self.echo.sup.coup, self.echo.sup.fast = self.learned[peer]
        self.decode = Decoder()
        self.around: deque = deque(maxlen=5 * FPS)  # rms per microphone frame, no reply sounding
        self.seq0: Optional[int] = None  # the first microphone frame's sequence number
        self.next = 0  # the microphone frame expected next, counted from the first
        self.lost = 0
        self.began = self.heard = self.active_at = self.served_at = time.monotonic()
        self.spoke_at = float("-inf")  # the end of the last speech Sophon reported; Device forgets it with the turn
        self.tasks: dict[str, str] = {}  # call_id -> what Sophon asked for
        self.handed_over: list[str] = []  # of these, the ones the user talked over
        self.language = ""

    def apply_opts(self, o: dict) -> None:
        super().apply_opts(o)
        self.loud = min(max(float(o["loud"]), 0.0), 1.0)
        self.loud_noise = max(float(o["loudNoise"]), 0.0)

    def boost(self) -> float:
        """How loud the next piece of reply gets, from the quietest tenth of what the microphone heard outside replies."""
        if not self.loud_noise:
            return self.loud
        noise = float(np.percentile(self.around, 10)) if len(self.around) >= FPS // 2 else 0.0
        return self.loud * min(max(1 + np.log2(max(noise, 1e-6) / self.loud_noise) / 2, 0.0), 1.0)

    def new_speaker_gate(self):
        return Everyone(lambda: self.ref_db, self.echo.audible)

    def wrong_script(self, text: str, min_letters: int = 3) -> bool:
        """Never a sign of overheard speech here: an answer in the wrong language beats none."""
        return False

    def serves(self) -> None:
        """Sophon speaks or asks the assistant. Every voice is forwarded, so speech alone does not show that somebody
        talks to the watch; this does."""
        self.served_at = time.monotonic()

    def arm_quiet(self) -> None:
        super().arm_quiet()  # anew with every utterance; this one is not:
        if "unanswered" not in self.timers:
            self.timer("unanswered", 1.0, self.unanswered)

    async def unanswered(self) -> None:
        if not self.conv_open:
            return
        now = time.monotonic()
        if self.open_calls > 0 or self.awaiting_answer or self.play_end > now:
            self.serves()
        over = now - self.served_at - self.conv_idle - UNANSWERED_S
        # What is being said, or was just now, may be the user: Sophon gets the time to answer it, but not for ever.
        fresh = self.in_speech or self.open_resp > 0 or now - self.spoke_at < ANSWER_S
        if over < 0 or fresh and over < LAST_WORD_S:
            self.timer("unanswered", min(1.0, max(-over, 0.1)), self.unanswered)
            return
        await self.end_conversation("no speech for us: %.0f s of talk without an answer" % (now - self.served_at))

    async def quiet_over(self) -> None:
        """The silence clock starts when the last work for the user ended, also when Sophon never reported their speech."""
        now = time.monotonic()
        if self.busy() or self.replying:
            self.active_at = now
        left = max(self.active_at, self.play_end) + self.conv_idle - now
        if self.conv_open and left > 0:
            self.timer("quiet", min(left, 1.0), self.quiet_over)
            return
        await super().quiet_over()

    async def on_upstream(self, ev: dict) -> None:
        t = ev.get("type", "")
        if t == "response.function_call_arguments.done":
            self.tasks[str(ev.get("call_id") or "")] = str(ev.get("arguments") or "")[:300]
            self.serves()
        elif t == "input_audio_buffer.speech_stopped":
            self.spoke_at = time.monotonic()
        caption, dropped = self.sock.caption, self.dropping
        if t.endswith("audio.delta"):
            caption.now = caption.of(ev.get("response_id"))
        await super().on_upstream(ev)
        if t == "response.created":
            if not self.dropping:
                caption.begin(self.turn_id, (ev.get("response") or {}).get("id"))
            return
        s = caption.of(ev.get("response_id") or (ev.get("response") or {}).get("id"))
        if dropped or self.dropping or s is None or s.complete:
            pass
        elif t.endswith("audio_transcript.delta"):
            s.text += str(ev.get("delta") or "")
        elif t.endswith("audio_transcript.done"):
            s.whole(str(ev.get("transcript") or ""))
        elif t == "response.done":
            s.complete = True

    async def cancel_response(self) -> None:
        """What was not said yet never is."""
        self.sock.caption.drop()
        await super().cancel_response()

    async def up_send(self, ev: dict) -> None:
        """Sophon rewords a result before it speaks it and loses the language on the way, and it asks again for what it
        was interrupted in. Both go into its instructions, which it does read."""
        item = ev.get("item") or {}
        if item.get("type") == "function_call_output":
            told = (self.language, len(self.handed_over))
            output, task = str(item.get("output")), self.tasks.pop(str(item.get("call_id")), "")
            if output == device.STALE_RESULT and task:
                self.handed_over.append(task)
            elif (m := device.LANG_HINT_RE.match(output)) and m.group(1).replace(" ", "").isalpha():
                self.language = m.group(1)
            if told != (self.language, len(self.handed_over)):
                await super().up_send(self.instruct())
        await super().up_send(ev)

    def instruct(self) -> dict:
        note = device.CONVERSATION_NOTE
        if self.language:
            note += f"\nThe user is speaking {self.language}: answer in {self.language}, unless they change to another language.\n"
        if self.handed_over:
            note += "\nAlready passed on, so not to be added to a later request (it may have worked or not; if the user asks " \
                    "for it again, pass it on again): " + "; ".join(self.handed_over[-4:]) + "\n"
        ev = self.b.session_update()
        ev["session"]["instructions"] += note
        return ev

    def classify(self, start_ms: float, end_ms: float, why: str, learn: bool = True, loudest: bool = False) -> bool:
        """Nobody is room talk: the arm that was at the mouth hangs down in the next sentence."""
        lv = self.level_db(start_ms, end_ms, loudest) if learn and not self.over_reply else None
        if lv is not None:
            self.ref_hist = ([] if self.ref_db is None else self.ref_hist + [lv])[-5:] or [lv]
            self.ref_db = self.last_db = float(np.median(self.ref_hist))  # the echo remover's idea of the user's level
            log.info("%s %s: %.0f dBFS, usually %.0f", self.peer, why, lv, self.ref_db)
        return True

    async def open_upstream(self) -> bool:
        ok = await super().open_upstream()
        if ok:
            self.sock.ready = True
            await self.sock.show()
        return ok

    async def end_conversation(self, why: str, notify: bool = True) -> None:
        if not self.conv_open:
            return
        await super().end_conversation(why, notify)
        self.learned[self.peer] = (self.echo.sup.coup, self.echo.sup.fast)
        self.sock.finish(reason_of(why))
        starts = " ".join(f"{int(x * 1000)}" for x in self.sock.starts)
        log.info("%s watch: %d microphone frames, %d lost; reply sent -> playing: %s ms; ran dry %d times; made louder by %s",
                 self.peer, self.next, self.lost, starts or "-", self.sock.starved,
                 " ".join(f"{x:.1f}" for x in self.sock.boosts) or "-")

    def frame_of(self, seq: int) -> int:
        """A 16 bit sequence number -> the count from the conversation's first frame."""
        if self.seq0 is None:
            self.seq0 = seq
        want = (seq - self.seq0 - self.next + 0x8000) % 0x10000 - 0x8000
        return self.next + want

    async def on_audio(self, seq: int, frames: list[bytes]) -> None:
        gap = self.frame_of(seq) - self.next
        if gap < 0:
            return  # repeated
        pcm = []
        if gap > MAX_GAP:  # the microphone was closed (half duplex): time goes on without it
            self.seq0 = (self.seq0 + gap) & 0xFFFF
        else:
            self.lost += gap
            pcm = [self.decode(None) if k < 3 else bytes(2 * SAMPLES) for k in range(gap)]
        heard = [self.decode(f) for f in frames]
        pcm += heard
        self.next += len(pcm)
        if not (self.sock.streams or self.echo.audible()):
            for f in heard:
                x = np.frombuffer(f, "<i2").astype(np.float32)
                self.around.append(GAIN * float(np.sqrt((x * x).mean())) / 32768)
        await self.on_mic(b"".join(pcm))

    async def on_message(self, m: bytes) -> None:
        """Raises ValueError, IndexError or struct.error on a malformed message."""
        kind, body = m[0], m[2:]
        if m[1] != self.sock.session:
            return
        if kind == AUDIO:
            self.heard = time.monotonic()
            seq, count = struct.unpack_from("<HB", body)
            if count > MAX_FRAMES or (self.next + count) / FPS > time.monotonic() - self.began + EARLY_S:
                raise ValueError("too much audio")
            frames, at = [], 3
            for _ in range(count):
                n = body[at]
                if n == 0:
                    raise ValueError("empty frame")
                frames.append(body[at + 1:at + 1 + n])
                at += 1 + n
            if at > len(body):
                raise ValueError("truncated audio")
            await self.on_audio(seq, frames)
        elif kind == PLAYED:
            self.heard = time.monotonic()
            number, frames, queued, up = struct.unpack_from("<BHHH", body)
            # where within the two frames that was, in samples
            inside, up_inside = struct.unpack_from("<HH", body, 7) if len(body) >= 11 else (0, 0)
            self.sock.on_played(number, frames, queued, self.frame_of(up) if self.seq0 is not None else None,
                                min(up_inside, SAMPLES) - min(inside, SAMPLES))
        elif kind == STOP:
            await self.end_conversation(f"stopped on the watch ({body[0]})", notify=False)

    async def forward(self, pcm: bytes, raw: Optional[bytes] = None) -> None:
        # With raw, pcm went through WatchEcho and has GAIN. Every level Device compares has it.
        await super().forward(pcm if raw is not None or not pcm else louder(pcm), louder(raw) if raw else raw)

    async def watchdog(self) -> None:
        while self.conv_open:
            if time.monotonic() - self.heard > LOST_S:
                await self.end_conversation("connection lost", notify=False)
            await asyncio.sleep(0.25)


class Watches:
    """What outlives a conversation: per phone key."""

    def __init__(self, max_conns: int = MAX_CONNS):
        self.max_conns = max_conns
        self.open = 0
        self.current: dict[str, WatchDevice] = {}
        self.wakes: dict[str, deque] = {}
        self.learned: dict = {}


async def handle(bridge, req: web.Request, opts: Optional[dict], watches: Watches) -> web.StreamResponse:
    """The socket's permissions say who may connect; X-Device is the approved key pebble_linkd checked."""
    key = req.headers.get("X-Device", "")
    if not re.fullmatch("[0-9a-f]{64}", key):
        return web.Response(status=400)
    peer = "watch-" + key[:8]
    if watches.open >= watches.max_conns:
        log.warning("%s: more than %d conversations, refused", peer, watches.max_conns)
        return web.Response(status=429)
    watches.open += 1
    tasks: list[asyncio.Task] = []
    d = None
    ws = web.WebSocketResponse(max_msg_size=MAX_MSG)
    try:
        await ws.prepare(req)
        first = await asyncio.wait_for(ws.receive(), 5)
        m = first.data if first.type == WSMsgType.BINARY else b""
        if len(m) < 4 or m[0] != START:
            return ws
        sock = WatchSocket(ws, m[1])
        sock.transport = req.transport
        if m[2] != 1:
            await sock.send(STATE, bytes([ENDED, VERSION]))
            return ws
        d = WatchDevice(bridge, sock, peer, opts, watches.wakes.setdefault(peer, deque()), watches.learned)
        old = watches.current.get(peer)
        watches.current[peer] = d
        if old is not None:
            await old.end_conversation("replaced by a new conversation", notify=False)
        log.info("%s start: flags %d, battery %s", peer, m[3], m[4] if len(m) > 4 else "?")
        await d.on_text('{"type":"wake","src":"double tap","model":"-"}')
        if not d.conv_open:  # too many double taps a minute
            await sock.send(STATE, bytes([ENDED, BUSY]))
            return ws
        tasks = [asyncio.ensure_future(t) for t in (read(ws, d), sock.run(), d.watchdog())]
        await asyncio.wait(tasks[:2], return_when=asyncio.FIRST_COMPLETED)
        for t in tasks:
            if t.done() and not t.cancelled() and t.exception() is not None:
                log.warning("%s dropped: %r", peer, t.exception())
        return ws
    except asyncio.TimeoutError:
        return ws
    finally:
        watches.open -= 1
        if d is not None:
            await d.end_conversation("connection lost", notify=False)
            for t in tasks + list(d.bg):
                t.cancel()
            if watches.current.get(peer) is d:
                del watches.current[peer]
        if not ws.closed and ws.prepared:
            await ws.close()


async def read(ws: web.WebSocketResponse, d: WatchDevice) -> None:
    async for m in ws:
        if m.type == WSMsgType.BINARY and len(m.data) >= 2:
            await d.on_message(m.data)


def app(bridge, cfg: dict) -> web.Application:
    """GET /v1/watch, on a unix socket (default.nix)."""
    Speex.load()  # a missing library stops the service, not the first conversation
    assert HERE[0] in bridge.instructions, "bridge.INSTRUCTIONS changed: say here where the watch is"
    bridge.instructions = bridge.instructions.replace(*HERE)
    a = web.Application(client_max_size=4096)
    watches = Watches(int(cfg.get("maxConnections", MAX_CONNS)))
    opts = {k: cfg[k] for k in (*device.OPTS, *OPTS, "tuningFile") if k in cfg}

    async def watch(req):
        return await handle(bridge, req, opts, watches)
    a.router.add_get("/v1/watch", watch)

    async def stop(_):
        for d in list(watches.current.values()):  # the watch hears of a restart at once
            await d.end_conversation("engine closed", notify=False)
    a.on_shutdown.append(stop)
    return a
