"""Unit tests of the Voice PE listener (./device.py via bridge.device_app)
with a fake Sophon (an energy speech detector over the mic audio it gets,
scripted replies) and a simulated device (va_client with barge_in: its mic
streams 16 ms frames, the speaker's echo leaks into it while
a reply plays, its follow-up window sends "flush" when it expires).
Time is simulated (./simclock.py). Run: python -m pytest test_device.py"""

import asyncio
import base64
import json
import logging
from collections import deque

import numpy as np
import pytest
from aiohttp import WSMsgType, web

import bridge as b
import device as d
import simclock


class LevelVad:
    """Stand-in for Silero in these tests (their mic signals are constants
    and noise, not voices): P(speech) = 1 for a window over 0.005 rms (every
    test "voice", soft and room talk included: the listener's own logic
    decides about those, not the VAD). The
    real model is benched with recorded speech (tools/voice-bench, audio)."""

    level = 0.005

    def __call__(self, window: bytes) -> float:
        x = np.frombuffer(window, "<i2").astype(np.float32) / 32768
        return 1.0 if float(np.sqrt((x * x).mean())) > self.level else 0.0


d.silero = LevelVad


class FakeEmbed:
    """Stand-in for the speaker model (speaker.py): the test voices are
    noise, voice "a" white (the waker), voice "b" low-passed (someone
    else); the embedding tells them apart by how much of the energy is
    high-frequency. The real model is benched with recorded voices
    (test_speaker.py, tools/voice-bench)."""

    delay = 0.0
    fail = False

    def __call__(self, x):
        if self.fail:
            raise RuntimeError("model broken")
        if self.delay:
            simclock.sleep(self.delay)
        x = np.asarray(x, np.float32)
        hf = float(np.mean(np.diff(x) ** 2)) / (float(np.mean(x * x)) + 1e-12)
        return np.array([1.0, 0.0] if hf > 1.0 else [0.0, 1.0], np.float32)


EMBED = FakeEmbed()
d.speaker.load_model = lambda path=None: EMBED

# How va_client.cpp finds a phase: substring match, no JSON parser.
NEEDLES = {p: '"value":"%s"' % p for p in ("listening", "thinking", "replying", "idle")}
DEV_FRAME = 512  # the device's mic frame: 256 samples = 16 ms at 16 kHz
SPEECH, ECHO = 6000, 800  # sample values: rms 0.18 (the user) / 0.024 (the speaker's echo after AEC)
AUTH = {"Authorization": "Bearer t0k"}
WAKE = json.dumps({"type": "wake", "v": 2, "turn": "x", "src": "wake_word"})
FAST = {"idleGrace": 0.2, "leadinWait": 1.0, "answerWait": 1.0, "conversationIdle": 1.0,
        "followUpOpenDelay": 0.1, "playLatency": 0.0, "echoLate": 0.05, "echoTail": 0.2, "bargeOnsetIgnore": 0.2, "tuningFile": "/nonexistent/tuning.json"}


def run(coro):
    return simclock.run(coro)


def fw_phase(msg: str):
    for p, n in NEEDLES.items():
        if n in msg:
            return p
    return None


_RNG = np.random.default_rng(11)


def noise(n: int, level: float) -> bytes:
    """n samples of white noise at rms `level` (sample units): the test
    voices and echo. Not a constant: the echo remover works on spectra, and
    a constant (DC) is the same spectrum for the user and the echo."""
    return np.clip(_RNG.normal(0, level, n), -32768, 32767).astype("<i2").tobytes() if level else bytes(2 * n)


_LP: list = [np.zeros(0)]


def voice_b(n: int, level: float) -> bytes:
    """Another person's voice: low-passed noise at rms `level` (FakeEmbed
    tells it from the waker's white noise), continuous across frames."""
    x = np.concatenate([_LP[0], _RNG.normal(0, 1, n)])
    y = np.convolve(x, np.ones(8) / 8, mode="valid")[-n:]
    _LP[0] = x[-7:]
    y = y / (np.sqrt(np.mean(y * y)) + 1e-9) * level
    return np.clip(y, -32768, 32767).astype("<i2").tobytes()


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

        async def say(text, n=6000, audio_first=False):
            await ws.send_json({"type": "response.created"})
            if audio_first:  # the real engine: audio may come before the words
                await ws.send_json({"type": "response.output_audio.delta",
                                    "delta": base64.b64encode(noise(n, 3000)).decode()})
            await ws.send_json({"type": "response.output_audio_transcript.delta", "delta": text})
            if not audio_first:
                await ws.send_json({"type": "response.output_audio.delta",
                                    "delta": base64.b64encode(noise(n, 3000)).decode()})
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
                await say(item.get("say", "Hello there!"), audio_first=item.get("audio_first", False))
            elif k == "tool":
                if item.get("one_response"):  # Sophon's gateway: filler and call in one response
                    await ws.send_json({"type": "response.created"})
                    await ws.send_json({"type": "response.output_audio_transcript.delta", "delta": item["say"]})
                    await ws.send_json({"type": "response.output_audio.delta",
                                        "delta": base64.b64encode(noise(1200, 3000)).decode()})
                    await ws.send_json({"type": "response.function_call_arguments.done", "call_id": "c1",
                                        "name": "ask_hermes", "arguments": json.dumps({"task": item["task"]})})
                    await ws.send_json({"type": "response.output_audio_transcript.done", "transcript": item["say"]})
                    await ws.send_json({"type": "response.done"})
                    return
                await say(item.get("say", "Let me check."), 1200)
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
                                        "delta": base64.b64encode(noise(2400, 3000)).decode()})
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
                whole = base64.b64decode(ev["audio"])
                seen.setdefault("chunks", []).append(len(whole))
                # per 40 ms (the listener's usual append; the real engine
                # judges every 20 ms frame): an append that carries a held
                # burst at once (speaker.py) is not one loud chunk
                for k in range(0, len(whole), 1280):
                    raw = whole[k:k + 1280]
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
                if seen["utterances"][-1].get("no_answer"):
                    continue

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
        self.voice = "a"  # "b": another person (FakeEmbed)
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
                other = self.voice == "b" and self.level and lvl == self.level
                await self.ws.send_bytes(voice_b(DEV_FRAME // 2, lvl) if other else noise(DEV_FRAME // 2, lvl))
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

    async def say(self, seconds=0.25, level=SPEECH):
        self.level = level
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
        fake.seen.setdefault("conversation", []).append(body.get("conversation"))
        reply = {"weather today": "Sunny, 31 degrees.", "and tomorrow?": "Tomorrow rain, 27 degrees."}
        if body["text"].startswith("slow "):
            await asyncio.sleep(1.5)  # the user waits; room talk comes in between
        return web.json_response({"reply": reply.get(body["text"], "Es ist 15 Uhr."), "language": "English"})

    sophon = web.Application()
    sophon.router.add_get("/v1/realtime", fake.handler)
    s_srv = await simclock.Served(sophon, str(tmp_path / "sophon.sock")).start()
    ask = web.Application()
    ask.router.add_post("/v1/ask", fake_ask)
    sock = str(tmp_path / "ask.sock")
    runner = web.AppRunner(ask)
    await runner.setup()
    await web.UnixSite(runner, sock).start()
    tok = tmp_path / "token"
    tok.write_text("t0k")
    cfg = {"upstream": "ws://sophon/v1/realtime", "upstreamSocket": s_srv.path, "askSocket": sock, "tokenFile": str(tok),
           **FAST, **(cfg_extra or {})}
    client = await simclock.Served(b.device_app(cfg), str(tmp_path / "device.sock")).start()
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


# what Sophon's gateway says before a tool call (gi-infra: sophon-talk.patch)
FILLERS = ("Let me check.", "Ich schaue nach.", "ขอเช็กสักครู่ครับ")


# --- pure functions --------------------------------------------------------------
def test_everything_sent_is_compact_json():
    assert d.phase("replying") == '{"type":"phase","value":"replying"}'
    assert d.phase("idle", followup=False) == '{"type":"phase","value":"idle","followup":false}'
    assert '"follow_up_ms":0' in d.compact({"type": "hello", "follow_up_ms": 0})


def test_leadin_goodbye_echo_detection():
    assert d.is_leadin("Let me check.") and d.is_leadin(" Let me check that.") and d.is_leadin("我查一下。")
    assert not d.is_leadin("It's 26 degrees and clear right now.")
    # Sophon's fillers in the user's language, and nothing longer
    assert all(d.is_leadin(x) for x in FILLERS)
    for x in ("Ich schaue nach. Der Fernseher ist aus.", "Ich schaue nach, aus.", "ขอเช็กสักครู่ครับ ปิดทีวีแล้วครับ",
              "Ich schaue gern fern.", "ปิดทีวีแล้วครับ"):
        assert not d.is_leadin(x), x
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
        # one conversation id for both asks: the gateway's history window per conversation
        conv = fake.seen["conversation"]
        assert len(conv) == 2 and conv[0] and conv[0] == conv[1] and conv[0].isalnum()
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


def test_barge_in_cuts_the_reply(tmp_path, caplog):
    """echoMode 1 (the default): the mic goes to Sophon during the reply,
    echo removed; Sophon's speech_started over it cuts the reply."""
    caplog.set_level(logging.INFO, logger="voice-sophon.device")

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
        # the speaker check's first look (0.5 s of voice) + the fake's detector;
        # Dave's bar for a barge-in: within ~1 s
        assert reaction < 1.0, reaction
        await talk
        assert fake.seen["cancels"] >= 1
        k = await dev.until(lambda e: e[1] == "idle", 4, j)
        assert len(fake.seen["utterances"]) == 2  # what the user said over the reply reached Sophon
        # the reply was cut: not all of its 4 s (the fake sends it at twice
        # real time, so ~2.8 s had arrived by the cut ~0.9 s in) + the answer
        assert dev.pcm < 48000 * 3.6, dev.pcm
        assert fake.seen["sessions"] == 1 and not any(over(e) for e in dev.events[:k + 1])
        await teardown(c, rest, dev)
    run(t())
    msgs = [r.getMessage() for r in caplog.records]
    assert any("barge-in by Sophon: reply cut" in m for m in msgs)  # Sophon cut it, not the local detector
    assert not any("barge-in: reply cut" in m for m in msgs)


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


@pytest.mark.parametrize("filler", FILLERS)
def test_no_answer_after_a_filler_is_audible(tmp_path, filler):
    """The filler is not the answer, in any language: when none follows the
    tool's result, the device plays its error sound."""
    async def t():
        c, fake, rest = await setup(tmp_path, [{"kind": "tool", "one_response": True, "say": filler,
                                                "task": "weather today", "no_answer": True}])
        dev = await connect(c)
        await dev.wake()
        await dev.say()
        await dev.until(over, 6)
        assert fake.seen["ask"] == ["weather today"] and any(audible_error(e) for e in dev.events)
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

        async def tool_output(self, name, args, conversation=None):
            if "slow" in args:
                await asyncio.sleep(1.2)
                slow.set()
            return await real(self, name, args, conversation)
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
    f.write_text(json.dumps({"bargeK": 2.5, "bargeMs": 350, "bogus": 1, "bargeRms": "x", "gateP": True}))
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


class NoSpeech:
    """A VAD that hears no speech in noise (what Silero does with room noise)."""

    def __call__(self, window):
        return 0.0


def test_noise_gate_brings_the_room_down_and_passes_speech():
    g = d.NoiseGate(vad=LevelVad())
    g.vad.level = 0.05
    room = b"".join(frames(0.018, 200, 1))  # an AGC'd room above Sophon's 0.01 floor
    out = np.frombuffer(g.process(room[: len(room) // 640 * 640]), "<i2").astype(np.float32) / 32768
    tail = out[-16000:]
    assert float(np.sqrt((tail ** 2).mean())) < 0.006
    speech = b"".join(frames(0.15, 60, 2))
    out = np.frombuffer(g.process(speech[: len(speech) // 640 * 640]), "<i2").astype(np.float32) / 32768
    assert float(np.sqrt((out[1280:] ** 2).mean())) > 0.13  # speech passes (from the model's first window)
    quiet = b"".join(frames(0.002, 100, 3))
    out = g.process(quiet[: len(quiet) // 640 * 640])
    assert out == g.process(b"") + out  # length kept; a quiet room is not touched further


def test_noise_gate_holds_a_bursty_room_under_the_engine_floor():
    """2026-12-14 11:30: an aircon (floor 0.018 rms, bursts 2-3x) opened the
    old level gate on every burst; Sophon's engine saw 'speech' between
    words and never took the turn. Room noise that is no speech, however
    bursty, goes up under 0.01 (the engine's floor) in every frame."""
    rng = np.random.default_rng(5)
    env = 0.018 * np.exp(rng.normal(0, 0.35, 500))
    env[rng.random(500) < 0.08] *= 2.5  # bursts stay under the stand-in's speech level
    x = np.concatenate([rng.normal(0, e, 320) for e in env])
    g = d.NoiseGate(vad=NoSpeech())
    out = np.frombuffer(g.process((x * 32768).astype("<i2").tobytes()), "<i2").astype(np.float32) / 32768
    fr = np.sqrt((out[8000:].reshape(-1, 320) ** 2).mean(1))  # after the gate's first close (0.5 s)
    assert float(fr.max()) < 0.01, float(fr.max())


def test_false_barge_in_ends_the_turn_instead_of_streaming_the_room(tmp_path):
    """A barge-in Sophon hears no speech after (a knock over the reply): the
    turn is over within bargeWait (thinking, idle: the device's window), the
    mic is not streamed on and on."""
    async def t():
        c, fake, rest = await setup(tmp_path, [{"kind": "long", "say": "A long story.", "heard": "Story!"}],
                                    cfg_extra={"bargeWait": 0.6, "echoMode": 0})  # the local detector (fallback)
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


# --- who the conversation is with (near field, language, the window) ----------
def db_under(level, dB):
    return int(level * 10 ** (-dB / 20))


def test_script_of():
    assert d.script_of("The living room aircon is on.") == "latin"
    assert d.script_of("Es ist 15 Uhr.") == "latin"
    assert d.script_of("ยังหาไม่เจอครับ รบกวนบอกชื่อโรงอาหาร") == "thai"
    assert d.script_of("ok") is None and d.script_of("27") is None


def test_soft_follow_ups_are_answered(tmp_path):
    """The waker's follow-ups 10 and 15 dB softer than the wake utterance
    are theirs (Dave: soft voices must work): answered, one session."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "tool", "task": "weather today"},
            {"kind": "tool", "task": "and tomorrow?"},
            {"kind": "direct", "say": "You're welcome!"},
        ])
        dev = await connect(c)
        await dev.wake()
        for lvl in (SPEECH, db_under(SPEECH, 10), db_under(SPEECH, 15)):
            start = len(dev.events)
            await dev.say(0.3, lvl)
            await dev.until(lambda e: e[1] == "idle", 6, start)
            assert dev.phases(start)[-3:] == ["thinking", "replying", "idle"], (lvl, dev.phases(start))
            await asyncio.sleep(0.3)
        assert fake.seen["ask"] == ["weather today", "and tomorrow?"]
        assert fake.seen["sessions"] == 1
        await teardown(c, rest, dev)
    run(t())


def test_soft_waker_keeps_a_soft_conversation(tmp_path):
    """No absolute level: a soft voice that woke the device (-15 dB) is
    followed at its own level, also -10 dB under that."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "Hello!"}, {"kind": "direct", "say": "Sure."},
        ])
        dev = await connect(c)
        await dev.wake()
        await asyncio.sleep(0.5)  # the gate learns the (quiet) room first, as with the real device
        soft = db_under(SPEECH, 15)
        for lvl in (soft, db_under(soft, 10)):
            start = len(dev.events)
            await dev.say(0.3, lvl)
            await dev.until(lambda e: e[1] == "idle", 6, start)
            assert "replying" in dev.phases(start)
            await asyncio.sleep(0.3)
        await teardown(c, rest, dev)
    run(t())


def test_room_talk_is_not_answered_and_the_conversation_ends(tmp_path):
    """2026-12-12 18:23-18:30: people talking in the room (Thai, 11-20 dB
    under Dave at the device) kept the conversation open for 7 min, Sophon
    answering them. Now: speech far under the waker is no turn (no
    listening, nothing played, no ask_hermes), and the conversation ends
    conversationIdle after the last reply although the room keeps talking."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "tool", "task": "weather today"},
            {"kind": "direct", "say": "อยากรู้เรื่องอะไรครับ?"},
            {"kind": "tool", "task": "หาโรงอาหาร"},
            {"kind": "direct", "say": "ยังหาไม่เจอครับ"},
            {"kind": "direct", "say": "ยังหาไม่เจอครับ"},
        ], cfg_extra={"conversationIdle": 2.0})
        dev = await connect(c)
        await dev.wake()
        await dev.say(0.3)
        await dev.until(lambda e: e[1] == "idle", 6)
        pcm = dev.pcm
        t_reply = dev.now()
        start = len(dev.events)
        room = db_under(SPEECH, 20)

        async def chatter():
            while True:
                await dev.say(0.4, room)
                await asyncio.sleep(0.3)
        ch = asyncio.ensure_future(chatter())
        # over: by the listener (idle, no window) or the device's window
        # (it never went back to listening, so it closes on time)
        i = await dev.until(lambda e: over(e) or e[1] == "window closed", 8, start)
        ch.cancel()
        assert len(fake.seen["utterances"]) >= 3  # Sophon heard the room talk ...
        assert dev.pcm == pcm, "room talk was answered"  # ... nothing of it played
        assert fake.seen["ask"] == ["weather today"]  # no tool call for it ran
        assert "listening" not in dev.phases(start) and "replying" not in dev.phases(start)
        # over within the window (2 s after the reply played + delays), not later
        assert dev.events[i][0] - t_reply < 2.0 + 1.5, dev.events[i][0] - t_reply
        await asyncio.sleep(0.2)
        assert fake.seen["open"] == 0
        await teardown(c, rest, dev)
    run(t())


def test_ends_by_itself_after_the_last_answer(tmp_path):
    """No goodbye, nobody speaks: over conversationIdle after the reply,
    by the listener (also without the device's window)."""
    async def t():
        c, fake, rest = await setup(tmp_path, [{"kind": "direct", "say": "Hi!"}],
                                    cfg_extra={"conversationIdle": 1.0})
        dev = await connect(c, flush=False)
        await dev.wake()
        await dev.say()
        j = await dev.until(lambda e: e[1] == "idle", 4)
        i = await dev.until(over, 4)
        assert 0.8 < dev.events[i][0] - dev.events[j][0] < 2.0 + 1.0
        await teardown(c, rest, dev)
    run(t())


def test_room_talk_between_follow_ups_does_not_cut_the_user(tmp_path):
    """Room talk, then the waker asks again within the window: answered."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "Hello!"},
            {"kind": "direct", "say": "สวัสดีครับ"},
            {"kind": "tool", "task": "and tomorrow?"},
        ], cfg_extra={"conversationIdle": 3.0})
        dev = await connect(c)
        await dev.wake()
        await dev.say(0.3)
        await dev.until(lambda e: e[1] == "idle", 4)
        await asyncio.sleep(0.3)
        pcm = dev.pcm
        await dev.say(0.4, db_under(SPEECH, 22))
        await asyncio.sleep(0.6)
        assert dev.pcm == pcm
        start = len(dev.events)
        await dev.say(0.3, db_under(SPEECH, 6))
        await dev.until(lambda e: e[1] == "idle", 6, start)
        assert "replying" in dev.phases(start) and fake.seen["ask"] == ["and tomorrow?"]
        await teardown(c, rest, dev)
    run(t())


def test_reply_in_another_language_is_not_played(tmp_path):
    """Sophon switching to Thai in an English conversation answers speech
    it overheard (its detector took it for the user's): not played."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "It is sunny today."},
            {"kind": "direct", "say": "อ่อ ขอโทษครับ ผมถามชื่อโรงอาหารน่ะครับ", "audio_first": True},
        ])
        dev = await connect(c)
        await dev.wake()
        await dev.say(0.3)
        await dev.until(lambda e: e[1] == "idle", 4)
        await asyncio.sleep(0.3)
        pcm = dev.pcm
        start = len(dev.events)
        await dev.say(0.3, db_under(SPEECH, 12))  # near enough to be a turn; the reply gives it away
        await dev.until(lambda e: e[1] == "idle", 4, start)
        await asyncio.sleep(0.3)
        assert dev.pcm == pcm
        await teardown(c, rest, dev)
    run(t())


def test_user_switching_language_is_answered(tmp_path):
    """The waker themselves switching language (at their own level): answered."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "It is sunny today."},
            {"kind": "direct", "say": "วันนี้แดดดีครับ อากาศร้อน"},
        ])
        dev = await connect(c)
        await dev.wake()
        await dev.say(0.3)
        await dev.until(lambda e: e[1] == "idle", 4)
        await asyncio.sleep(0.3)
        pcm = dev.pcm
        start = len(dev.events)
        await dev.say(0.3, db_under(SPEECH, 2))
        await dev.until(lambda e: e[1] == "idle", 4, start)
        assert dev.pcm > pcm and "replying" in dev.phases(start)
        await teardown(c, rest, dev)
    run(t())


def test_task_in_another_language_is_not_run_and_reopens_no_window(tmp_path):
    """A turn near enough by level whose ask_hermes task is in another
    language than the conversation (overheard Thai): not run, and the
    conversation still ends conversationIdle after the last real answer."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "It is sunny today."},
            {"kind": "tool", "task": "ช่วยหาข้อมูลโรงอาหาร"},
        ], cfg_extra={"conversationIdle": 1.5})
        dev = await connect(c, flush=False)
        await dev.wake()
        await dev.say(0.3)
        j = await dev.until(lambda e: e[1] == "idle", 4)
        await asyncio.sleep(0.3)
        await dev.say(0.3, db_under(SPEECH, 12))
        i = await dev.until(over, 6)
        assert fake.seen["ask"] == []
        assert dev.events[i][0] - dev.events[j][0] < 1.5 + 0.1 + 1.0 + 1.0
        await teardown(c, rest, dev)
    run(t())


def test_soft_turn_lead_in_waits_for_its_task(tmp_path):
    """A soft turn (room talk just over the floor): its lead-in is held
    until the ask_hermes task shows the language. Thai task in an English
    conversation: neither the lead-in nor the call; an English task: both."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "It is sunny today."},
            {"kind": "tool", "task": "ช่วยหาข้อมูลโรงอาหาร"},
            {"kind": "tool", "task": "and tomorrow?"},
        ], cfg_extra={"conversationIdle": 3.0})
        dev = await connect(c)
        await dev.wake()
        await dev.say(0.3)
        await dev.until(lambda e: e[1] == "idle", 4)
        await asyncio.sleep(0.3)
        pcm = dev.pcm
        await dev.say(0.3, db_under(SPEECH, 12))
        await asyncio.sleep(1.0)
        assert dev.pcm == pcm and fake.seen["ask"] == []
        start = len(dev.events)
        await dev.say(0.3, db_under(SPEECH, 12))
        await dev.until(lambda e: e[1] == "idle", 6, start)
        assert fake.seen["ask"] == ["and tomorrow?"] and dev.pcm > pcm
        await teardown(c, rest, dev)
    run(t())


@pytest.mark.parametrize("first, filler, task", [
    ("It is sunny today.", "ขอเช็กสักครู่ครับ", "and tomorrow?"),
    ("วันนี้อากาศดีมากครับ", "Ich schaue nach.", "พรุ่งนี้อากาศเป็นยังไง"),
])
def test_soft_turn_filler_in_another_script_is_no_answer(tmp_path, first, filler, task):
    """The filler's response ends before the call comes: only the task shows
    the turn's language, so the request is still run."""
    async def t():
        c, fake, rest = await setup(tmp_path, [{"kind": "direct", "say": first}, {"kind": "tool", "say": filler, "task": task}],
                                    cfg_extra={"conversationIdle": 3.0})
        dev = await connect(c)
        await dev.wake()
        await dev.say(0.3)
        await dev.until(lambda e: e[1] == "idle", 4)
        await asyncio.sleep(0.3)
        pcm, start = dev.pcm, len(dev.events)
        await dev.say(0.3, db_under(SPEECH, 12))
        await dev.until(lambda e: e[1] == "idle", 6, start)
        assert fake.seen["ask"] == [task] and dev.pcm > pcm
        await teardown(c, rest, dev)
    run(t())


def test_short_thai_reply_and_task_are_caught(tmp_path):
    assert d.script_of("ยังหาไม่เจอครับ") == "thai" and d.script_of("หาโรงอาหาร") == "thai"
    dev = d.Device.__new__(d.Device)
    dev.conv_script, dev.ref_db, dev.last_db = "latin", -15.0, -27.0
    assert d.Device.wrong_script(dev, "หาโรงอาหาร") and d.Device.wrong_script(dev, "สวัสดีครับ")
    assert not d.Device.wrong_script(dev, "สวัสดีครับ", 15)  # streaming: too short to judge yet


def test_tool_call_for_room_talk_is_not_run(tmp_path):
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "Hello!"},
            {"kind": "tool", "task": "ช่วยหาข้อมูลโรงอาหาร"},
        ], cfg_extra={"conversationIdle": 3.0})
        dev = await connect(c)
        await dev.wake()
        await dev.say(0.3)
        await dev.until(lambda e: e[1] == "idle", 4)
        await asyncio.sleep(0.3)
        await dev.say(0.4, db_under(SPEECH, 20))
        await asyncio.sleep(1.0)
        assert fake.seen["ask"] == []
        outs = [e for e in fake.seen["up"] if e["type"] == "conversation.item.create"]
        assert outs and outs[-1]["item"]["output"] == d.NOT_FOR_US
        await teardown(c, rest, dev)
    run(t())


def test_soft_onset_rising_to_the_users_level_is_a_turn(tmp_path):
    """An utterance that starts soft (taken for room talk at its onset)
    and goes on at the waker's level is the user's: answered."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "Hello!"}, {"kind": "direct", "say": "Sure, here you go."},
        ])
        dev = await connect(c)
        await dev.wake()
        await dev.say(0.3)
        await dev.until(lambda e: e[1] == "idle", 4)
        await asyncio.sleep(0.3)
        start = len(dev.events)
        dev.level = db_under(SPEECH, 25)
        await asyncio.sleep(0.4)
        dev.level = SPEECH
        await asyncio.sleep(0.4)
        dev.level = 0
        await dev.until(lambda e: e[1] == "idle", 4, start)
        assert "listening" in dev.phases(start) and "replying" in dev.phases(start)
        await teardown(c, rest, dev)
    run(t())


def test_german_soft_follow_up_keeps_its_language(tmp_path):
    """The language hint is only overridden across scripts (Thai vs Latin):
    a soft German follow-up in an English conversation is answered in German."""
    dev = d.Device.__new__(d.Device)
    dev.peer = "x"
    dev.conv_lang, dev.ref_db, dev.last_db = "English", -15.0, -30.0
    assert d.Device.keep_language(dev, "(Say this to the user in German.) Es ist 15 Uhr.").startswith(
        "(Say this to the user in German.)")
    assert d.Device.keep_language(dev, "(Say this to the user in Thai.) Es ist 15 Uhr.").startswith(
        "(Say this to the user in German.)")
    dev.last_db = -16.0  # at the waker's level: their own switch
    assert d.Device.keep_language(dev, "(Say this to the user in Thai.) x").startswith("(Say this to the user in Thai.)")


def test_room_talk_while_the_user_waits_is_not_answered(tmp_path):
    """Room talk overheard while the user's question waits for its answer:
    the user's answer comes; Sophon's Thai reply to the room is not played."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "It is sunny today."},
            {"kind": "tool", "task": "slow weather today"},
            {"kind": "direct", "say": "อ่อ ขอโทษครับ ผมถามชื่อโรงอาหารน่ะครับ บอกมาได้เลยครับ", "audio_first": True},
        ], cfg_extra={"answerWait": 3.0, "echoMode": 0})  # room talk over the lead-in reaches Sophon only without the echo remover
        dev = await connect(c)
        await dev.wake()
        await dev.say(0.3)
        await dev.until(lambda e: e[1] == "idle", 4)
        await asyncio.sleep(0.3)
        start = len(dev.events)
        await dev.say(0.3)  # the user's question (its answer comes, 1.5 s later)
        await asyncio.sleep(0.5)  # a real gap: two utterances for Sophon
        await dev.say(0.4, db_under(SPEECH, 22))  # room talk while it waits
        await dev.until(lambda e: e[1] == "idle", 8, start)
        await asyncio.sleep(0.5)
        assert fake.seen["ask"] == ["slow weather today"]
        assert len(fake.seen["utterances"]) == 3  # the room talk was its own utterance, and Sophon answered it
        heard = [x for _, k, x in dev.events[start:] if k == "pcm"]
        # the lead-in and the answer (1200 + 6000 samples), nothing of the Thai reply
        assert sum(heard) <= (1200 + 6000) * 2, sum(heard)
        await teardown(c, rest, dev)
    run(t())


def test_room_tool_call_while_the_user_waits_keeps_the_users_answer(tmp_path):
    """Room talk makes Sophon call ask_hermes while the user's own call is
    pending: that call is refused, the user's answer still comes."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "It is sunny today."},
            {"kind": "tool", "task": "slow weather today"},
            {"kind": "tool", "task": "find the canteen"},
        ], cfg_extra={"answerWait": 3.0, "echoMode": 0})  # room talk over the lead-in reaches Sophon only without the echo remover
        dev = await connect(c)
        await dev.wake()
        await dev.say(0.3)
        await dev.until(lambda e: e[1] == "idle", 4)
        await asyncio.sleep(0.3)
        start = len(dev.events)
        await dev.say(0.3)
        await asyncio.sleep(0.5)
        await dev.say(0.4, db_under(SPEECH, 22))
        await dev.until(lambda e: e[1] == "idle", 8, start)
        assert fake.seen["ask"] == ["slow weather today"]
        outs = [e["item"]["output"] for e in fake.seen["up"] if e["type"] == "conversation.item.create"]
        assert d.NOT_FOR_US in outs
        heard = sum(x for _, k, x in dev.events[start:] if k == "pcm")
        assert heard >= (1200 + 6000) * 2, heard  # the lead-in and the user's answer
        await teardown(c, rest, dev)
    run(t())


def test_short_thai_reply_to_room_talk_is_not_played(tmp_path):
    """A short reply in another language (too short for the streaming
    check) to a soft turn: held, judged whole at its end, not played."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "It is sunny today."},
            {"kind": "direct", "say": "สวัสดีครับ", "audio_first": True},
        ], cfg_extra={"conversationIdle": 3.0})
        dev = await connect(c)
        await dev.wake()
        await dev.say(0.3)
        await dev.until(lambda e: e[1] == "idle", 4)
        await asyncio.sleep(0.3)
        pcm = dev.pcm
        await dev.say(0.3, db_under(SPEECH, 12))
        await dev.until(lambda e: len(fake.seen["utterances"]) == 2, 4)
        await asyncio.sleep(0.6)
        assert dev.pcm == pcm
        await teardown(c, rest, dev)
    run(t())


def test_unanswered_follow_ups_keep_the_conversation_open(tmp_path):
    """2026-12-14 11:30: after an answer, the user spoke three times (at
    the waker's level) and Sophon answered none; the silence clock armed
    after the answer ran on and ended the conversation 0.5 s into the
    user's fourth try. Now speech for us, answered or not, starts the
    clock again at its end, and the conversation never ends while such
    speech is under way."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "Done."},
            {"kind": "silent"}, {"kind": "silent"},
            {"kind": "direct", "say": "Cooling now."},
        ], cfg_extra={"conversationIdle": 1.5})
        dev = await connect(c, flush=False)
        await dev.wake()
        await dev.say(0.3)
        j = await dev.until(lambda e: e[1] == "idle", 4)
        t_reply = dev.events[j][0]
        start = len(dev.events)
        # two unanswered utterances, then a long one that runs past the
        # deadline the answer alone would have set (1.5 s + delays)
        await asyncio.sleep(0.6)
        await dev.say(0.3)
        await asyncio.sleep(0.8)
        await dev.say(0.3)
        await asyncio.sleep(0.8)
        await dev.say(2.5)
        assert not any(over(e) for e in dev.events[start:]), [(round(t, 2), k) for t, k, _ in dev.events[start:]]
        assert dev.now() - t_reply > 1.5 + 0.1 + 1.0 + 0.5  # past the old deadline
        await dev.until(lambda e: e[1] == "replying", 4, start)  # the fourth was answered
        i = await dev.until(over, 8, start)  # and it still ends by itself afterwards
        assert dev.events[i][0] > dev.events[j][0]
        await teardown(c, rest, dev)
    run(t())


def test_room_talk_with_a_loud_onset_keeps_the_users_waiting_turn(tmp_path):
    """2026-12-15 14:44: Dave's request waited for its answer; an
    utterance with a loud onset began (a turn for us at its start) and
    was judged room talk at its end. begin_speech had already started a
    new turn, so Dave's turn was forgotten: its ask_hermes result went up
    as stale, nothing was answered and the quiet clock ended the
    conversation. Now the waiting turn comes back and is answered."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "It is sunny today."},
            {"kind": "tool", "task": "slow weather today"},
            {"kind": "silent"},
        ], cfg_extra={"answerWait": 3.0, "conversationIdle": 2.0})
        dev = await connect(c)
        await dev.wake()
        await dev.say(0.3)
        await dev.until(lambda e: e[1] == "idle", 4)
        await asyncio.sleep(0.3)
        start = len(dev.events)
        await dev.say(0.3)  # the user's request (its result comes 1.5 s later)
        await dev.until(lambda e: e[1] == "thinking", 2, start)
        await asyncio.sleep(0.3)
        # room talk: a loud onset (a door, a laugh close by), then far
        dev.level = SPEECH
        await asyncio.sleep(0.05)
        dev.level = db_under(SPEECH, 25)
        await asyncio.sleep(1.2)
        dev.level = 0
        await dev.until(lambda e: e[1] == "replying", 6, start)
        await dev.until(lambda e: e[1] == "idle", 6, start)
        assert fake.seen["ask"] == ["slow weather today"]
        outs = [e["item"]["output"] for e in fake.seen["up"] if e["type"] == "conversation.item.create"]
        assert d.STALE_RESULT not in outs, outs
        await teardown(c, rest, dev)
    run(t())


# --- whose speech goes to Sophon (speaker.py) ---------------------------------
def test_other_voice_right_after_the_request_never_reaches_sophon(tmp_path):
    """2026-12-15 14:42 / 14:53: other people talking at the waker's level
    right after the request (the AGC lifts them: no level rule can tell).
    Their voice is not the waker's: Sophon gets the room floor instead, its
    turn ends, the request is answered, and nothing of theirs is a turn or
    an ask_hermes task."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "Hello!"},
            {"kind": "tool", "task": "weather today"},
            {"kind": "tool", "task": "die Metadaten vom Torrent"},
        ], cfg_extra={"conversationIdle": 3.0})
        dev = await connect(c)
        await dev.wake()
        await dev.say(1.2)  # the waker (voice a): enrolled
        await dev.until(lambda e: e[1] == "idle", 4)
        await asyncio.sleep(0.3)
        start = len(dev.events)

        async def chatter():
            await asyncio.sleep(0.05)
            dev.voice = "b"
            while True:
                await dev.say(0.6, SPEECH)  # at the waker's level
                await asyncio.sleep(0.05)
        await dev.say(0.6)
        ch = asyncio.ensure_future(chatter())
        try:
            await dev.until(lambda e: e[1] == "replying", 6, start)
            await dev.until(lambda e: e[1] == "idle", 6, start)
            await asyncio.sleep(1.0)
        finally:
            ch.cancel()
            dev.voice, dev.level = "a", 0
        assert fake.seen["ask"] == ["weather today"]
        assert len(fake.seen["utterances"]) == 2  # the chatter never was speech for Sophon
        await teardown(c, rest, dev)
    run(t())


@pytest.mark.parametrize("who", ["waker", "other"])
def test_over_a_reply_the_waker_cuts_it_someone_else_does_not(tmp_path, who):
    """The enrolled waker talking over a reply: Sophon hears them and cuts
    it (barge-in still works through the speaker check). Someone else
    talking over it at the same level: Sophon never hears it, the reply
    plays on."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "Hi!"},
            {"kind": "long", "say": "Here is a very long story about the weather."},
            {"kind": "direct", "say": "Okay."},
        ], cfg_extra={"conversationIdle": 3.0})
        dev = await connect(c)
        await dev.wake()
        await dev.say(1.2)  # enrolled
        await dev.until(lambda e: e[1] == "idle", 4)
        await asyncio.sleep(0.3)
        start = len(dev.events)
        await dev.say(0.6)
        i = await dev.until(lambda e: e[1] == "replying", 4, start)
        await asyncio.sleep(0.6)
        dev.voice = "b" if who == "other" else "a"
        t0 = dev.now()
        # 6 dB over the first turn: the fake echo remover, having learned this
        # session's echo, keeps a same-level voice under the fake's 0.01 also
        # without the speaker gate (speakerGate 0 fails the same way)
        talk = asyncio.ensure_future(dev.say(0.8, 2 * SPEECH))
        if who == "waker":
            j = await dev.until(lambda e: e[1] == "listening", 2, i)
            # the speaker check (first look 0.5 s of voice, else 0.8 s) + the fake's detector
            assert dev.events[j][0] - t0 < 1.2, dev.events[j][0] - t0
            await talk
            assert fake.seen["cancels"] >= 1 and len(fake.seen["utterances"]) == 3
        else:
            await talk
            dev.voice = "a"
            await asyncio.sleep(0.3)
            assert len(fake.seen["utterances"]) == 2 and fake.seen["cancels"] == 0
            assert "listening" not in dev.phases(i)
        await teardown(c, rest, dev)
    run(t())


def test_second_person_waking_it_is_answered(tmp_path):
    """Another member of the household says the wake word inside the
    conversation and asks: their voice is enrolled too, answered."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "Hello!"},
            {"kind": "tool", "task": "and tomorrow?"},
        ], cfg_extra={"conversationIdle": 3.0})
        dev = await connect(c)
        await dev.wake()
        await dev.say(1.2)
        await dev.until(lambda e: e[1] == "idle", 4)
        await asyncio.sleep(0.3)
        start = len(dev.events)
        await dev.wake()  # the second person's wake word
        dev.voice = "b"
        await dev.say(1.2)
        dev.voice = "a"
        await dev.until(lambda e: e[1] == "replying", 6, start)
        await dev.until(lambda e: e[1] == "idle", 6, start)
        assert fake.seen["ask"] == ["and tomorrow?"]
        await teardown(c, rest, dev)
    run(t())


def test_a_new_conversation_enrolls_whoever_wakes_it(tmp_path):
    """Each conversation starts from nothing: a guest (voice b) who wakes
    the device is answered; voice a, the earlier waker, is not theirs now."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "Hi guest!"},
            {"kind": "direct", "say": "Should not be heard."},
        ], cfg_extra={"conversationIdle": 2.0})
        dev = await connect(c)
        dev.voice = "b"
        await dev.wake()
        await dev.say(1.2)
        await dev.until(lambda e: e[1] == "replying", 4)
        await dev.until(lambda e: e[1] == "idle", 4)
        await asyncio.sleep(0.3)
        dev.voice = "a"
        await dev.say(1.0)
        await asyncio.sleep(1.0)
        assert len(fake.seen["utterances"]) == 1
        await teardown(c, rest, dev)
    run(t())


@pytest.mark.parametrize("mode", ["slow", "broken"])
def test_speaker_model_slow_or_broken_forwards_the_waker(tmp_path, mode):
    """The model slower than the budget or failing: speech is forwarded
    (never silently dropping the waker)."""
    async def t():
        c, fake, rest = await setup(tmp_path, [
            {"kind": "direct", "say": "Hello!"},
            {"kind": "direct", "say": "Sure."},
        ], cfg_extra={"conversationIdle": 3.0})
        dev = await connect(c)
        await dev.wake()
        await dev.say(1.2)
        await dev.until(lambda e: e[1] == "idle", 4)
        await asyncio.sleep(0.3)
        start = len(dev.events)
        EMBED.delay, EMBED.fail = (0.4, False) if mode == "slow" else (0.0, True)
        try:
            await dev.say(0.8)
            await dev.until(lambda e: e[1] == "replying", 6, start)
        finally:
            EMBED.delay, EMBED.fail = 0.0, False
        await teardown(c, rest, dev)
    run(t())
