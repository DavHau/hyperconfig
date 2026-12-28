"""A simulated Pebble watch, for ./test_watch.py, the end-to-end test of
../pebble-link and as a bench client without any sound:

    VOICE_SOPHON_SPEEX=... watch_bench.py SOCKET OUTDIR a.wav [+2.0:b.wav ...]

One conversation on the listener's unix socket. Each WAV is spoken once the
reply before it has played; `+N:` = N s into the answer, over it (the first
stretch of reply that lasts that long, so not the lead-in). ECHO (env,
default 0.3) = the speaker's level at the microphone; NOISE=file.wav and
NOISE_RMS mix in the surroundings all the time; LINK_MS delays every message
each way (Bluetooth and mobile data) by that much, JITTER_MS more at random.
One JSON line per turn, times in s from the end of speech; the reply as heard
goes to OUTDIR.
"""

from __future__ import annotations

import asyncio
import json
import os
import random
import struct
import sys
import wave
from pathlib import Path

import numpy as np

import watch as w

SILENCE = np.zeros(w.SAMPLES, np.float32)


class SimWatch:
    """Microphone frames every 20 ms, a speaker with a queue of its own.

    send(bytes) is a coroutine function; what arrives goes into got()."""

    def __init__(self, send, session=7, echo=0.0, duplex=True):
        self.out, self.session, self.echo, self.duplex = send, session, echo, duplex
        self.mic = lambda: SILENCE  # the next 20 ms of what the microphone hears besides the echo
        self.seq = 65500  # wraps within the test
        self.enc = w.Encoder(8, 9800)
        self.loop = asyncio.get_running_loop()
        self.t0 = self.loop.time()
        self.events: list = []  # (t, kind, data)
        self.queue: list = []
        self.stream = self.played = self.got_frames = 0
        self.total = None
        self.playing = False
        self.max_queue = self.dry = 0
        self.dec = None
        self.heard: list = []  # what came out of the speaker
        self.silent = False  # out of range
        self.over = False
        self.text = ""  # on the display
        self.ever = ""  # everything that was ever shown

    async def send(self, kind, body=b""):
        await self.out(bytes([kind, self.session]) + body)

    async def start(self, version=1):
        await self.send(w.START, bytes([version, 7 if self.duplex else 5, 80]))

    def report(self):
        return self.send(w.PLAYED, struct.pack("<BHHHHH", self.stream, self.played, len(self.queue), self.seq & 0xFFFF, 0, 0))

    async def run(self):
        pair, due, n = [], self.loop.time(), 0
        while not self.over:
            due += 0.02
            await asyncio.sleep(max(0, due - self.loop.time()))
            if self.silent:
                continue
            x = self.mic().astype(np.float32)
            if not self.playing and self.queue and (len(self.queue) >= 10 or self.total is not None):
                self.playing = True
                self.log("play", self.stream)
                await self.report()
            if self.playing and self.queue:
                y = np.frombuffer(self.dec(self.queue.pop(0)), "<i2").astype(np.float32)
                self.heard.append(y)
                x = x + self.echo * y
                self.played += 1
                n += 1
                if n % 10 == 0 or not self.queue:
                    await self.report()
                if not self.queue:
                    self.playing = False
                    self.dry += self.total is None or self.played < self.total
                    self.log("quiet", self.played)
            pair.append(self.enc(np.clip(x, -32768, 32767)))
            self.seq += 1
            if len(pair) == 2:
                await self.send(w.AUDIO, struct.pack("<HB", (self.seq - 2) & 0xFFFF, 2) + b"".join(bytes([len(f)]) + f for f in pair))
                pair = []

    def got(self, m: bytes):
        kind, session, body = m[0], m[1], m[2:]
        assert session == self.session
        if kind == w.STATE:
            self.log("state", tuple(body))
            if body[0] == w.ENDED:
                self.text = ""
            self.over = self.over or body[0] == w.ENDED and body[1] != w.GOODBYE
        elif kind == w.DOWN_AUDIO:
            stream, seq, count = struct.unpack_from("<BHB", body)
            if stream != self.stream:
                assert not self.queue, "a new stream before the old one was played or flushed"
                self.stream, self.played, self.total, self.dec, self.got_frames = stream, 0, None, w.Decoder(), 0
            assert seq == self.got_frames, "reply frames missing"
            assert len(m) <= 656
            at = 4
            for _ in range(count):
                n = body[at]
                assert 0 < n <= 110
                self.queue.append(body[at + 1:at + 1 + n])
                at += 1 + n
            self.got_frames += count
            self.max_queue = max(self.max_queue, len(self.queue))
            self.log("audio", count)
        elif kind == w.TEXT:
            piece = body[1:].decode()
            self.text = piece if body[0] & w.ANEW else self.text + piece
            self.ever += piece
            self.log("text", (self.stream, self.played, piece))
        elif kind == w.FLUSH:
            self.queue, self.playing = [], False
            self.text = ""
            self.log("flush", body[0])
        elif kind == w.END:
            self.total = struct.unpack("<BH", body)[1]
            self.log("end", self.total)

    def log(self, kind, data):
        self.events.append((self.loop.time() - self.t0, kind, data))

    async def until(self, kind, data=None, timeout=6.0, start=0):
        """The index of the first such event from `start` on."""
        end = self.loop.time() + timeout
        while self.loop.time() < end:
            for i, e in enumerate(self.events[start:], start):
                if e[1] == kind and (data is None or e[2] == data):
                    return i
            await asyncio.sleep(0.01)
        shown = [(round(t, 2), k, d) for t, k, d in self.events if k != "audio"]
        raise AssertionError(f"no {kind} {data} within {timeout} s: {shown}")

    def states(self):
        out = []
        for _, k, d in self.events:
            if k == "state" and (not out or out[-1] != d):
                out.append(d)
        return out


def load(path) -> np.ndarray:
    f = wave.open(str(path))
    x = np.frombuffer(f.readframes(f.getnframes()), "<i2").astype(np.float32)
    if f.getframerate() != w.RATE:
        x = np.interp(np.arange(int(x.size * w.RATE / f.getframerate())) * (f.getframerate() / w.RATE), np.arange(x.size), x)
    return x.astype(np.float32)


class Voice:
    """The microphone of a SimWatch from WAV files, over a noisy place."""

    def __init__(self, noise=None, rms=0.0):
        self.now = np.zeros(0, np.float32)
        self.noise = noise
        if noise is not None:
            self.noise = noise * (rms * 32768 / (np.sqrt((noise ** 2).mean()) + 1e-9))
        self.at = 0

    def __call__(self):
        n = w.SAMPLES
        x = np.pad(self.now[:n], (0, max(0, n - self.now.size)))
        self.now = self.now[n:]
        if self.noise is not None:
            x = x + np.take(self.noise, np.arange(self.at, self.at + n), mode="wrap")
            self.at += n
        return x

    def say(self, x: np.ndarray) -> float:
        """Seconds until the last voiced sample."""
        self.now = x
        frames = np.sqrt((x[: x.size // 320 * 320].reshape(-1, 320) ** 2).mean(1))
        return float(np.nonzero(frames > frames.max() * 0.05)[0][-1] + 1) * 0.02


class Link:
    """Messages in order, each late by delay + up to jitter seconds."""

    def __init__(self, deliver, delay, jitter):
        self.q: asyncio.Queue = asyncio.Queue()
        self.deliver, self.delay, self.jitter = deliver, delay, jitter
        self.task = asyncio.ensure_future(self.run())

    async def send(self, m):
        self.q.put_nowait((asyncio.get_running_loop().time() + self.delay + random.random() * self.jitter, m))

    async def run(self):
        while True:
            at, m = await self.q.get()
            await asyncio.sleep(max(0, at - asyncio.get_running_loop().time()))
            r = self.deliver(m)
            if r is not None:
                await r


async def talk(x: SimWatch, voice: Voice, turns, out: Path):
    """Speaks the turns ([+N:]file); a JSON-able record per turn, and one for the end."""
    records = []
    await x.until("state", (w.LISTENING, 0), 15)
    mark = 0
    for i, turn in enumerate(turns):
        over = None
        if turn.startswith("+"):
            over, turn = turn[1:].split(":", 1)
        pcm = load(turn)
        if over is not None:
            limit = x.loop.time() + 60
            while not x.over and x.loop.time() < limit:
                start = max((t for t, k, _ in x.events[mark:] if k == "play"), default=None)
                if x.playing and start is not None and x.loop.time() - x.t0 - start >= float(over):
                    break
                await asyncio.sleep(0.01)
        mark, heard, dry = len(x.events), len(x.heard), x.dry
        begin = x.loop.time() - x.t0
        end = begin + voice.say(pcm)
        rec = {"wav": Path(turn).name}
        next_over = i + 1 < len(turns) and turns[i + 1].startswith("+")

        def after(kind, since):
            return next((e for e in x.events[mark:] if e[1] == kind and e[0] > since), None)

        limit = x.loop.time() + 60
        while not x.over and x.loop.time() < limit:
            now = x.loop.time() - x.t0
            if next_over and after("play", end):
                break
            answered = after("play", end)
            last = x.events[max((k for k, e in enumerate(x.events) if e[1] == "state"), default=0)]
            if answered and not x.playing and last[2][0] == w.LISTENING and now - last[0] < 60 and now > last[0] + 0.3:
                break
            if last[2] == (w.ENDED, w.GOODBYE) and not x.queue:
                break
            await asyncio.sleep(0.02)
        first = after("play", end)
        rec["first_audio"] = round(first[0] - end, 2) if first else None
        if over is not None:
            cut = after("flush", begin)
            rec["cut_after"] = round(cut[0] - begin, 2) if cut else None
        rec["states"] = [[round(t - end, 2), d[0]] for k, (t, kind, d) in enumerate(x.events[mark:]) if kind == "state"
                         and (k == 0 or d[0] != next((e[2][0] for e in reversed(x.events[:mark + k]) if e[1] == "state"), None))]
        said = x.heard[heard:]
        rec["reply_s"] = round(len(said) * 0.02, 2)
        rec["ran_dry"] = x.dry - dry
        with wave.open(str(out / f"{i}-{Path(turn).stem}-reply.wav"), "wb") as f:
            f.setnchannels(1), f.setsampwidth(2), f.setframerate(w.RATE)
            f.writeframes(np.concatenate(said or [SILENCE]).astype("<i2").tobytes())
        records.append(rec)
        print(json.dumps(rec), flush=True)
        if x.over or x.events[-1][2] == (w.ENDED, w.GOODBYE):
            break
    try:
        await x.until("state", (w.ENDED, w.GOODBYE), 0.1)
    except AssertionError:
        limit = x.loop.time() + 30
        while not x.over and x.loop.time() < limit:
            await asyncio.sleep(0.05)
    quiet = max((t for t, k, _ in x.events if k == "quiet"), default=0)
    ends = [(t, d) for t, k, d in x.events if k == "state" and d[0] == w.ENDED]
    rec = {"ended": ends[0][1][1] if ends else None, "after_reply_s": round(ends[0][0] - quiet, 2) if ends else None}
    records.append(rec)
    print(json.dumps(rec), flush=True)
    return records


async def main(sock, out, turns):
    from aiohttp import ClientSession, UnixConnector

    env = os.environ
    Path(out).mkdir(parents=True, exist_ok=True)
    delay, jitter = float(env.get("LINK_MS", 0)) / 1000, float(env.get("JITTER_MS", 0)) / 1000
    async with ClientSession(connector=UnixConnector(sock)) as http:
        async with http.ws_connect("http://x/v1/watch", headers={"X-Device": "be" * 32}) as ws:
            async def send(m):
                if not ws.closed:
                    await ws.send_bytes(m)
            up = Link(send, delay, jitter)
            x = SimWatch(up.send, echo=float(env.get("ECHO", 0.3)))
            down = Link(x.got, delay, jitter)
            voice = x.mic = Voice(load(env["NOISE"]) if env.get("NOISE") else None, float(env.get("NOISE_RMS", 0.02)))

            async def receive():
                async for m in ws:
                    await down.send(m.data)
            tasks = [asyncio.ensure_future(t) for t in (receive(), x.run())]
            await x.start()
            await talk(x, voice, turns, Path(out))
            for t in tasks + [up.task, down.task]:
                t.cancel()


if __name__ == "__main__":
    asyncio.run(main(sys.argv[1], sys.argv[2], sys.argv[3:]))
