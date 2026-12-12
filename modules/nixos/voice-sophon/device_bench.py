"""Bench client for the Voice PE listener (./device.py): plays the device's
side of the va_client protocol with WAV files, as the firmware would after
a wake word: `wake`, then mic PCM16 16 kHz in real time and silence, until
the bridge says phase idle. Saves the reply audio (24 kHz) per turn.

usage: device_bench.py URL TOKENFILE OUTDIR a.wav [b.wav ...]
"""
import asyncio, json, sys, time, wave
from pathlib import Path

import numpy as np
from aiohttp import ClientSession, WSMsgType

RATE = 16000
CHUNK = 320  # 20 ms


def load(path):
    w = wave.open(path)
    x = np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float32)
    if w.getnchannels() == 2:
        x = x.reshape(-1, 2).mean(axis=1)
    if w.getframerate() != RATE:
        n = int(len(x) * RATE / w.getframerate())
        x = np.interp(np.linspace(0, len(x) - 1, n), np.arange(len(x)), x)
    return x.astype("<i2").tobytes()


async def turn(ws, path, out):
    pcm = load(path)
    rec = {"wav": Path(path).name, "phases": [], "reply_bytes": 0}
    await ws.send_str(json.dumps({"type": "wake", "v": 2, "turn": Path(path).stem, "src": "bench"}))
    t0 = time.monotonic()
    audio = bytearray()
    mic_open = True
    sent = 0
    silence = b"\0" * (CHUNK * 2)
    deadline = t0 + 60
    done = False
    while time.monotonic() < deadline and not done:
        if mic_open:
            chunk = pcm[sent:sent + CHUNK * 2] or silence
            sent += CHUNK * 2
            await ws.send_bytes(chunk)
        if sent >= len(pcm) and "speech_end" not in rec:
            rec["speech_end"] = round(time.monotonic() - t0, 2)
        try:
            m = await ws.receive(timeout=max(0.001, t0 + sent / 2 / RATE - time.monotonic()))
        except asyncio.TimeoutError:
            continue
        rel = round(time.monotonic() - t0, 2)
        if m.type == WSMsgType.BINARY:
            if not audio:
                rec["first_audio"] = rel
            audio += m.data
        elif m.type == WSMsgType.TEXT:
            ev = json.loads(m.data)
            if ev.get("type") == "phase":
                rec["phases"].append([rel, ev["value"]])
                if ev["value"] == "replying":
                    mic_open = False  # the firmware gates its mic here
                if ev["value"] == "idle" and audio:
                    done = True
            elif ev.get("type") == "error":
                rec["error"] = ev
                done = True
        elif m.type in (WSMsgType.CLOSED, WSMsgType.ERROR):
            rec["error"] = "closed"
            break
    rec["reply_bytes"] = len(audio)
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
            await ws.send_str(json.dumps({"type": "start", "caps": ["ireason1"], "fw": "bench"}))
            for p in sys.argv[4:]:
                await turn(ws, p, out)
                await asyncio.sleep(1)


asyncio.run(main())
