"""Unit tests of the Voice PE listener (./device.py via bridge.device_app)
with a fake Sophon (an energy speech detector over the mic audio it gets,
scripted replies) and a simulated device (va_client with barge_in: its mic
streams 16 ms frames in real time, the speaker's echo leaks into it while
a reply plays, its follow-up window sends "flush" when it expires).
Run: python -m pytest test_device.py"""

import asyncio
import base64
import json
import logging
from collections import deque

import numpy as np
from aiohttp import WSMsgType, web
from aiohttp.test_utils import TestClient, TestServer

import bridge as b
import device as d

# How va_client.cpp finds a phase: substring match, no JSON parser.
NEEDLES = {p: '"value":"%s"' % p for p in ("listening", "thinking", "replying", "idle")}
DEV_FRAME = 512  # the device's mic frame: 256 samples = 16 ms at 16 kHz
SPEECH, ECHO = 6000, 800  # sample values: rms 0.18 (the user) / 0.024 (the speaker's echo after AEC)
AUTH = {"Authorization": "Bearer t0k"}
WAKE = json.dumps({"type": "wake", "v": 2, "turn": "x", "src": "wake_word"})
FAST = {"idleGrace": 0.2, "leadinWait": 1.0, "answerWait": 1.0, "conversationIdle": 1.0,
        "followUpOpenDelay": 0.1, "playLatency": 0.0, "echoTail": 0.2, "bargeOnsetIgnore": 0.2, "tuningFile": "/nonexistent/tuning.json"}


def run(coro):
    return asyncio.run(coro)


def fw_phase(msg: str):
    for p, n in NEEDLES.items():
        if n in msg:
            return p
    return None


def rms(raw: bytes) -> float:
    x = np.frombuffer(raw, "<i2").astype(np.float32) / 32768
    return float(np.sqrt((x * x).mean())) if x.size else 0.0


class FakeSophon:
    """Scripted per utterance: each dict = what the user said and how
    Sophon reacts. kind: tool (lead-in, ask_hermes, answer), direct, long
    (4 s of audio over 2 s, stops on response.cancel), silent, noise (no
    end of speech), close (session ends), error (an error event)."""

    def __init__(self, script):
        self.script = list(script)
        self.seen = {"up": [], "ask": [], "sessions": 0, "open": 0, "utterances": [], "cancels": 0}
        self.cancelled = False
        self.deaf = False  # its speech detector hears nothing (a noise that is no speech)

    async def handler(self, req):
        seen = self.seen
        seen["sessions"] += 1
        seen["open"] += 1
        ws = web.WebSocketResponse()
        await ws.prepare(req)
        loud = quiet = 0
        on = False
        ms = 0
        tasks = set()

        async def say(text, n=6000):
            await ws.send_json({"type": "response.created"})
            await ws.send_json({"type": "response.output_audio_transcript.delta", "delta": text})
            await ws.send_json({"type": "response.output_audio.delta",
                                "delta": base64.b64encode(b"\x01\x00" * n).decode()})
            await ws.send_json({"type": "response.output_audio_transcript.done", "transcript": text})
            await ws.send_json({"type": "response.done"})

        async def react(item):
            k = item["kind"]
            if item.get("heard"):
                await ws.send_json({"type": "conversation.item.input_audio_transcription.completed",
                                    "transcript": item["heard"]})
            if k == "close":
                await ws.close()
            elif k == "error":
                await ws.send_json({"type": "error", "error": {"message": "engine overloaded"}})
            elif k == "direct":
                await say(item.get("say", "Hello there!"))
            elif k == "tool":
                await say("Let me check.", 1200)
                await asyncio.sleep(0.1)
                await ws.send_json({"type": "response.created"})
                await ws.send_json({"type": "response.function_call_arguments.done", "call_id": "c1",
                                    "name": "ask_hermes", "arguments": json.dumps({"task": item["task"]})})
                await ws.send_json({"type": "response.done"})
            elif k == "long":
                self.cancelled = False
                await ws.send_json({"type": "response.created"})
                await ws.send_json({"type": "response.output_audio_transcript.delta", "delta": item["say"]})
                late = 3  # like the real engine: a few chunks still come after response.cancel
                for _ in range(40):
                    if ws.closed or self.cancelled and late == 0:
                        break
                    if self.cancelled:
                        late -= 1
                    await ws.send_json({"type": "response.output_audio.delta",
                                        "delta": base64.b64encode(b"\x01\x00" * 2400).decode()})
                    await asyncio.sleep(0.05)
                if not ws.closed:
                    await ws.send_json({"type": "response.done"})

        def spawn(c):
            t = asyncio.ensure_future(c)
            tasks.add(t)
            t.add_done_callback(tasks.discard)

        async for m in ws:
            ev = json.loads(m.data)
            seen["up"].append(ev)
            t = ev["type"]
            if t == "input_audio_buffer.append":
                raw = base64.b64decode(ev["audio"])
                seen.setdefault("chunks", []).append(len(raw))
                ms += len(raw) / 32
                if rms(raw) > 0.01 and not self.deaf:
                    loud, quiet = loud + 1, 0
                    if not on and loud >= 2:
                        on = True
                        item = self.script.pop(0) if self.script else {"kind": "silent"}
                        seen["utterances"].append(item)
                        await ws.send_json({"type": "input_audio_buffer.speech_started", "audio_start_ms": ms})
                else:
                    loud, quiet = 0, quiet + 1
                    if on and quiet >= 5 and seen["utterances"][-1]["kind"] != "noise":
                        on = False
                        await ws.send_json({"type": "input_audio_buffer.speech_stopped", "audio_end_ms": ms - 200})
                        spawn(react(seen["utterances"][-1]))
            elif t == "response.cancel":
                self.cancelled = True
                seen["cancels"] += 1
            elif t == "conversation.item.create":
                out = ev["item"]["output"]

                async def ans(out=out):
                    await asyncio.sleep(0.05)
                    await say(out.split(") ", 1)[-1])
                spawn(ans())
        for t in tasks:
            t.cancel()
        seen["open"] -= 1
        return ws


class Dev:
    """The device side: mic frames every 16 ms (`level` = the user talking,
    plus the echo of what it plays), phases and reply audio recorded with
    times, its follow-up window ("flush" when it expires)."""

    def __init__(self, ws, follow_up_ms, flush=True):
        self.ws = ws
        self.level = 0
        self.mic = False
        self.window = follow_up_ms / 1000
        self.flush = flush
        self.loop = asyncio.get_running_loop()
        self.t0 = self.loop.time()
        self.play_until = 0.0
        self.deadline = None
        self.events = []  # (t, kind, data)
        self.pcm = 0
        self.tasks = [asyncio.ensure_future(self.send()), asyncio.ensure_future(self.recv())]

    def now(self):
        return self.loop.time() - self.t0

    async def send(self):
        while not self.ws.closed:
            if self.mic:
                lvl = max(self.level, ECHO if self.loop.time() < self.play_until else 0)
                await self.ws.send_bytes(np.full(DEV_FRAME // 2, lvl, "<i2").tobytes())
                if self.deadline is not None and self.loop.time() > self.deadline:
                    self.deadline = None
                    self.mic = False
                    if self.flush:
                        await self.ws.send_str('{"type":"flush"}')
                    self.events.append((self.now(), "window closed", None))
            await asyncio.sleep(0.016)

    async def recv(self):
        async for m in self.ws:
            now = self.loop.time()
            if m.type == WSMsgType.BINARY:
                self.pcm += len(m.data)
                self.play_until = max(now, self.play_until) + len(m.data) / 48000
                self.events.append((self.now(), "pcm", len(m.data)))
                continue
            p = fw_phase(m.data)
            self.events.append((self.now(), p or "text", m.data))
            if '"type":"error"' in m.data or '"followup":false' in m.data:
                self.mic = False
                self.deadline = None
            elif p == "listening":
                self.play_until = now  # barge-in cut-over: the TTS queue is flushed
                self.deadline = None
                self.mic = True
            elif p in ("thinking", "replying"):
                self.deadline = None
            elif p == "idle":
                self.deadline = max(now, self.play_until) + 0.1 + self.window

    async def wake(self):
        await self.ws.send_str(WAKE)
        self.mic = True

    async def say(self, seconds=0.25):
        self.level = SPEECH
        await asyncio.sleep(seconds)
        self.level = 0

    async def until(self, pred, timeout=5.0, start=0):
        end = self.loop.time() + timeout
        while self.loop.time() < end:
            for i, e in enumerate(self.events[start:], start):
                if pred(e):
                    return i
            await asyncio.sleep(0.01)
        raise AssertionError(f"not seen within {timeout} s: {[(round(t, 2), k) for t, k, _ in self.events]}")

    def phases(self, start=0):
        return [k for _, k, _ in self.events[start:] if k in NEEDLES]

    async def close(self):
        for t in self.tasks:
            t.cancel()
        await self.ws.close()


def over(e):
    return e[1] == "text" and '"type":"error"' in e[2] or e[1] == "idle" and '"followup":false' in e[2]


def audible_error(e):
    return e[1] == "text" and '"type":"error"' in e[2] and '"audible":true' in e[2]


async def setup(tmp_path, script=(), cfg_extra=None):
    fake = FakeSophon(script)

    async def fake_ask(req):
        body = await req.json()
        fake.seen["ask"].append(body["text"])
        reply = {"weather today": "Sunny, 31 degrees.", "and tomorrow?": "Tomorrow rain, 27 degrees."}
        return web.json_response({"reply": reply.get(body["text"], "Es ist 15 Uhr."), "language": "English"})

    sophon = web.Application()
    sophon.router.add_get("/v1/realtime", fake.handler)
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
           **FAST, **(cfg_extra or {})}
    client = TestClient(TestServer(b.device_app(cfg)))
    await client.start_server()
    return client, fake, (s_srv, runner)


async def connect(c, headers=AUTH, flush=True):
    ws = await c.ws_connect("/v1/device", headers=headers)
    hello = (await ws.receive(timeout=5)).data
    assert '"type":"hello"' in hello
    ms = int(hello.split('"follow_up_ms":')[1].split("}")[0].split(",")[0])
    assert fw_phase((await ws.receive(timeout=5)).data) == "idle"
    return Dev(ws, ms, flush)


async def teardown(client, rest, dev=None):
    if dev is not None:
        await dev.close()
    await client.close()
    await rest[0].close()
    await rest[1].cleanup()


# --- pure functions --------------------------------------------------------------
def test_everything_sent_is_compact_json():
    assert d.phase("replying") == '{"type":"phase","value":"replying"}'
    assert d.phase("idle", followup=False) == '{"type":"phase","value":"idle","followup":false}'
    assert '"follow_up_ms":0' in d.compact({"type": "hello", "follow_up_ms": 0})


def test_leadin_goodbye_echo_detection():
    assert d.is_leadin("Let me check.") and d.is_leadin(" Let me check that.") and d.is_leadin("我查一下。")
    assert not d.is_leadin("It's 26 degrees and clear right now.")
    # the user's goodbyes (if Sophon sends user transcripts)
    for bye in ("Okay, bye!", "Goodbye.", "That's all, thanks.", "Tschüss!", "Das war's.", "ลาก่อนนะ", "พอแล้วครับ",
                "บายนะ", "โอเค บาย"):
        assert d.is_user_goodbye(bye), bye
    for q in ("What's the weather like in Bangkok, bye the way?" * 2, "Is the TV on?", "Wie warm ist es?", "",
              "สบายดีไหม", "ช่วยอธิบายหน่อย", "I'm doing fine"):
        assert not d.is_user_goodbye(q), q
    # Sophon's goodbye: only the words it is told to say, in a short reply
    for bye in ("Bye, Dave!", "Goodbye!", "Okay, bye bye.", "Tschüss!", "Tschüs, bis bald.", "ลาก่อนค่ะ", "บ๊ายบายครับ"):
        assert d.is_reply_goodbye(bye), bye
    for q in ("That's it for today: sunny, 31 degrees.", "See you at the dentist at 3 pm.",
              "Ciao! Ich hoffe, das hilft.", "สบายดีค่ะ ขอบคุณที่ถาม", "ช่วยอธิบายได้ค่ะ", "That's all I know about it.",
              "Okay, I said bye to the old schedule, here is the new one for the whole week.",
              "วันนี้อากาศดี ลาก่อนที่ฝนจะตกให้พกร่มไปด้วยนะคะ เพราะช่วงบ่ายมีโอกาสฝนตกสูง", ""):
        assert not d.is_reply_goodbye(q), q
    said = ["It's 28 degrees and clear right now, with a high of 29."]
    assert d.is_echo("it's 28 degrees and clear right now", said)
    assert not d.is_echo("and what about tomorrow?", said)
    assert not d.is_echo("ok", said)
    assert d.is_echo("ตอนนี้ 28 องศา ท้องฟ้าแจ่มใส", ["ตอนนี้ 28 องศา ท้องฟ้าแจ่มใส วันนี้สูงสุด 29"])


def test_speech_end_time_from_audio_end_ms():
    dev = d.Device.__new__(d.Device)
    dev.sent_marks = [(40.0, 10.0), (80.0, 10.04), (120.0, 10.08)]
    at = dev.time_of_audio(100.0)
    assert at is not None and abs(at - 10.06) < 1e-9
    assert dev.time_of_audio(500.0) is None


def test_timer_task_failures_are_logged(caplog):
    async def t():
        dev = d.Device.__new__(d.Device)
        dev.bg, dev.peer = set(), "p"

        async def boom():
            raise RuntimeError("x")
        task = dev.spawn(boom())
        await asyncio.sleep(0.01)
        assert task.done() and not dev.bg
    with caplog.at_level(logging.ERROR):
        run(t())
    assert any("background task failed" in r.message for r in caplog.records)


# --- connection --------------------------------------------------------------------
def test_token_required_and_legacy_token(tmp_path):
    async def t():
        old = tmp_path / "old-token"
        old.write_text("0ld\n")
        c, fake, rest = await setup(tmp_path, cfg_extra={"legacyTokenFiles": [str(old), str(tmp_path / "gone")]})
        assert (await c.get("/v1/device")).status == 401
        assert (await c.get("/v1/device", headers={"Authorization": "Bearer nope"})).status == 401
        assert (await c.get("/v1/device", headers={"Authorization": "Bearer "})).status == 401
        dev = await connect(c, {"Authorization": "Bearer 0ld"})  # firmware flashed before the split
        await dev.close()
        dev = await connect(c)
        assert fake.seen["sessions"] == 0  # no session before a wake
        await dev.ws.send_bytes(b"\0" * 640)  # mic audio before any wake: dropped
        await asyncio.sleep(0.1)
        assert fake.seen["sessions"] == 0
        await teardown(c, rest, dev)
    run(t())


def test_limits(tmp_path, monkeypatch):
    async def t():
        monkeypatch.setattr(d, "WAKES_PER_MIN", 2)
        c, fake, rest = await setup(tmp_path)
        a = await connect(c)
        b2 = await connect(c)
        assert (await c.get("/v1/device", headers=AUTH)).status == 429  # a third from the same source
        for _ in range(2):
            await a.ws.send_str(WAKE)
            await asyncio.sleep(0.1)
            await a.ws.send_str(json.dumps({"type": "interrupt", "reason": "stop_word"}))
        await a.ws.send_str(WAKE)  # the third wake within a minute is ignored
        await asyncio.sleep(0.2)
        assert fake.seen["sessions"] == 2
        await b2.close()
        ws = await c.ws_connect("/v1/device", headers=AUTH)
        await ws.receive(timeout=2)
        await ws.receive(timeout=2)
        await ws.send_bytes(b"\0" * (d.MAX_MSG + 1))  # oversized: the connection is dropped
        m = await ws.receive(timeout=2)
        assert m.type in (WSMsgType.CLOSE, WSMsgType.CLOSED, WSMsgType.CLOSING, WSMsgType.ERROR)
        await ws.close()
        await teardown(c, rest, a)
    run(t())


def test_sophon_unreachable_is_audible(tmp_path):
    async def t():
        c, fake, rest = await setup(tmp_path, cfg_extra={"upstreamSocket": str(tmp_path / "missing.sock")})
        dev = await connect(c)
        await dev.wake()
        await dev.until(audible_error, 3)
        await teardown(c, rest, dev)
    run(t())


def test_hanging_connect_times_out_and_interrupts_still_work(tmp_path):
    """The forward accepts, the guest is gone: the handshake never answers."""
    async def t():
        sock = str(tmp_path / "h.s")  # AF_UNIX paths are short
        conns = []
        srv = await asyncio.start_unix_server(lambda r, w: conns.append(w), sock)
        c, fake, rest = await setup(tmp_path, cfg_extra={"upstreamSocket": sock, "connectTimeout": 1.0})
        dev = await connect(c)
        await dev.wake()
        await asyncio.sleep(0.2)
        await dev.ws.send_str(json.dumps({"type": "interrupt", "reason": "stop_word"}))  # handled at once
        await dev.ws.send_str('{"type":"flush"}')
        await asyncio.sleep(0.1)
        assert not any(audible_error(e) for e in dev.events)
        t0 = dev.now()
        await dev.wake()
        i = await dev.until(audible_error, 3)
        assert 0.9 < dev.events[i][0] - t0 < 2.0
        srv.close()
        for w in conns:
            w.close()
        await teardown(c, rest, dev)
    run(t())


# --- the conversation ----------------------------------------------------------------
def test_conversation_keeps_one_session_across_turns(tmp_path):
    """One wake, three questions without a wake word (the second needs the
    first's context: same session), then the device's follow-up window
    expires and the conversation ends; the next wake opens a new one."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "tool", "task": "weather today", "heard": "What's the weather today?"},
            {"kind": "tool", "task": "and tomorrow?", "heard": "And tomorrow?"},
            {"kind": "direct", "say": "Gern geschehen!", "heard": "Danke!"},
        ])
        dev = await connect(c)
        await dev.wake()
        for n in range(3):
            start = len(dev.events)
            await dev.say()
            await dev.until(lambda e: e[1] == "idle", 6, start)
            assert dev.phases(start)[-3:] == ["thinking", "replying", "idle"], dev.phases(start)
            await asyncio.sleep(0.3)  # the reply plays out
        assert fake.seen["sessions"] == 1 and fake.seen["open"] == 1
        assert fake.seen["ask"] == ["weather today", "and tomorrow?"]
        assert len(fake.seen["utterances"]) == 3  # the replies' echo never reached Sophon
        ups = [e for e in fake.seen["up"] if e["type"] == "session.update"]
        assert len(ups) == 1 and ups[0]["session"]["instructions"] == b.INSTRUCTIONS + d.CONVERSATION_NOTE
        assert [x["name"] for x in ups[0]["session"]["tools"]] == ["ask_hermes"]
        assert ups[0]["session"]["audio"]["input"]["format"]["rate"] == 16000
        assert ups[0]["session"]["audio"]["input"]["transcription"]
        assert all(n % 640 == 0 for n in fake.seen["chunks"]) and fake.seen["chunks"][0] == d.PRIME_MS * 32
        assert not any(over(e) for e in dev.events)
        await dev.until(lambda e: e[1] == "window closed", 4)  # nobody speaks: the window expires
        loop = asyncio.get_running_loop()
        end = loop.time() + 2
        while fake.seen["open"] and loop.time() < end:
            await asyncio.sleep(0.05)
        assert fake.seen["open"] == 0
        await dev.wake()
        await asyncio.sleep(0.2)
        assert fake.seen["sessions"] == 2
        await teardown(c, rest, dev)
    run(t())


def test_barge_in_cuts_the_reply(tmp_path):
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "long", "say": "Here is a very long story about the weather.", "heard": "Tell me a story."},
            {"kind": "direct", "say": "Okay, stopping.", "heard": "Stop, that's enough about it."},
        ])
        dev = await connect(c)
        await dev.wake()
        await dev.say()
        i = await dev.until(lambda e: e[1] == "replying", 4)
        await asyncio.sleep(0.6)
        assert len(fake.seen["utterances"]) == 1  # the echo during the reply is not a question
        t_talk = dev.now()
        talk = asyncio.ensure_future(dev.say(0.6))  # the user talks over the reply
        j = await dev.until(lambda e: e[1] == "listening", 2, i)
        reaction = dev.events[j][0] - t_talk
        assert reaction < 0.7, reaction  # bargeMs 300 + frames
        await talk
        assert fake.seen["cancels"] >= 1
        k = await dev.until(lambda e: e[1] == "idle", 4, j)
        assert len(fake.seen["utterances"]) == 2  # what the user said over the reply reached Sophon
        # the cut reply's remaining audio (4 s) was not played: 0.6 s + the second answer
        assert dev.pcm < 48000 * 2.2, dev.pcm
        assert fake.seen["sessions"] == 1 and not any(over(e) for e in dev.events[:k + 1])
        await teardown(c, rest, dev)
    run(t())


def test_echo_transcript_is_not_answered(tmp_path):
    """If Sophon still hears its own voice (a transcript repeating its last
    reply), the response to it is cancelled and not played."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "It is 28 degrees and clear right now.", "heard": "How warm is it?"},
            {"kind": "direct", "say": "Yes, 28 degrees.", "heard": "it is 28 degrees and clear right now"},
        ])
        dev = await connect(c)
        await dev.wake()
        await dev.say()
        await dev.until(lambda e: e[1] == "idle", 4)
        pcm = dev.pcm
        await asyncio.sleep(0.4)
        await dev.say()  # stands for the echo coming back
        await asyncio.sleep(1.0)
        assert fake.seen["cancels"] >= 1 and dev.pcm == pcm
        await teardown(c, rest, dev)
    run(t())


def test_goodbye_ends_the_conversation_after_the_reply(tmp_path):
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "Bye, Dave!"},  # no user transcript (Sophon without ASR)
        ])
        dev = await connect(c)
        await dev.wake()
        await dev.say()
        i = await dev.until(over, 4)
        assert dev.events[i][1] == "idle" and '"followup":false' in dev.events[i][2]
        assert "replying" in dev.phases()  # the goodbye reply was spoken first
        await asyncio.sleep(0.2)
        assert fake.seen["open"] == 0
        await teardown(c, rest, dev)
    run(t())


def test_conversation_idle_fallback_without_the_window(tmp_path):
    """A device that never sends flush: the bridge ends the conversation."""
    async def t():
        c, fake, rest = await setup(tmp_path, [{"kind": "direct", "heard": "Hi"}],
                                    cfg_extra={"conversationIdle": 0.3})
        dev = await connect(c, flush=False)
        await dev.wake()
        await dev.say()
        await dev.until(lambda e: e[1] == "idle", 4)
        await dev.until(over, 6)
        await teardown(c, rest, dev)
    run(t())


def test_noise_is_not_streamed_past_the_listening_cap(tmp_path):
    """speech_started without speech_stopped: the conversation ends."""
    async def t():
        c, fake, rest = await setup(tmp_path, [{"kind": "noise"}], cfg_extra={"listenMax": 0.8})
        dev = await connect(c)
        await dev.wake()
        dev.level = SPEECH  # constant noise
        i = await dev.until(over, 3)
        assert dev.phases()[:1] == ["listening"] and 0.7 < dev.events[i][0] < 2.0
        n = len(fake.seen["up"])
        await asyncio.sleep(0.3)
        assert len(fake.seen["up"]) == n  # the room is no longer streamed
        await teardown(c, rest, dev)
    run(t())


def test_conversation_max(tmp_path):
    async def t():
        c, fake, rest = await setup(tmp_path, cfg_extra={"conversationMax": 0.6})
        dev = await connect(c)
        await dev.wake()
        await dev.until(over, 3)
        await teardown(c, rest, dev)
    run(t())


def test_engine_closing_mid_turn_is_audible(tmp_path):
    async def t():
        c, fake, rest = await setup(tmp_path, [{"kind": "close"}])
        dev = await connect(c)
        await dev.wake()
        await dev.say()
        await dev.until(audible_error, 3)
        await teardown(c, rest, dev)
    run(t())


def test_engine_error_before_the_answer_is_audible(tmp_path):
    async def t():
        c, fake, rest = await setup(tmp_path, [{"kind": "error"}])
        dev = await connect(c)
        await dev.wake()
        await dev.say()
        await dev.until(audible_error, 3)
        await teardown(c, rest, dev)
    run(t())


def test_no_answer_keeps_the_conversation_then_ends_it(tmp_path):
    """Speech heard, Sophon silent: the turn ends (idle, window), and
    EMPTY_TURNS_MAX such turns in a row end the conversation."""
    async def t():
        c, fake, rest = await setup(tmp_path, [{"kind": "silent"}] * 3)
        dev = await connect(c, flush=False)
        await dev.wake()
        for n in range(3):
            start = len(dev.events)
            dev.mic = True
            await dev.say()
            await dev.until(lambda e: e[1] == "idle", 4, start)
        assert over(dev.events[-1]) and not any(audible_error(e) for e in dev.events)
        await teardown(c, rest, dev)
    run(t())


def test_stop_during_the_reply_cancels_and_ends(tmp_path):
    async def t():
        c, fake, rest = await setup(tmp_path, [{"kind": "long", "say": "A long story.", "heard": "Story!"}])
        dev = await connect(c)
        await dev.wake()
        await dev.say()
        await dev.until(lambda e: e[1] == "replying", 4)
        await asyncio.sleep(0.2)
        dev.mic = False
        await dev.ws.send_str(json.dumps({"type": "interrupt", "reason": "stop_word"}))
        await asyncio.sleep(0.3)
        assert fake.seen["cancels"] >= 1 and fake.seen["open"] == 0
        n = len(dev.events)
        await asyncio.sleep(0.3)
        # nothing after the stop: no more audio, no idle (the device is at rest already)
        assert [e[1] for e in dev.events[n:]] == []
        await teardown(c, rest, dev)
    run(t())


import pytest


@pytest.mark.parametrize("reason", ["residual", "wake"])
def test_wake_over_a_reply_keeps_the_conversation(tmp_path, reason):
    """interrupt(residual) + wake during a reply: the reply is cut, the
    session stays (context kept), the next question is answered."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "long", "say": "A long story.", "heard": "Story!"},
            {"kind": "direct", "say": "Sure.", "heard": "Something else."},
        ])
        dev = await connect(c)
        await dev.wake()
        await dev.say()
        await dev.until(lambda e: e[1] == "replying", 4)
        await asyncio.sleep(0.2)
        await dev.ws.send_str(json.dumps({"type": "interrupt", "reason": reason}))
        await dev.wake()
        dev.play_until = 0  # the device flushed its queue
        await asyncio.sleep(0.5)
        start = len(dev.events)
        await dev.say()
        await dev.until(lambda e: e[1] == "idle", 4, start)
        assert fake.seen["sessions"] == 1 and fake.seen["cancels"] >= 1
        assert not any(over(e) for e in dev.events)
        await teardown(c, rest, dev)
    run(t())


def test_device_disconnect_mid_turn_closes_the_session(tmp_path):
    async def t():
        c, fake, rest = await setup(tmp_path, [{"kind": "silent"}])
        dev = await connect(c)
        await dev.wake()
        await dev.say()
        await dev.until(lambda e: e[1] == "thinking", 3)
        assert fake.seen["open"] == 1
        await dev.close()
        loop = asyncio.get_running_loop()
        end = loop.time() + 2
        while fake.seen["open"] and loop.time() < end:
            await asyncio.sleep(0.05)
        assert fake.seen["open"] == 0, "the Sophon session outlived the device connection"
        await teardown(c, rest)
    run(t())


def test_barge_in_while_ask_hermes_runs(tmp_path):
    """Barge-in during the lead-in/tool wait: the old call's late result
    goes to Sophon but does not disturb the new turn, which is answered."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "tool", "task": "slow", "heard": "Tell me a story."},
            {"kind": "direct", "say": "It is half past one.", "heard": "What time is it?"},
        ])
        slow = asyncio.Event()
        real = b.Bridge.tool_output

        async def tool_output(self, name, args):
            if "slow" in args:
                await asyncio.sleep(1.2)
                slow.set()
            return await real(self, name, args)
        b.Bridge.tool_output = tool_output
        try:
            dev = await connect(c)
            await dev.wake()
            await dev.say()
            i = await dev.until(lambda e: e[1] == "replying", 4)  # the lead-in
            await asyncio.sleep(0.15)
            await dev.say(0.5)  # over the lead-in / while ask_hermes runs
            j = await dev.until(lambda e: e[1] == "idle", 5, i)
            await asyncio.wait_for(slow.wait(), 3)
            await asyncio.sleep(0.3)
            assert fake.seen["sessions"] == 1 and len(fake.seen["utterances"]) == 2
            outs = [e["item"]["output"] for e in fake.seen["up"] if e["type"] == "conversation.item.create"]
            assert outs == [d.STALE_RESULT]  # the old question is not answered
            assert not any(over(e) or audible_error(e) for e in dev.events)
        finally:
            b.Bridge.tool_output = real
        await teardown(c, rest, dev)
    run(t())


# --- barge-in detector, tuning, gate -------------------------------------------------
def frames(level, n, seed=0):
    """n device mic frames (16 ms) of noise-like audio at rms `level` (full scale 1)."""
    rng = np.random.default_rng(seed)
    out = []
    for _ in range(n):
        x = rng.normal(0, level * 32768, DEV_FRAME // 2)
        out.append(np.clip(x, -32768, 32767).astype("<i2").tobytes())
    return out


def bare_device(**opts):
    dev = d.Device.__new__(d.Device)
    dev.peer = "p"
    dev.base = {**d.OPTS, **opts}
    dev.env = None
    d.Device.apply_opts(dev, dev.base)
    dev.echo_hist = deque(maxlen=int(d.ECHO_HIST_S * 1000 / 16))
    dev.env = deque(maxlen=max(1, int(dev.barge_env_ms // 16)))
    dev.stretch = None
    dev.play_start = 0.0
    dev.n_turn = 0
    dev.tuning_file = "/nonexistent"
    d.Device.new_turn(dev)
    return dev


def test_echo_with_loud_peaks_never_barges_in():
    """Speech-like echo: syllables (loud peaks, 4-8x the median) and pauses,
    a loud onset while the AEC converges: no barge-in, across many replies."""
    rng = np.random.default_rng(7)
    for reply in range(20):
        dev = bare_device()
        d.Device.stretch_start(dev)
        t = 0.0
        # the first 700 ms: unconverged AEC, loud (the onset ignore covers it)
        lv = [0.08] * 44
        # then syllables: 120-250 ms at 0.02-0.06, pauses 60-200 ms at 0.004
        while len(lv) < 600:
            lv += [rng.uniform(0.02, 0.06)] * int(rng.integers(8, 16))
            lv += [0.004] * int(rng.integers(4, 13))
        for i, level in enumerate(lv):
            pcm = frames(level, 1, seed=reply * 1000 + i)[0]
            t += 0.016
            assert not dev.detect_barge(pcm, t), (reply, i, level)


def test_user_over_echo_barges_in_quickly():
    dev = bare_device()
    d.Device.stretch_start(dev)
    t = 0.0
    for i in range(120):  # 1.9 s of echo at 0.02-0.03
        t += 0.016
        assert not dev.detect_barge(frames(0.02 + 0.01 * (i % 3 == 0), 1, i)[0], t)
    t0 = t
    for i in range(60):  # the user, close to the device
        t += 0.016
        if dev.detect_barge(frames(0.2, 1, 500 + i)[0], t):
            break
    else:
        raise AssertionError("no barge-in")
    assert t - t0 < 0.45, t - t0  # bargeMs 300 + frames


def test_nothing_detected_in_the_onset_window():
    dev = bare_device(bargeOnsetIgnore=0.8)
    d.Device.stretch_start(dev)
    t = 0.0
    for i in range(45):  # 720 ms of very loud "echo" at the start
        t += 0.016
        assert not dev.detect_barge(frames(0.3, 1, i)[0], t)


def test_tuning_file(tmp_path, caplog):
    f = tmp_path / "tuning.json"
    assert d.read_tuning(str(f)) == {}
    f.write_text(json.dumps({"bargeK": 2.5, "bargeMs": 350, "bogus": 1, "bargeRms": "x", "gateK": True}))
    with caplog.at_level(logging.WARNING):
        assert d.read_tuning(str(f)) == {"bargeK": 2.5, "bargeMs": 350.0}
    assert any("ignored keys" in r.message for r in caplog.records)
    f.write_text("{broken")
    assert d.read_tuning(str(f)) == {}
    dev = bare_device()
    dev.tuning_file = str(tmp_path / "t2.json")
    (tmp_path / "t2.json").write_text(json.dumps({"bargeK": 4, "bargeEnvMs": 480}))
    dev.load_tuning()
    assert dev.barge_k == 4.0 and dev.env.maxlen == 30
    (tmp_path / "t2.json").unlink()
    dev.load_tuning()  # gone again: the configured values
    assert dev.barge_k == d.BARGE_K


def test_noise_gate_brings_the_room_down_and_passes_speech():
    g = d.NoiseGate()
    room = b"".join(frames(0.018, 200, 1))  # an AGC'd room above Sophon's 0.01 floor
    out = np.frombuffer(g.process(room[: len(room) // 640 * 640]), "<i2").astype(np.float32) / 32768
    tail = out[-16000:]  # after the floor is learned
    assert float(np.sqrt((tail ** 2).mean())) < 0.006
    speech = b"".join(frames(0.15, 60, 2))
    out = np.frombuffer(g.process(speech[: len(speech) // 640 * 640]), "<i2").astype(np.float32) / 32768
    assert float(np.sqrt((out[640:] ** 2).mean())) > 0.13  # speech passes (the gate opens at once)
    quiet = b"".join(frames(0.002, 100, 3))
    out = g.process(quiet[: len(quiet) // 640 * 640])
    assert out == g.process(b"") + out  # length kept; a quiet room is not touched further


def test_noise_gate_never_cuts_soft_speech():
    """The gate is relative to the room: speech 6 dB over a 0.018 rms room
    (a soft talker across the room, -20 dB under a normal one) passes at
    full level, with no fixed threshold to reach; the room alone is still
    brought down."""
    rng = np.random.default_rng(4)
    for room, speech in ((0.018, 0.036), (0.009, 0.016), (0.004, 0.008)):
        g = d.NoiseGate()
        noise = (rng.normal(0, room, 16000 * 5) * 32768).astype("<i2").tobytes()
        g.process(noise)
        t = np.arange(16000) / 16000
        # a syllable rhythm: 4 Hz on/off over the room noise
        sp = speech * np.sqrt(2) * np.sin(2 * np.pi * 200 * t) * (np.sin(2 * np.pi * 4 * t) > 0)
        x = sp + rng.normal(0, room, t.size)
        pcm = (x * 32768).astype("<i2").tobytes()
        out = np.frombuffer(g.process(pcm), "<i2").astype(np.float32) / 32768
        on = np.sin(2 * np.pi * 4 * t) > 0
        assert float(np.sqrt((out[on] ** 2).mean())) > 0.9 * float(np.sqrt((x[on] ** 2).mean())), (room, speech)
        if room > 2 * d.GATE_TARGET:
            g2 = d.NoiseGate()
            g2.process(noise)
            tail = np.frombuffer(g2.process(noise[-32000:]), "<i2").astype(np.float32) / 32768
            assert float(np.sqrt((tail ** 2).mean())) < 0.5 * room  # the room alone still goes down


def test_false_barge_in_ends_the_turn_instead_of_streaming_the_room(tmp_path):
    """A barge-in Sophon hears no speech after (a knock over the reply): the
    turn is over within bargeWait (thinking, idle: the device's window), the
    mic is not streamed on and on."""
    async def t():
        c, fake, rest = await setup(tmp_path, [{"kind": "long", "say": "A long story.", "heard": "Story!"}],
                                    cfg_extra={"bargeWait": 0.6})
        dev = await connect(c)
        await dev.wake()
        await dev.say()
        i = await dev.until(lambda e: e[1] == "replying", 4)
        await asyncio.sleep(0.5)
        fake.deaf = True
        await dev.say(0.45)  # loud for the listener, no speech for Sophon
        j = await dev.until(lambda e: e[1] == "listening", 2, i)
        k = await dev.until(lambda e: e[1] == "idle", 2, j)
        assert 0.4 < dev.events[k][0] - dev.events[j][0] < 1.5
        assert dev.phases(j)[:3] == ["listening", "thinking", "idle"]
        assert not any(over(e) for e in dev.events)
        await teardown(c, rest, dev)
    run(t())


def test_stop_word_inside_a_barge_in_does_not_end_the_conversation(tmp_path):
    """"Actually, stop. What time is it?" over a reply: the listener cuts it,
    the firmware's stop word fires on the same words; the question is still
    answered, then the conversation ends (the firmware opens no window after
    a stop)."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "long", "say": "Here is a very long story about the weather.", "heard": "Tell me a story."},
            {"kind": "direct", "say": "It is half past two.", "heard": "Stop. What time is it?"},
        ])
        dev = await connect(c)
        await dev.wake()
        await dev.say()
        i = await dev.until(lambda e: e[1] == "replying", 4)
        await asyncio.sleep(0.6)
        talk = asyncio.ensure_future(dev.say(0.7))
        j = await dev.until(lambda e: e[1] == "listening", 2, i)
        await asyncio.sleep(0.2)
        await dev.ws.send_str(json.dumps({"type": "interrupt", "reason": "stop"}))
        await talk
        k = await dev.until(over, 5, j)
        assert len(fake.seen["utterances"]) == 2
        assert dev.events[k][1] == "idle"  # after the answer, not an error
        replying = [e for e in dev.events[j:k] if e[1] == "replying"]
        assert replying, "the question asked over the reply was not answered"
        await teardown(c, rest, dev)
    run(t())


def test_stop_word_without_a_barge_in_ends_the_conversation(tmp_path):
    async def t():
        c, fake, rest = await setup(tmp_path, [{"kind": "long", "say": "A long story.", "heard": "Story!"}])
        dev = await connect(c)
        await dev.wake()
        await dev.say()
        await dev.until(lambda e: e[1] == "replying", 4)
        await asyncio.sleep(0.3)
        await dev.ws.send_str(json.dumps({"type": "interrupt", "reason": "stop"}))
        await asyncio.sleep(0.4)
        assert fake.seen["open"] == 0
        await teardown(c, rest, dev)
    run(t())


def test_one_conversation_per_device(tmp_path):
    """A reconnect from the same address ends the old connection's conversation."""
    async def t():
        c, fake, rest = await setup(tmp_path)
        a = await connect(c)
        await a.wake()
        await asyncio.sleep(0.2)
        assert fake.seen["open"] == 1
        b2 = await connect(c)
        loop = asyncio.get_running_loop()
        end = loop.time() + 2
        while fake.seen["open"] and loop.time() < end:
            await asyncio.sleep(0.05)
        assert fake.seen["open"] == 0
        await b2.wake()
        await asyncio.sleep(0.2)
        assert fake.seen["open"] == 1
        await a.close()
        await teardown(c, rest, b2)
    run(t())
