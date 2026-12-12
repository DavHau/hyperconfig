"""Bench client for the Voice PE listener (./device.py): plays the device's
side of the va_client protocol (with `barge_in: true`) with WAV files.

One `wake`, then ONE conversation: each WAV is a turn, spoken into the mic
(PCM16 16 kHz in real time, 16 ms frames, the device's size) once the
previous reply is over (phase idle + the reply's playback + the firmware's
1.5 s follow-up delay), without a new wake word. The mic streams all the
time, as the firmware does with barge_in; while a reply "plays" (its audio
duration from its arrival) the mic carries ECHO x the reply (the XMOS AEC
leaves about a tenth of the speaker). A WAV given as `+N:file.wav` is a
barge-in: spoken N s into the previous turn's answer (its first stretch of
reply audio longer than 3 s, not the lead-in), over that answer. After the last turn: silence until the conversation is over
(idle with "followup":false) or the follow-up window (follow_up_ms)
expires, then `flush` as the firmware sends it. ROOM (env, rms, default 0)
adds the room's noise to the mic all the time, as the device's AGC'd
channel carries it (0.015-0.02 in the living room), between the turns too.

Phases are read as the firmware reads them (substring '"value":"<phase>"').
Prints one JSON line per turn: times in s after the turn's speech start,
the speech end in the WAV, phases, the reply audio bursts ([start, s of
audio]), "first_audio" = speech end -> first reply audio, and for a
barge-in "barge_cut" = barge speech start -> the listener's "listening"
(the cut). Saves the reply audio per turn.

A WAV given as `~N:file.wav` is room talk: other people in the room,
scaled to N dB under the first turn's level (the waker), spoken in the
follow-up window after the previous reply; it must NOT be answered: its
line reports the reply audio that came within 2.5 s after it ("answered":
bytes, 0 = not answered) and whether the device saw "listening".
The last line reports how the conversation ended and how long after the
last reply had played ("after_play_s").

usage: device_bench.py URL TOKENFILE OUTDIR a.wav [+2.0:b.wav ~12:room.wav ...]
"""
import asyncio, json, os, sys, time, wave
from pathlib import Path

import numpy as np
from aiohttp import ClientSession, WSMsgType

RATE = 16000
CHUNK = 256  # 16 ms: the device's mic frame
SILENCE = b"\0" * CHUNK * 2
PHASES = ("listening", "thinking", "replying", "idle")
ECHO = 0.1  # the speaker's leak into the mic after the XMOS AEC
OPEN_DELAY = 1.5  # the firmware's delay before its follow-up window opens
ROOM = float(os.environ.get("ROOM", "0"))  # the room's noise on the mic (rms, full scale 1.0)


def load(path):
    w = wave.open(path)
    x = np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float32)
    if w.getnchannels() == 2:
        x = x.reshape(-1, 2).mean(axis=1)
    if w.getframerate() != RATE:
        n = int(len(x) * RATE / w.getframerate())
        x = np.interp(np.linspace(0, len(x) - 1, n), np.arange(len(x)), x)
    return x.astype("<i2").tobytes()


def p90(pcm):
    x = np.frombuffer(pcm, "<i2").astype(np.float32) / 32768
    n = len(x) // 320
    rms = np.sqrt((x[: n * 320].reshape(n, 320) ** 2).mean(axis=1))
    return float(np.percentile(rms[rms > max(0.005, rms.max() * 0.05)], 90))


def scaled(pcm, gain):
    x = np.frombuffer(pcm, "<i2").astype(np.float32) * gain
    return np.clip(x, -32768, 32767).astype("<i2").tobytes()


def speech_end(pcm):
    """End of the last voiced 20 ms frame of the WAV, in s."""
    x = np.frombuffer(pcm, "<i2").astype(np.float32) / 32768
    n = len(x) // 320
    if n == 0:
        return 0.0
    rms = np.sqrt((x[: n * 320].reshape(n, 320) ** 2).mean(axis=1))
    voiced = np.nonzero(rms > max(0.01, rms.max() * 0.05))[0]
    return round(float((voiced[-1] + 1) * 320 / RATE), 2) if voiced.size else 0.0


def answer_start(events):
    """Start of the first burst of reply audio (gap > 0.4 s) holding more
    than 3 s of audio (the answer, not the lead-in), or None."""
    start = last = None
    n = 0
    for t, k, nb in events:
        if k != "pcm":
            continue
        if last is None or t - last > 0.4:
            start, n = t, 0
        n += nb
        last = t
        if n > 3 * 48000:
            return start
    return None


class Device:
    def __init__(self, ws):
        self.ws = ws
        self.follow_up = 0.0
        self.play = []  # reply PCM at 16 kHz not yet "played" (its echo goes into the mic)
        self.play_until = 0.0
        self.events = []  # (t, kind, data)
        self.over = False
        self.audio = bytearray()
        self.rng = np.random.default_rng(0)

    async def recv(self):
        async for m in self.ws:
            now = time.monotonic()
            if m.type == WSMsgType.BINARY:
                self.audio += m.data
                x = np.frombuffer(m.data, "<i2").astype(np.float32)
                self.play.append(x[::3])  # 24 -> 16 kHz, rough: only its level matters
                self.play_until = max(now, self.play_until) + len(m.data) / 48000
                self.events.append((now, "pcm", len(m.data)))
                continue
            if m.type != WSMsgType.TEXT:
                break
            p = next((p for p in PHASES if '"value":"%s"' % p in m.data), None)
            self.events.append((now, p or "text", m.data))
            if '"type":"error"' in m.data or '"followup":false' in m.data:
                self.over = True
            if p == "listening":  # the firmware flushes its queue (barge-in cut-over)
                self.play, self.play_until = [], now

    def echo(self, n):
        """n samples of the reply's echo (what plays now)."""
        out = np.zeros(n, np.float32)
        if time.monotonic() >= self.play_until:
            self.play = []
            return out
        i = 0
        while i < n and self.play:
            x = self.play[0]
            k = min(n - i, x.size)
            out[i:i + k] = x[:k] * ECHO
            i += k
            self.play[0] = x[k:]
            if not self.play[0].size:
                self.play.pop(0)
        return out

    def room(self, n):
        """n samples of the room (ROOM rms of noise, all the time: the AGC'd
        mic channel never goes silent)."""
        if ROOM <= 0:
            return np.zeros(n, np.float32)
        return self.rng.normal(0, ROOM * 32768, n).astype(np.float32)

    async def mic(self, pcm=b"", until=None):
        """Stream pcm (then silence until `until`() holds, if given) in real
        time, with the echo mixed in."""
        sent = 0
        t0 = time.monotonic()
        while True:
            chunk = np.frombuffer(pcm[sent:sent + CHUNK * 2], "<i2").astype(np.float32)
            if chunk.size < CHUNK:
                if until is None or until():
                    return
                chunk = np.pad(chunk, (0, CHUNK - chunk.size))
            x = np.clip(chunk + self.echo(CHUNK) + self.room(CHUNK), -32768, 32767).astype("<i2")
            await self.ws.send_bytes(x.tobytes())
            sent += CHUNK * 2
            await asyncio.sleep(max(0.0, t0 + sent / 2 / RATE - time.monotonic()))


async def main():
    url, token, out = sys.argv[1], Path(sys.argv[2]).read_text().strip(), sys.argv[3]
    Path(out).mkdir(parents=True, exist_ok=True)
    async with ClientSession() as s:
        async with s.ws_connect(url, headers={"Authorization": f"Bearer {token}"}, max_msg_size=0) as ws:
            hello = (await ws.receive(timeout=5)).data
            print("hello:", hello, flush=True)
            print("phase:", (await ws.receive(timeout=5)).data, flush=True)
            dev = Device(ws)
            try:
                dev.follow_up = int(hello.split('"follow_up_ms":')[1].split("}")[0].split(",")[0]) / 1000
            except (IndexError, ValueError):
                pass
            rx = asyncio.ensure_future(dev.recv())
            await ws.send_str(json.dumps({"type": "start", "caps": ["ireason1"], "fw": "bench"}))
            await ws.send_str(json.dumps({"type": "wake", "v": 2, "turn": "bench", "src": "bench"}))
            prev = 0  # events index where the previous turn started
            ref = None  # the waker's level (the first turn's p90)
            for n, arg in enumerate(sys.argv[4:]):
                barge = None
                room_db = None
                if arg.startswith("+"):
                    barge, arg = float(arg[1:].split(":", 1)[0]), arg.split(":", 1)[1]
                elif arg.startswith("~"):
                    room_db, arg = float(arg[1:].split(":", 1)[0]), arg.split(":", 1)[1]
                pcm = load(arg)
                if ref is None:
                    ref = p90(pcm)
                if dev.over:
                    print(json.dumps({"wav": Path(arg).name, "error": "conversation over"}), flush=True)
                    break
                if room_db is not None:
                    # room talk: as the window opens, then 2.5 s of the room
                    # (Sophon's reply to it would come within that); nothing
                    # of it may be answered
                    pcm = scaled(pcm, ref * 10 ** (-room_db / 20) / p90(pcm))
                    mark = len(dev.events)
                    await dev.mic(SILENCE, until=lambda: time.monotonic() > max(dev.play_until, 0) + OPEN_DELAY + 0.2)
                    t0 = time.monotonic()
                    a0 = len(dev.audio)
                    await dev.mic(pcm)
                    t_end = time.monotonic() + 2.5
                    await dev.mic(b"", until=lambda: time.monotonic() > t_end or dev.over)
                    ev = dev.events[mark:]
                    print(json.dumps({"wav": Path(arg).name, "room_db": -room_db, "answered": len(dev.audio) - a0,
                                      "listening": any(k == "listening" for _, k, _ in ev),
                                      "phases": [[round(t - t0, 2), k] for t, k, _ in ev if k in PHASES],
                                      "over": dev.over}, ensure_ascii=False), flush=True)
                    continue
                if barge is not None:
                    # the previous turn's reply audio, then talk over it
                    first = None
                    wait_until = time.monotonic() + 40
                    while first is None and not dev.over and time.monotonic() < wait_until:
                        first = answer_start(dev.events[prev:])
                        await dev.mic(SILENCE)
                    while first is not None and time.monotonic() < first + barge:
                        await dev.mic(SILENCE)
                mark = len(dev.events)
                prev = mark
                t0 = time.monotonic()
                rec = {"wav": Path(arg).name, "speech_end": speech_end(pcm)}
                end_t = t0 + rec["speech_end"]
                start_audio = len(dev.audio)
                deadline = t0 + 60

                def done():
                    if dev.over or time.monotonic() > deadline:
                        return True
                    if barge is None and n + 1 < len(sys.argv) - 4 and sys.argv[4 + n + 1].startswith("+"):
                        # the next turn barges in: return once this answer has started
                        return answer_start(dev.events[mark:]) is not None
                    # its reply's idle (after the speech end: a late idle of the
                    # room talk before it is not this turn's)
                    idle = [e for e in dev.events[mark:] if e[1] == "idle" and e[0] > end_t]
                    return bool(idle) and time.monotonic() > max(idle[-1][0], dev.play_until) + OPEN_DELAY + 0.3
                await dev.mic(pcm, until=done)
                ev = dev.events[mark:]
                rec["phases"] = [[round(t - t0, 2), k] for t, k, _ in ev if k in PHASES]
                bursts, last = [], None
                for t, k, nb in ev:
                    if k == "pcm":
                        if last is None or t - last > 0.4:
                            bursts.append([round(t - t0, 2), 0])
                        bursts[-1][1] += nb
                        last = t
                for bu in bursts:
                    bu[1] = round(bu[1] / 2 / 24000, 2)
                rec["bursts"] = bursts
                fa = next((t for t, k, _ in ev if k == "pcm" and t > end_t), None)
                rec["first_audio"] = round(fa - end_t, 2) if fa else None
                if barge is not None:
                    cut = next((t for t, k, _ in ev if k == "listening"), None)
                    rec["barge_cut"] = round(cut - t0, 2) if cut else None
                errs = [x for _, k, x in ev if k == "text" and '"type":"error"' in x]
                if errs:
                    rec["error"] = errs[0]
                rec["over"] = dev.over
                with wave.open(str(Path(out, f"{n}-{Path(arg).stem}-reply.wav")), "wb") as w:
                    w.setnchannels(1); w.setsampwidth(2); w.setframerate(24000)
                    w.writeframes(bytes(dev.audio[start_audio:]))
                print(json.dumps(rec, ensure_ascii=False), flush=True)
            # silence until the conversation ends: by the listener, or the
            # follow-up window expires (flush, as the firmware sends it)
            t_end = time.monotonic()
            played = max(t_end, dev.play_until)
            await dev.mic(b"", until=lambda: dev.over or time.monotonic() > played + OPEN_DELAY + dev.follow_up)
            if not dev.over:
                await ws.send_str('{"type":"flush"}')
            t_over = time.monotonic()
            await asyncio.sleep(0.5)
            print(json.dumps({"end": "listener" if dev.over else "window expired (flush)",
                              "after_s": round(t_over - t_end, 2), "after_play_s": round(t_over - played, 2)}),
                  flush=True)
            rx.cancel()


asyncio.run(main())
