"""Bench client for the Voice PE listener (./device.py): plays the device's
side of the va_client protocol with WAV files, as the firmware does after a
wake word: `wake`, then mic PCM16 16 kHz in real time in 16 ms frames (the
device's size) and silence, until the listener says phase idle; phases are
read the way the firmware reads them (substring '"value":"<phase>"'), the
mic gate closes on "replying". Saves the reply audio (24 kHz) per turn and prints one JSON line per
turn: times in s after the wake, the end of the speech in the WAV, the
reply audio bursts ([start, seconds of audio]; a gap > 0.4 s between frames
starts a new burst: lead-in vs answer) and the reply's length.

usage: device_bench.py URL TOKENFILE OUTDIR a.wav [b.wav ...]
"""
import asyncio, json, sys, time, wave
from pathlib import Path

import numpy as np
from aiohttp import ClientSession, WSMsgType

RATE = 16000
CHUNK = 256  # 16 ms: the device's mic frame
PHASES = ("listening", "thinking", "replying", "idle")


def load(path):
    w = wave.open(path)
    x = np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float32)
    if w.getnchannels() == 2:
        x = x.reshape(-1, 2).mean(axis=1)
    if w.getframerate() != RATE:
        n = int(len(x) * RATE / w.getframerate())
        x = np.interp(np.linspace(0, len(x) - 1, n), np.arange(len(x)), x)
    return x.astype("<i2").tobytes()


def speech_end(pcm):
    """End of the last voiced 20 ms frame of the WAV, in s."""
    x = np.frombuffer(pcm, "<i2").astype(np.float32) / 32768
    n = len(x) // 320
    if n == 0:
        return 0.0
    rms = np.sqrt((x[: n * 320].reshape(n, 320) ** 2).mean(axis=1))
    voiced = np.nonzero(rms > max(0.01, rms.max() * 0.05))[0]
    return round(float((voiced[-1] + 1) * 320 / RATE), 2) if voiced.size else 0.0


async def turn(ws, path, out, settle=3.0):
    pcm = load(path)
    rec = {"wav": Path(path).name, "speech_end": speech_end(pcm), "phases": [], "bursts": []}
    await ws.send_str(json.dumps({"type": "wake", "v": 2, "turn": Path(path).stem, "src": "bench"}))
    t0 = time.monotonic()
    audio = bytearray()
    mic_open = True
    sent = 0
    silence = b"\0" * (CHUNK * 2)
    deadline = t0 + 60
    t_idle = None
    last_rx = None
    while time.monotonic() < deadline:
        if mic_open:
            chunk = pcm[sent:sent + CHUNK * 2] or silence
            sent += CHUNK * 2
            await ws.send_bytes(chunk)
        try:
            wait = t0 + sent / 2 / RATE - time.monotonic() if mic_open else 0.05
            m = await ws.receive(timeout=max(0.001, wait))
        except asyncio.TimeoutError:
            if t_idle is not None and time.monotonic() - t_idle > settle:
                break  # idle, and nothing more came: the turn is over
            continue
        now = time.monotonic()
        rel = round(now - t0, 2)
        if m.type == WSMsgType.BINARY:
            if last_rx is None or now - last_rx > 0.4:
                rec["bursts"].append([rel, 0])
            rec["bursts"][-1][1] += len(m.data)
            last_rx = now
            audio += m.data
        elif m.type == WSMsgType.TEXT:
            p = next((p for p in PHASES if '"value":"%s"' % p in m.data), None)
            if p:
                rec["phases"].append([rel, p])
                if p in ("replying", "idle"):
                    mic_open = False  # the firmware gates its mic here
                if p == "idle":
                    t_idle = now
            elif '"type":"error"' in m.data:
                rec["error"] = m.data
                break
        elif m.type in (WSMsgType.CLOSED, WSMsgType.ERROR):
            rec["error"] = "closed"
            break
    for bu in rec["bursts"]:
        bu[1] = round(bu[1] / 2 / 24000, 2)  # bytes -> s of audio
    rec["reply_s"] = round(len(audio) / 2 / 24000, 2)
    with wave.open(str(Path(out, Path(path).stem + "-reply.wav")), "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(24000); w.writeframes(bytes(audio))
    print(json.dumps(rec), flush=True)


async def main():
    url, token, out = sys.argv[1], Path(sys.argv[2]).read_text().strip(), sys.argv[3]
    Path(out).mkdir(parents=True, exist_ok=True)
    async with ClientSession() as s:
        async with s.ws_connect(url, headers={"Authorization": f"Bearer {token}"}, max_msg_size=0) as ws:
            print("hello:", (await ws.receive(timeout=5)).data, flush=True)
            print("phase:", (await ws.receive(timeout=5)).data, flush=True)  # idle on connect
            await ws.send_str(json.dumps({"type": "start", "caps": ["ireason1"], "fw": "bench"}))
            for p in sys.argv[4:]:
                await turn(ws, p, out)


asyncio.run(main())
