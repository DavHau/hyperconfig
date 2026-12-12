"""Unit tests of the Voice PE listener (./device.py via bridge.device_app)
with a fake Sophon and a fake ask socket: token, hello, no Sophon session
before a wake, the forced session, mic audio regrouped from the device's
16 ms frames into whole 20 ms frames at 16 kHz, phases the firmware can
parse (compact JSON, matched by substring), reply PCM in frames of at most
4800 bytes, the ask_hermes round trip, idle after the answer, one fresh
session per wake, one answer per wake, no mic audio after the reply
started, and the speech-end timing.
Run: python -m pytest test_device.py"""

import asyncio
import base64
import json

from aiohttp import WSMsgType, web
from aiohttp.test_utils import TestClient, TestServer

import bridge as b
import device as d

# How va_client.cpp finds a phase: substring match, no JSON parser.
NEEDLES = {p: '"value":"%s"' % p for p in ("listening", "thinking", "replying", "idle")}
DEV_FRAME = 512  # the device's mic frame: 256 samples = 16 ms at 16 kHz


def run(coro):
    return asyncio.run(coro)


def fw_phase(msg: str):
    for p, n in NEEDLES.items():
        if n in msg:
            return p
    return None


async def setup(tmp_path, script="tool", extra_answer=False):
    """script: "tool" = lead-in, ask_hermes, answer (Sophon's tool path);
    "direct" = an answer without a tool call (small talk)."""
    seen = {"up": [], "ask": [], "sessions": 0, "after_reply": 0}

    async def fake_sophon(req):
        seen["sessions"] += 1
        ws = web.WebSocketResponse()
        await ws.prepare(req)
        audio = 0
        turn = False
        replied = False

        async def say(text, n=6000):
            await ws.send_json({"type": "response.created"})
            await ws.send_json({"type": "response.output_audio_transcript.delta", "delta": text})
            await ws.send_json({"type": "response.output_audio.delta",
                                "delta": base64.b64encode(b"\x01\x00" * n).decode()})
            await ws.send_json({"type": "response.output_audio_transcript.done", "transcript": text})
            await ws.send_json({"type": "response.done"})

        async for m in ws:
            ev = json.loads(m.data)
            seen["up"].append(ev)
            t = ev["type"]
            if t == "input_audio_buffer.append":
                raw = base64.b64decode(ev["audio"])
                seen.setdefault("chunks", []).append(len(raw))
                if replied:
                    seen["after_reply"] += 1
                audio += len(raw)
                if audio >= 6400 + d.PRIME_MS * 32 and not turn:  # 200 ms of mic at 16 kHz
                    turn = True
                    await ws.send_json({"type": "input_audio_buffer.speech_started", "audio_start_ms": 0})
                    await ws.send_json({"type": "input_audio_buffer.speech_stopped", "audio_end_ms": 100})
                    if script == "silent":
                        continue
                    if script == "direct":
                        replied = True
                        await say("Hello there!")
                        if extra_answer:
                            await asyncio.sleep(0.05)
                            await say("Hello again!")  # a second, unsolicited answer
                        continue
                    replied = True
                    await say("Let me check.", 1200)  # the lead-in ends first...
                    await asyncio.sleep(0.1)  # ...its tool call follows
                    await ws.send_json({"type": "response.created"})
                    await ws.send_json({"type": "response.function_call_arguments.done", "call_id": "c1",
                                        "name": "ask_hermes", "arguments": json.dumps({"task": "weather in Chiang Mai"})})
                    await ws.send_json({"type": "response.done"})
            elif t == "conversation.item.create":
                await asyncio.sleep(0.05)
                await say("Sunny, 31 degrees.")
                if extra_answer:
                    await asyncio.sleep(0.05)
                    await say("Sunny, 31 degrees, no rain.")  # repeated: must not be spoken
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
           "idleGrace": 0.2, "leadinWait": 1.0, "answerWait": 1.0}
    client = TestClient(TestServer(b.device_app(cfg)))
    await client.start_server()
    return client, seen, (s_srv, runner)


async def teardown(client, rest):
    await client.close()
    await rest[0].close()
    await rest[1].cleanup()


async def turn(ws, seen, settle=0.4):
    """One wake as the firmware does it: mic frames of 16 ms in real time
    while its gate is open ("replying" closes it), until idle + settle."""
    await ws.send_str(json.dumps({"type": "wake", "v": 2, "turn": "x", "src": "wake_word"}))
    phases, pcm, frames, texts = [], 0, [], []
    gate = True
    loop = asyncio.get_running_loop()
    t_idle = None
    while True:
        if gate:
            await ws.send_bytes(b"\x10\x00" * (DEV_FRAME // 2))
        try:
            m = await ws.receive(timeout=0.016)
        except asyncio.TimeoutError:
            if t_idle is not None and loop.time() - t_idle > settle:
                break
            continue
        if m.type == WSMsgType.BINARY:
            pcm += len(m.data)
            frames.append(len(m.data))
        elif m.type == WSMsgType.TEXT:
            texts.append(m.data)
            p = fw_phase(m.data)
            if p:
                phases.append(p)
                if p == "replying":
                    gate = False
                if p == "idle":
                    gate = False
                    t_idle = loop.time()
    return phases, pcm, frames, texts


def test_token_required(tmp_path):
    async def t():
        c, seen, rest = await setup(tmp_path)
        assert (await c.get("/v1/device")).status == 401
        assert (await c.get("/v1/device", headers={"Authorization": "Bearer nope"})).status == 401
        assert seen["sessions"] == 0
        await teardown(c, rest)
    run(t())


def test_everything_sent_is_compact_json():
    assert d.phase("replying") == '{"type":"phase","value":"replying"}'
    assert '"follow_up_ms":0' in d.compact({"type": "hello", "follow_up_ms": 0})


def test_leadin_detection():
    assert d.is_leadin("Let me check.") and d.is_leadin(" Let me check that.") and d.is_leadin("我查一下。")
    assert not d.is_leadin("It's 26 degrees and clear right now.")
    assert not d.is_leadin("Es sind 26 Grad und klar.")


def test_turn_end_to_end(tmp_path):
    async def t():
        c, seen, rest = await setup(tmp_path)
        ws = await c.ws_connect("/v1/device", headers={"Authorization": "Bearer t0k"})
        hello = (await ws.receive(timeout=5)).data
        assert '"type":"hello"' in hello and '"follow_up_ms":0' in hello  # the firmware's substring keys
        assert fw_phase((await ws.receive(timeout=5)).data) == "idle"
        await ws.send_str(json.dumps({"type": "start", "caps": ["ireason1", "utt1"]}))
        await ws.send_bytes(b"\0" * 640)  # mic audio before any wake: dropped, no session
        await asyncio.sleep(0.2)
        assert seen["sessions"] == 0
        phases, pcm, frames, _ = await turn(ws, seen)
        assert phases == ["listening", "thinking", "replying", "idle"]
        assert pcm == 2400 + 12000 and max(frames) <= 4800  # lead-in + answer
        assert seen["ask"] == ["weather in Chiang Mai"]
        ups = [e for e in seen["up"] if e["type"] == "session.update"]
        assert ups[0]["session"]["instructions"] == b.INSTRUCTIONS
        assert [x["name"] for x in ups[0]["session"]["tools"]] == ["ask_hermes"]
        assert ups[0]["session"]["audio"]["input"]["format"]["rate"] == 16000
        # whole 20 ms frames for Sophon's speech detector (the device sends 16 ms)
        assert seen["chunks"] and all(n % 640 == 0 for n in seen["chunks"])
        assert seen["chunks"][0] == d.PRIME_MS * 32  # silence first: the gateway's noise floor
        assert seen["after_reply"] == 0  # no mic audio once the reply started
        outs = [e for e in seen["up"] if e["type"] == "conversation.item.create"]
        assert outs[0]["item"]["output"].endswith("Sunny, 31 degrees.")
        # the session ends with the turn; the next wake gets a fresh one
        assert seen["sessions"] == 1
        phases2, _, _, _ = await turn(ws, seen)
        assert phases2 == ["listening", "thinking", "replying", "idle"]
        assert seen["sessions"] == 2
        await ws.close()
        await teardown(c, rest)
    run(t())


def test_one_answer_per_wake(tmp_path):
    async def t():
        c, seen, rest = await setup(tmp_path, extra_answer=True)
        ws = await c.ws_connect("/v1/device", headers={"Authorization": "Bearer t0k"})
        await ws.receive(timeout=5)
        await ws.receive(timeout=5)
        phases, pcm, _, _ = await turn(ws, seen, settle=0.6)
        assert phases == ["listening", "thinking", "replying", "idle"]
        assert pcm == 2400 + 12000  # lead-in + ONE answer; the repeat is not spoken
        assert any(e["type"] == "response.cancel" for e in seen["up"])
        await ws.close()
        await teardown(c, rest)
    run(t())


def test_direct_answer_without_tool(tmp_path):
    async def t():
        c, seen, rest = await setup(tmp_path, script="direct", extra_answer=True)
        ws = await c.ws_connect("/v1/device", headers={"Authorization": "Bearer t0k"})
        await ws.receive(timeout=5)
        await ws.receive(timeout=5)
        phases, pcm, _, _ = await turn(ws, seen, settle=0.6)
        assert phases == ["listening", "thinking", "replying", "idle"]
        assert pcm == 12000 and seen["ask"] == []
        await ws.close()
        await teardown(c, rest)
    run(t())


def test_interrupt_ends_the_turn(tmp_path):
    async def t():
        c, seen, rest = await setup(tmp_path)
        ws = await c.ws_connect("/v1/device", headers={"Authorization": "Bearer t0k"})
        await ws.receive(timeout=5)
        await ws.receive(timeout=5)
        await ws.send_str(json.dumps({"type": "wake", "v": 2, "turn": "x", "src": "wake_word"}))
        await asyncio.sleep(0.1)
        await ws.send_str(json.dumps({"type": "interrupt", "reason": "no_speech"}))
        await asyncio.sleep(0.1)
        n = len(seen["up"])
        await ws.send_bytes(b"\x10\x00" * 2000)  # the gate would be shut: nothing goes up
        await asyncio.sleep(0.2)
        assert len(seen["up"]) == n
        await ws.close()
        await teardown(c, rest)
    run(t())


def test_speech_end_time_from_audio_end_ms():
    dev = d.Device.__new__(d.Device)
    dev.sent_marks = [(40.0, 10.0), (80.0, 10.04), (120.0, 10.08)]
    at = dev.time_of_audio(100.0)
    assert at is not None and abs(at - 10.06) < 1e-9
    assert dev.time_of_audio(500.0) is None


def test_residual_interrupt_then_wake_keeps_the_new_turn(tmp_path):
    """A wake over a reply: the firmware sends interrupt(residual), then
    wake. No idle may follow the wake (it would close the new turn's mic)."""
    async def t():
        c, seen, rest = await setup(tmp_path)
        ws = await c.ws_connect("/v1/device", headers={"Authorization": "Bearer t0k"})
        await ws.receive(timeout=5)
        await ws.receive(timeout=5)
        await ws.send_str(json.dumps({"type": "wake", "v": 2, "turn": "x", "src": "wake_word"}))
        await asyncio.sleep(0.1)
        await ws.send_str(json.dumps({"type": "interrupt", "reason": "residual"}))
        phases, pcm, _, _ = await turn(ws, seen)
        assert phases == ["listening", "thinking", "replying", "idle"]
        assert pcm == 2400 + 12000
        await ws.close()
        await teardown(c, rest)
    run(t())


def test_no_answer_ends_the_turn(tmp_path):
    """Speech heard, but Sophon never answers: idle after answerWait."""
    async def t():
        c, seen, rest = await setup(tmp_path, script="silent")
        ws = await c.ws_connect("/v1/device", headers={"Authorization": "Bearer t0k"})
        await ws.receive(timeout=5)
        await ws.receive(timeout=5)
        phases, pcm, _, _ = await asyncio.wait_for(turn(ws, seen, settle=0.2), 5)
        assert phases == ["listening", "thinking", "idle"] and pcm == 0
        await ws.close()
        await teardown(c, rest)
    run(t())
