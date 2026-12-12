"""Unit tests of the Voice PE listener (./device.py via bridge.device_app)
with a fake Sophon and a fake ask socket: token, hello, no Sophon session
before a wake, the forced session, mic audio resampled 16 -> 24 kHz, phases
for the LED ring and mic gate, reply PCM in frames of at most 4800 bytes,
the ask_hermes round trip and idle after the answer.
Run: python -m pytest test_device.py"""

import asyncio
import base64
import json

import numpy as np
from aiohttp import WSMsgType, web
from aiohttp.test_utils import TestClient, TestServer

import bridge as b
import device as d


def run(coro):
    return asyncio.run(coro)


def test_resampler_rate_and_continuity():
    r = d.Resampler()
    t = np.arange(16000) / 16000
    x = (np.sin(2 * np.pi * 440 * t) * 10000).astype("<i2")
    out = b"".join(r(x[i:i + 320].tobytes()) for i in range(0, x.size, 320))
    y = np.frombuffer(out, "<i2").astype(np.float32)
    assert abs(y.size - 24000) <= 2
    # Output n sits at input position 2n/3 - 1 (one sample of priming delay),
    # chunked exactly like one linear interpolation over the whole signal.
    ref = np.interp(np.arange(y.size) * 2 / 3 - 1, np.arange(x.size), x.astype(float))
    assert np.max(np.abs(y - ref)) <= 1


async def setup(tmp_path):
    seen = {"up": [], "ask": [], "sessions": 0}

    async def fake_sophon(req):
        seen["sessions"] += 1
        ws = web.WebSocketResponse()
        await ws.prepare(req)
        audio = 0
        async for m in ws:
            ev = json.loads(m.data)
            seen["up"].append(ev)
            t = ev["type"]
            if t == "input_audio_buffer.append":
                audio += len(base64.b64decode(ev["audio"]))
                if audio >= 4800 and not seen.get("turn"):
                    seen["turn"] = True
                    await ws.send_json({"type": "input_audio_buffer.speech_started"})
                    await ws.send_json({"type": "input_audio_buffer.speech_stopped"})
                    await ws.send_json({"type": "response.created"})
                    await ws.send_json({"type": "response.done"})  # the lead-in ends first...
                    await asyncio.sleep(0.1)  # ...its tool call follows (within idleGrace)
                    await ws.send_json({"type": "response.function_call_arguments.done", "call_id": "c1",
                                        "name": "ask_hermes", "arguments": json.dumps({"task": "weather in Chiang Mai"})})
            elif t == "conversation.item.create":
                await ws.send_json({"type": "response.created"})
                pcm = base64.b64encode(b"\x01\x00" * 6000).decode()  # 12000 bytes
                await ws.send_json({"type": "response.output_audio.delta", "delta": pcm})
                await ws.send_json({"type": "response.done"})
        return ws

    async def fake_ask(req):
        body = await req.json()
        seen["ask"].append(body["text"])
        return web.json_response({"reply": "Sunny, 31 degrees.", "language": "English"})

    sophon = web.Application()
    sophon.router.add_get("/v1/realtime", fake_sophon)
    s_srv = TestServer(sophon)
    await s_srv.start_server()
    ask = web.Application()
    ask.router.add_post("/v1/ask", fake_ask)
    sock = str(tmp_path / "ask.sock")
    runner = web.AppRunner(ask)
    await runner.setup()
    await web.UnixSite(runner, sock).start()
    tok = tmp_path / "token"
    tok.write_text("t0k")
    cfg = {"upstream": f"ws://127.0.0.1:{s_srv.port}/v1/realtime", "askSocket": sock, "tokenFile": str(tok),
           "idleClose": 0.3, "idleGrace": 0.2}
    client = TestClient(TestServer(b.device_app(cfg)))
    await client.start_server()
    return client, seen, (s_srv, runner)


async def teardown(client, rest):
    await client.close()
    await rest[0].close()
    await rest[1].cleanup()


def test_token_required(tmp_path):
    async def t():
        c, seen, rest = await setup(tmp_path)
        assert (await c.get("/v1/device")).status == 401
        assert (await c.get("/v1/device", headers={"Authorization": "Bearer nope"})).status == 401
        assert seen["sessions"] == 0
        await teardown(c, rest)
    run(t())


def test_turn_end_to_end(tmp_path):
    async def t():
        c, seen, rest = await setup(tmp_path)
        ws = await c.ws_connect("/v1/device", headers={"Authorization": "Bearer t0k"})
        hello = json.loads((await ws.receive(timeout=5)).data)
        assert hello["type"] == "hello"
        await ws.send_str(json.dumps({"type": "start", "caps": ["ireason1", "utt1"]}))
        await ws.send_bytes(b"\0" * 640)  # mic audio before any wake: dropped, no session
        await asyncio.sleep(0.2)
        assert seen["sessions"] == 0
        await ws.send_str(json.dumps({"type": "wake", "v": 2, "turn": "x-1", "src": "wake_word"}))
        for _ in range(12):
            await ws.send_bytes(b"\x10\x00" * 320)  # 20 ms at 16 kHz
            await asyncio.sleep(0.01)
        phases, pcm, frames = [], 0, []
        while "idle" not in phases[1:] if phases else True:
            m = await ws.receive(timeout=5)
            if m.type == WSMsgType.BINARY:
                pcm += len(m.data)
                frames.append(len(m.data))
            elif m.type == WSMsgType.TEXT:
                ev = json.loads(m.data)
                if ev.get("type") == "phase":
                    phases.append(ev["value"])
        assert phases == ["idle", "listening", "thinking", "replying", "idle"]
        assert pcm == 12000 and max(frames) <= 4800
        assert seen["ask"] == ["weather in Chiang Mai"]
        ups = [e for e in seen["up"] if e["type"] == "session.update"]
        assert ups[0]["session"]["instructions"] == b.INSTRUCTIONS
        assert [x["name"] for x in ups[0]["session"]["tools"]] == ["ask_hermes"]
        assert ups[0]["session"]["audio"]["input"]["format"]["rate"] == 24000
        appended = sum(len(base64.b64decode(e["audio"])) for e in seen["up"] if e["type"] == "input_audio_buffer.append")
        assert abs(appended - 12 * 640 * 3 // 2) <= 8  # 16 kHz in, 24 kHz up
        outs = [e for e in seen["up"] if e["type"] == "conversation.item.create"]
        assert outs[0]["item"]["output"].endswith("Sunny, 31 degrees.")
        await asyncio.sleep(0.6)  # idleClose 0.3 s: the Sophon session is closed
        before = seen["sessions"]
        await ws.send_str(json.dumps({"type": "wake", "v": 2, "turn": "x-2"}))
        await asyncio.sleep(0.3)
        assert seen["sessions"] == before + 1
        await ws.close()
        await teardown(c, rest)
    run(t())
