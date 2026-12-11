"""Bench client for the voice-sophon bridge: streams WAV turns in real time
(24 kHz pcm16, silence between), records the events, saves the reply audio.

usage: bench_client.py URL TOKEN OUTDIR session1.json ...
  a session file: {"id": ..., "turns": [{"id", "wav", ...}]}; one WebSocket
  session per file, turns in order (code-switching sessions = several turns).
Per turn: end of speech -> first audio, tool calls (name, args, t), the
ask_hermes result (t), the answer's first audio after the result, transcript.
"""
import asyncio, base64, json, sys, time, wave
from pathlib import Path

import numpy as np
from aiohttp import ClientSession, WSMsgType

RATE = 24000
CHUNK = 480  # 20 ms


def load(path):
    w = wave.open(path)
    x = np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float32)
    if w.getframerate() != RATE:
        n = int(len(x) * RATE / w.getframerate())
        x = np.interp(np.linspace(0, len(x) - 1, n), np.arange(len(x)), x)
    return x.astype("<i2").tobytes()


async def run_session(url, token, out, sess):
    res = []
    async with ClientSession() as s:
        async with s.ws_connect(url, headers={"Authorization": f"Bearer {token}"}, max_msg_size=0) as ws:
            await ws.send_json({"type": "session.update", "session": {
                "audio": {"input": {"format": {"type": "audio/pcm", "rate": RATE}},
                          "output": {"format": {"type": "audio/pcm", "rate": RATE}}}}})
            state = {"turn": None}
            evq = asyncio.Queue()

            async def reader():
                async for m in ws:
                    if m.type == WSMsgType.TEXT:
                        await evq.put((time.monotonic(), json.loads(m.data)))
            rt = asyncio.ensure_future(reader())
            silence = b"\0" * (CHUNK * 2)
            for turn in sess["turns"]:
                pcm = load(turn["wav"])
                rec = {"id": turn["id"], "sess": sess["id"], "events": [], "calls": [], "results": [], "audio": bytearray(),
                       "text": "", "resp": 0}
                t_start = time.monotonic()
                # stream speech in real time, then silence until the turn is answered
                for i in range(0, len(pcm), CHUNK * 2):
                    await ws.send_json({"type": "input_audio_buffer.append", "audio": base64.b64encode(pcm[i:i + CHUNK * 2]).decode()})
                    await asyncio.sleep(max(0, t_start + (i / 2 + CHUNK) / RATE - time.monotonic()))
                t_end = time.monotonic()
                done_at = None; deadline = t_end + 45; first_audio = None; ans_audio = None; result_t = None
                open_resp = 0; last_ev = time.monotonic()
                k = 0
                while time.monotonic() < deadline:
                    await ws.send_json({"type": "input_audio_buffer.append", "audio": base64.b64encode(silence).decode()})
                    k += 1
                    await asyncio.sleep(max(0, t_end + k * CHUNK / RATE - time.monotonic()))
                    while not evq.empty():
                        t, ev = evq.get_nowait()
                        ty = ev.get("type", "")
                        last_ev = t
                        rel = round(t - t_end, 3)
                        if ty == "response.created":
                            open_resp += 1; rec["resp"] += 1
                        if ty == "response.output_audio.delta":
                            if first_audio is None:
                                first_audio = rel
                            if result_t is not None and ans_audio is None:
                                ans_audio = rel
                            rec["audio"] += base64.b64decode(ev["delta"])
                        elif ty in ("response.output_audio_transcript.delta", "response.output_text.delta"):
                            rec["text"] += ev.get("delta", "")
                        elif ty == "response.function_call_arguments.done":
                            rec["calls"].append({"t": rel, "name": ev.get("name"), "args": ev.get("arguments")})
                            rec["text"] += " ‖ "
                        elif ty == "bridge.ask_hermes.result":
                            result_t = rel; rec["results"].append({"t": rel, "output": ev.get("output")})
                        elif ty == "response.done":
                            open_resp -= 1
                            st = (ev.get("response") or {}).get("status")
                            rec["events"].append([rel, "done", st])
                            done_at = rel
                        elif ty == "error":
                            rec["events"].append([rel, "error", ev.get("error")])
                    # A tool call may follow its lead-in's response.done by a
                    # second or more: end the turn only after 3 s of quiet.
                    waiting = len(rec["calls"]) > len(rec["results"]) or (result_t is not None and ans_audio is None)
                    if done_at is not None and not waiting and open_resp <= 0 and time.monotonic() - last_ev > 3.0:
                        break
                rec.update(first_audio=first_audio, answer_audio=ans_audio if rec["calls"] else first_audio,
                           done=done_at, speech_s=round(len(pcm) / 2 / RATE, 2))
                Path(out, f"{sess['id']}-{turn['id']}.wav").parent.mkdir(parents=True, exist_ok=True)
                with wave.open(str(Path(out, f"{sess['id']}-{turn['id']}.wav")), "wb") as w:
                    w.setnchannels(1); w.setsampwidth(2); w.setframerate(RATE); w.writeframes(bytes(rec["audio"]))
                rec["audio_s"] = round(len(rec["audio"]) / 2 / RATE, 2)
                del rec["audio"]
                print(json.dumps(rec, ensure_ascii=False), flush=True)
                res.append(rec)
                # a little room silence before the next turn
                for _ in range(40):
                    await ws.send_json({"type": "input_audio_buffer.append", "audio": base64.b64encode(silence).decode()})
                    await asyncio.sleep(CHUNK / RATE)
            rt.cancel()
    return res


async def main():
    url, token, out = sys.argv[1], Path(sys.argv[2]).read_text().strip(), sys.argv[3]
    for f in sys.argv[4:]:
        for sess in json.loads(Path(f).read_text()):
            try:
                await run_session(url, token, out, sess)
            except Exception as e:
                print(json.dumps({"sess": sess["id"], "error": repr(e)}), flush=True)


asyncio.run(main())
