"""Unit tests of the watch's side of the listener (./watch.py): the fake
Sophon of test_device.py and a simulated watch behind the phone's relay.
Run: VOICE_SOPHON_SPEEX=<libspeex.so> python -m pytest test_watch.py"""

import asyncio
import base64
import types
import contextlib
import os
import struct

import numpy as np
import pytest
from aiohttp import WSMsgType, web
from aiohttp.test_utils import TestClient, TestServer

import bridge as b
import loud
import test_device as td  # replaces Silero and the speaker model with stand-ins
import watch as w
from watch_bench import SimWatch

pytestmark = pytest.mark.skipif(not os.environ.get(w.SPEEX_ENV), reason="no libspeex")
KEY = "ab" * 32
FAST = {**{k: v for k, v in td.FAST.items() if k not in ("followUpOpenDelay", "playLatency", "echoLate")}}


def tone(seconds, level=6000.0, rate=16000):
    t = np.arange(int(seconds * rate)) / rate
    return (level * np.sin(2 * np.pi * 440 * t)).astype(np.float32)


class Watch(SimWatch):
    """Behind the phone's relay; its user speaks noise at a level."""

    def __init__(self, ws, **kw):
        super().__init__(self.put, **kw)
        self.ws = ws
        self.level = 0
        self.voice = "a"
        self.mic = self.speech
        self.tasks = [asyncio.ensure_future(t) for t in (self.run(), self.recv())]

    async def put(self, m):
        if not self.ws.closed:
            await self.ws.send_bytes(m)

    def speech(self):
        if not self.level:
            return np.zeros(320, np.float32)
        x = np.frombuffer((td.voice_b if self.voice == "b" else td.noise)(320, self.level), "<i2")
        return np.pad(x, (0, 320 - x.size))  # voice_b's very first call is short

    async def recv(self):
        async for m in self.ws:
            if m.type == WSMsgType.BINARY:
                self.got(m.data)
        self.log("closed", None)

    async def say(self, seconds=0.3, level=td.SPEECH / w.GAIN):
        self.level = level
        await asyncio.sleep(seconds)
        self.level = 0

    async def close(self):
        for t in self.tasks:
            t.cancel()
        await self.ws.close()


async def setup(tmp_path, script=(), cfg_extra=None):
    client, fake, rest = await td.setup(tmp_path, script)
    cfg = {"upstream": f"ws://127.0.0.1:{rest[0].port}/v1/realtime", "askSocket": str(tmp_path / "ask.sock"),
           "tokenFile": "/nonexistent", **FAST, **(cfg_extra or {})}
    watches = TestClient(TestServer(w.app(b.Bridge(cfg), cfg)))
    await watches.start_server()
    return watches, client, fake, rest


async def connect(c, **kw):
    x = Watch(await c.ws_connect("/v1/watch", headers={"X-Device": KEY}), **kw)
    await x.start()
    return x


async def wait(pred, timeout=3.0):
    end = asyncio.get_running_loop().time() + timeout
    while not pred():
        assert asyncio.get_running_loop().time() < end, "timed out"
        await asyncio.sleep(0.02)


def case(tmp_path, script, body, cfg=None, **kw):
    async def t():
        watches, client, fake, rest = await setup(tmp_path, script, cfg)
        x = await connect(watches, **kw)
        try:
            await body(x, fake, client, watches)
        finally:
            await x.close()
            await watches.close()
            await td.teardown(client, rest)
    asyncio.run(t())


# --- codec, resampler, time ---------------------------------------------------


def test_codec_both_ways():
    x = np.concatenate([tone(0.5), np.zeros(1600, np.float32)])
    for enc, size in ((w.Encoder(8), 70), (w.Encoder(8, 9800), 25), (w.Encoder(10), 106)):
        dec = w.Decoder()
        frames = [enc(x[i:i + 320]) for i in range(0, x.size, 320)]
        assert {len(f) for f in frames} == {size}
        y = np.frombuffer(b"".join(map(dec, frames)), "<i2").astype(np.float32)
        assert 0.7 < np.sqrt((y[1600:6400] ** 2).mean() / (x[1600:6400] ** 2).mean()) < 1.3
        assert len(dec(None)) == 640  # a lost frame
        assert len(dec(b"\xff" * 5)) == 640 and len(dec(b"")) == 640  # garbage


def test_resampler_is_a_stream():
    x = tone(0.5, rate=24000)
    whole = w.Resampler()(x)
    r, rng, parts, i = w.Resampler(), np.random.default_rng(1), [], 0
    while i < x.size:
        n = int(rng.integers(1, 700))
        parts.append(r(x[i:i + n]))
        i += n
    y = np.concatenate(parts)
    assert abs(whole.size - x.size * 2 / 3) <= 1 and np.allclose(whole, y, atol=0.5)
    assert abs(np.sqrt((y[800:-800] ** 2).mean()) - 6000 / np.sqrt(2)) < 60
    high = w.Resampler()(6000 * np.sin(2 * np.pi * 9500 * np.arange(24000) / 24000).astype(np.float32))
    assert np.sqrt((high[800:-800] ** 2).mean()) < 20  # 9.5 kHz must not come back as 6.5 kHz


def speech_like(seconds, peak=12000.0, rate=16000, seed=4):
    """Syllables of a buzz: most energy low, peaks far above the mean."""
    n, rng = int(seconds * rate), np.random.default_rng(seed)
    t = np.arange(n) / rate
    x = sum(np.sin(2 * np.pi * 130 * k * t + k * k) / k for k in range(1, 40) if 130 * k < 7000)
    x = x * np.repeat(rng.uniform(0, 1, n // 1600 + 1) ** 2, 1600)[:n]
    return (x * peak / np.abs(x).max()).astype(np.float32)


def test_loud_is_a_stream_and_keeps_under_its_ceiling():
    x = np.concatenate([speech_like(2), np.zeros(4000), speech_like(1, 32000)]).astype(np.float32)
    p = loud.Loud(1.0)
    whole = np.concatenate([p(x), p.flush()])
    p, rng, parts, i = loud.Loud(1.0), np.random.default_rng(1), [], 0
    while i < x.size:
        n = int(rng.integers(0, 700))
        parts.append(p(x[i:i + n]))
        i += n
    assert np.array_equal(whole, np.concatenate(parts + [p.flush()]))
    assert 0 <= whole.size - x.size - loud.DELAY < 2 * loud.BLOCK
    up = np.fft.irfft(np.fft.rfft(whole), 8 * whole.size) * 8  # between the samples too
    assert np.abs(up).max() < 0.9 * 32768
    # the limiter does it, in time, not the clipping behind it
    jump = np.concatenate([np.full(8000, 300.0), np.random.default_rng(6).uniform(-32768, 32767, 8000)]).astype(np.float32)
    with pytest.MonkeyPatch.context() as m:
        m.setattr(loud.np, "clip", lambda v, *_: v)
        assert np.abs(loud.Loud(1.0)(jump)).max() <= loud.CEILING * 32768 + 1
    # a level that falls: the gain rises, but not in steps
    t = np.sin(2 * np.pi * 1000 * np.arange(16000) / 16000).astype(np.float32) * np.repeat([8000, 800], 8000)
    y = loud.Loud(1.0)(t)[8000 + loud.DELAY:12000]
    e, f = np.abs(np.fft.rfft(y * np.hanning(y.size))), np.fft.rfftfreq(y.size, 1 / 16000)
    assert e[f > 1600].max() < 0.0002 * e.max()


def test_loud_lifts_speech_not_pauses_and_can_be_off():
    x = speech_like(3)

    def bands(y):
        e, f = np.abs(np.fft.rfft(y)) ** 2, np.fft.rfftfreq(y.size, 1 / 16000)
        return [10 * np.log10(e[(f >= a) & (f < b)].sum()) for a, b in ((0, 250), (1000, 5000))]
    p = loud.Loud(1.0)
    low, high = np.subtract(bands(np.concatenate([p(x), p.flush()])[:x.size]), bands(x))
    assert high > 5 and low < 0, (low, high)
    hiss = np.random.default_rng(5).normal(0, 15, 16000).astype(np.float32)  # -67 dBFS
    assert loud.Loud(1.0)(hiss).std() <= hiss.std()
    p = loud.Loud(0.0)
    y = np.concatenate([p(x), p.flush()])
    assert np.allclose(y[loud.DELAY:loud.DELAY + x.size], x, atol=1)


def test_the_echos_reference_is_what_the_watch_plays():
    pcm = np.repeat(speech_like(1), 2)[: 24000].astype("<i2").tobytes()
    plain, s = w.Stream(1), w.Stream(1, 1.0)
    for x in (plain, s):
        for i in range(0, len(pcm), 3840):
            x.add(pcm[i:i + 3840])
        x.close()
    assert 0 <= len(s.pcm) - len(plain.pcm) <= 1 and len(s.pcm) == len(s.frames)
    dec, heard = w.Decoder(), []
    for f in s.frames:
        heard.append(np.frombuffer(dec(f), "<i2").astype(np.float32))
    a, b_ = np.concatenate(heard), np.concatenate(s.pcm)
    c = np.fft.irfft(np.fft.rfft(a, 2 * a.size) * np.conj(np.fft.rfft(b_, 2 * a.size)))
    assert c.max() > 0.8 * np.sqrt((a * a).sum() * (b_ * b_).sum())
    assert 200 <= int(np.argmax(c)) <= 240  # Speex's own delay
    click = np.zeros(24000, "<i2")
    click[-192:-120] = 20000
    s = w.Stream(1, 1.0)
    s.add(click.tobytes())
    s.close()
    assert np.abs(np.concatenate(s.pcm)).max() > 5000, "what loud.py held back is lost"


def test_loud_is_tuned_live(tmp_path):
    f = tmp_path / "t.json"
    for text, want in (('{"loud": 0}', 0.0), ('{"loud": 0.4}', 0.4), ('{"loud": 7}', 1.0), ("{}", 0.8), ("broken", 0.8), ('{"loud": 1%s}' % ("0" * 400), 0.8)):
        f.write_text(text)
        x = w.WatchDevice(b.Bridge({"tokenFile": "/nonexistent", "upstream": "", "askSocket": ""}), w.WatchSocket(None, 1), "t",
                          {**FAST, "loud": 0.8, "tuningFile": str(f)})
        x.load_tuning()
        assert x.loud == want, text
    f.write_text('{"loud": 1, "loudNoise": 1}')
    assert td.d.read_tuning(str(f)) == {}  # the Voice PE has no such thing


def test_how_loud_follows_the_noise_around():
    x = w.WatchDevice(b.Bridge({"tokenFile": "/nonexistent", "upstream": "", "askSocket": ""}), w.WatchSocket(None, 1), "t",
                      {**FAST, "tuningFile": "/nonexistent"})

    def boost(noise, speech=0.05):
        x.around.clear()
        x.around.extend([speech, speech, speech, noise] * 60)  # somebody talks most of the time
        return x.boost()
    assert boost(0.001) == 0 and boost(0.004) == boost(0.05) == 1 and 0.3 < boost(0.002) < 0.7
    x.loud = 0.5
    assert boost(0.01) == 0.5
    x.loud_noise = 0.0
    assert boost(0.0001) == 0.5
    x.loud_noise = 0.004
    x.around.clear()
    assert x.boost() == 0  # nothing heard yet
    x.conv_open = False

    async def lost():
        frame = w.Encoder(8, 9800)(tone(0.02, 300))
        await x.on_audio(0, [frame, frame])
        await x.on_audio(60, [frame, frame])  # 58 lost ones are no silence
        await x.on_audio(90, [])
        assert len(x.around) == 4
        x.sock.streams.append(w.Stream(1))
        await x.on_audio(118, [frame])  # while a reply is on its way
        x.sock.streams.clear()
        x.echo.audible = lambda: True
        await x.on_audio(119, [frame])  # or sounds
        assert len(x.around) == 4
    asyncio.run(lost())


def test_loud_comes_from_the_configuration(tmp_path):
    async def body(x, fake, *_):
        await x.until("state", (w.LISTENING, 0))
        await x.say()
        await x.until("play")
        assert boosts == [0.7]

    boosts, real = [], w.Stream.__init__

    def init(self, number, boost=0.0):
        boosts.append(boost)
        real(self, number, boost)
    with pytest.MonkeyPatch.context() as m:
        m.setattr(w.Stream, "__init__", init)
        case(tmp_path, [{"kind": "direct", "say": "One."}], body, {"loud": 0.7, "loudNoise": 0})


@pytest.mark.parametrize("noise", [0, 30])
def test_the_reply_does_not_count_as_noise(tmp_path, noise):
    """The second reply is as loud as the first, however much of it the microphone picks up."""
    async def body(x, fake, *_):
        x.mic = lambda: np.random.default_rng().normal(0, noise + 0.1, 320).astype(np.float32) + x.speech()
        await x.until("state", (w.LISTENING, 0))
        i = 0
        for _ in range(2):
            await x.say(0.5)
            i = await x.until("state", (w.LISTENING, 0), start=await x.until("state", (w.SPEAKING, 0), start=i))
        d = watch_device[0]
        assert len(d.sock.boosts) >= 2 and all(v > 0.9 if noise else v == 0 for v in d.sock.boosts), d.sock.boosts

    watch_device, real = [], w.WatchDevice.start_conversation

    async def start(self):
        watch_device.append(self)
        await real(self)
    with pytest.MonkeyPatch.context() as m:
        m.setattr(w.WatchDevice, "start_conversation", start)
        case(tmp_path, [{"kind": "direct", "say": "One."}, {"kind": "direct", "say": "Two."}], body,
             {"conversationIdle": 6.0}, echo=0.3)


# --- the reply as text ------------------------------------------------------------


STORY = "Größere Wörter kommen später, sagt der Bär. Und dann noch mehr. "  # 4 s


def test_text_goes_out_as_it_is_spoken(tmp_path):
    async def body(x, fake, *_):
        await x.until("state", (w.LISTENING, 0))
        await x.say()
        i = await x.until("text", timeout=8)
        await x.until("state", (w.LISTENING, 0), 8, i)
        assert x.text == STORY.strip() or x.text == STORY, x.text
        texts = [(t, d) for t, k, d in x.events if k == "text"]
        start = next(t for t, k, _ in x.events if k == "play")
        end = next(t for t, k, _ in x.events if k == "quiet" and t > start)
        assert len(texts) >= 5 and texts[0][0] < start + 0.7
        n = 0
        for t, (_, _, piece) in texts:  # neither far ahead of the voice nor far behind it
            n += len(piece)
            assert abs(n / len(STORY) - (t - start) / (end - start)) < 0.3, (n / len(STORY), t - start, end - start)
        assert all(len(p[2].encode()) <= w.Caption.MOST for _, p in texts)

    case(tmp_path, [{"kind": "long", "say": STORY}], body, {"conversationIdle": 6.0})


def test_text_of_an_interrupted_reply_goes_and_the_rest_never_comes(tmp_path):
    async def body(x, fake, *_):
        await x.until("state", (w.LISTENING, 0))
        await x.say()
        await x.until("play", timeout=8)
        await asyncio.sleep(1.2)
        assert x.text and "END" not in x.text
        await x.say(0.5)
        i = await x.until("flush")
        assert x.text == ""
        await x.until("text", start=i)
        await asyncio.sleep(0.8)
        assert x.text.strip() == "It is 3 pm." and "END" not in x.ever

    case(tmp_path, [{"kind": "long", "say": STORY + "END"}, {"kind": "direct", "say": "It is 3 pm."}], body,
         {"conversationIdle": 6.0}, echo=0.1)


def test_the_next_answer_replaces_the_last_and_the_end_clears_it(tmp_path):
    async def body(x, fake, *_):
        await x.until("state", (w.LISTENING, 0))
        i = 0
        for want in ("Let me check. Sunny, 31 degrees.", "Yes."):
            await x.say()
            i = await x.until("state", (w.SPEAKING, 0), start=i)
            await wait(lambda: x.text.split() == want.split(), 6)
            i = await x.until("state", (w.LISTENING, 0), start=i, timeout=8)
            assert x.text.split() == want.split()  # stays after the last word
        await x.say()
        await x.until("state", (w.ENDED, w.GOODBYE), start=i)
        assert x.text == "" and "Tschüss!" in x.ever

    case(tmp_path, [{"kind": "tool", "task": "weather today"}, {"kind": "direct", "say": "Yes."},
                    {"kind": "direct", "say": "Tschüss!"}], body, {"conversationIdle": 6.0})


def said(text, frames=100, complete=True):
    s = w.Said(1, "r")
    s.text, s.start, s.frames, s.complete = text, 0, frames, complete
    return s


def test_words_and_characters_stay_whole():
    s = said("One two three four.")
    assert s.due(0) == 0 and s.due(100) == 19 and s.due(1e9) == 19 and s.due(float("inf")) == 19
    assert all(s.text[s.due(f) - 1] in " ." for f in range(1, 100) if s.due(f))
    assert [s.due(f) for f in range(100)] == sorted(s.due(f) for f in range(100))
    assert said("One two thr", complete=False).due(1e9) == 8  # the word is not complete yet
    thai = said("ไม่ต้องกังวลครับ พรุ่งนี้อากาศดีมากเหมาะกับการเดินเล่นริมแม่น้ำ")
    for f in range(100):
        n = thai.due(f)
        assert n == len(thai.text) or w.unicodedata.category(thai.text[n])[0] != "M"
    c = w.Caption()
    c.begin(1, "r")
    c.said[0].text, c.said[0].complete, c.said[0].start, c.said[0].frames = "ä€ก\n\x07" * 200, True, 0, 10
    out = c.pieces(1e9)
    assert out[0][0] == w.ANEW and not any(p[0] for p in out[1:]) and all(len(p) <= w.Caption.MOST + 1 for p in out)
    assert "".join(p[1:].decode() for p in out) == "ä€ก  " * 200


def grab(monkeypatch):
    """The devices the server makes."""
    got, init = [], w.WatchDevice.__init__
    monkeypatch.setattr(w.WatchDevice, "__init__", lambda self, *a, **k: (init(self, *a, **k), got.append(self))[0])
    return got


async def respond(d, text, rid, seconds=0.5):
    """A response as the real engine sends it, with ids."""
    kind = "response.output_audio"
    await d.on_upstream({"type": "response.created", "response": {"id": rid}})
    await d.on_upstream({"type": kind + "_transcript.delta", "response_id": rid, "delta": text})
    await d.on_upstream({"type": kind + ".delta", "response_id": rid,
                         "delta": base64.b64encode(td.noise(int(seconds * 24000), 3000)).decode()})
    await d.on_upstream({"type": kind + "_transcript.done", "response_id": rid, "transcript": text})
    await d.on_upstream({"type": "response.done", "response": {"id": rid}})


@pytest.mark.parametrize("gap", [0.05, 1.0])
def test_a_response_that_comes_late_is_shown_too(tmp_path, monkeypatch, gap):
    """In the same turn, or after it was over (idleGrace is 0.2 s here). Its words come while it is spoken."""
    got = grab(monkeypatch)

    async def body(x, fake, *_):
        await x.until("state", (w.LISTENING, 0))
        await x.say()
        await wait(lambda: "One" in x.ever, 6)
        await wait(lambda: got[0].open_resp == 0, 3)
        await asyncio.sleep(gap)
        await respond(got[0], STORY, "late", 4.0)
        await asyncio.sleep(2.5)
        assert x.playing and "Größere" in x.text and "mehr" not in x.text, x.text

    case(tmp_path, [{"kind": "direct", "say": "One."}], body, {"conversationIdle": 6.0})


def test_a_long_goodbye_is_shown_to_its_end(tmp_path):
    async def body(x, fake, *_):
        await x.until("state", (w.LISTENING, 0))
        await x.say()
        await x.until("state", (w.ENDED, w.GOODBYE), timeout=12)
        assert "Bear" in x.ever and x.ever.rstrip().endswith("bye!"), x.ever

    case(tmp_path, [{"kind": "direct", "say": "Bear up, bye!"}], body, {"conversationIdle": 6.0})


def test_transcripts_of_a_response():
    s = said("Hel", complete=False)
    s.whole("")
    assert s.text == "Hel"
    s = said("Hello thr", complete=False)
    s.shown = 6
    s.whole("Hello there.")
    s.text += " Second prt"
    s.whole(" Second part.")
    assert s.text == "Hello there. Second part."
    s = said("Shown words", complete=False)
    s.shown = 11
    s.whole("Other words")
    assert s.text == "Shown words"


def test_what_is_dropped_is_not_shown():
    async def run():
        x = w.WatchDevice(b.Bridge({"tokenFile": "/nonexistent", "upstream": "", "askSocket": ""}), w.WatchSocket(None, 1), "t", FAST)
        c = x.sock.caption
        c.begin(1, "a")
        x.dropping = True
        await x.on_upstream({"type": "response.output_audio_transcript.delta", "response_id": "a", "delta": "never"})
        assert c.of("a").text == ""
        c.of("a").start = 0
        c.begin(1, "b")
        c.drop(everything=False)
        assert [s.response for s in c.said] == ["b"]
        c.drop()
        assert not c.said and c.now is None

    asyncio.run(run())


def test_words_follow_the_second_stream_and_go_with_a_flush():
    async def run():
        d = w.WatchDevice(b.Bridge({"tokenFile": "/nonexistent", "upstream": "", "askSocket": ""}), w.WatchSocket(None, 1), "t", FAST)
        x, sent = d.sock, []

        async def send(kind, body=b""):
            if kind == w.TEXT:
                sent.append(body[1:].decode())
        x.send = send
        d.replying = True
        x.total = x.done = 100  # a first stream was played
        x.streams.append(w.Stream(2))
        x.streams[0].frames = [b""] * 200
        x.streams[0].started = x.streams[0].report = asyncio.get_running_loop().time()
        x.streams[0].played, x.streams[0].sent = 100, 150
        x.caption.begin(1, "a")
        s = x.caption.now = x.caption.of("a")
        s.text, s.complete = "One two three four five six seven eight.", True
        x.caption.spoken(100, 200)
        x.total += 200
        await x.say()
        assert "four" in sent[0] and "eight" not in sent[0], sent
        await x.flush()
        assert x.done == x.total == 300
        x.caption.at = 0
        d.replying = False
        await x.say()
        assert len(sent) == 1, sent
        x.caption.begin(2, "b")
        await d.on_upstream({"type": "response.output_audio_transcript.done", "response_id": "b", "transcript": "No deltas."})
        assert x.caption.of("b").text == "No deltas."

    asyncio.run(run())


def test_the_next_stream_counts_from_the_end_of_the_last():
    async def run():
        d = w.WatchDevice(b.Bridge({"tokenFile": "/nonexistent", "upstream": "", "askSocket": ""}), w.WatchSocket(None, 1), "t", FAST)
        x = d.sock

        async def send(kind, body=b""):
            pass
        x.send = send
        s = w.Stream(1)
        s.add(td.noise(4800, 3000))
        s.close()
        s.sent = s.played = len(s.frames)
        s.end_sent = True
        x.streams.append(s)
        x.total = len(s.frames)
        await x.pump()
        assert not x.streams and x.done == x.total > 0

    asyncio.run(run())


@pytest.mark.parametrize("how", ["cancelled", "silence", "goodbye"])
def test_the_words_left_at_an_end(how):
    async def run():
        d = w.WatchDevice(b.Bridge({"tokenFile": "/nonexistent", "upstream": "", "askSocket": ""}), w.WatchSocket(None, 1), "t", FAST)
        x, sent = d.sock, []

        async def send(kind, body=b""):
            sent.append((kind, body))

        async def up(ev):
            pass
        x.send, d.up_send = send, up
        for rid in ("a", "b"):
            x.caption.begin(1, rid)
            x.caption.of(rid).text = rid + " words."
        x.caption.of("a").start, x.caption.of("a").frames, x.caption.of("a").complete = 0, 100, True
        if how == "cancelled":
            await d.cancel_response()
        else:
            x.finish(w.SILENCE if how == "silence" else w.GOODBYE)
        if how == "goodbye":  # the sender's last round, long before the pace would bring the words
            x.ready = True
            x.ws, x.caption.at = types.SimpleNamespace(closed=False, close=lambda: asyncio.sleep(0)), float("inf")
            await asyncio.wait_for(x.run(), 3)
            assert [k for k, _ in sent[-2:]] == [w.TEXT, w.STATE] and sent[-2][1].endswith(b"a words.")
        else:
            assert not x.caption.said and x.caption.pieces(float("inf")) == []

    asyncio.run(run())


def test_ids_of_a_dropped_response_are_not_taken():
    c = w.Caption()
    c.begin(1, "old")
    c.drop()
    c.begin(2, None)
    assert c.of("old") is None and c.of("new") is c.said[0]


def test_ids_and_spaces():
    c = w.Caption()
    c.begin(1, None)
    assert c.of("a") is c.said[0] and c.of("b") is None and c.of(None) is c.said[0]
    c.begin(1, "b")
    for s, text in zip(c.said, ("Let me check.", " It rains.")):
        s.text, s.start, s.frames, s.complete = text, 0, 10, True
    assert b"".join(p[1:] for p in c.pieces(1e9)) == b"Let me check. It rains."


def test_audio_before_its_text_belongs_to_its_own_response():
    c = w.Caption()
    c.begin(1, "a")
    c.said[0].text, c.now, c.said[0].complete = "Let me check.", c.of("a"), True
    c.spoken(0, 50)
    c.begin(1, "b")
    c.now = c.of("b")
    c.spoken(50, 100)
    c.of("b").text, c.of("b").complete = "It rains.", True
    assert b"".join(p[1:] for p in c.pieces(50)) == b"Let me check."
    assert b"".join(p[1:] for p in c.pieces(150)) == b" It rains."


def test_reasons_cover_what_device_says():
    for why, reason in (("goodbye", w.GOODBYE), ("no speech for us for 10 s", w.SILENCE), ("conversation max", w.TIME_CAP),
                        ("3 turns without an answer", w.NO_ANSWER), ("no answer", w.NO_ANSWER), ("engine closed", w.ENGINE),
                        ("listening cap", w.TIME_CAP), ("connection lost", w.LOST), ("stopped on the watch (1)", w.STOPPED)):
        assert w.reason_of(why) == reason, why


# --- conversations --------------------------------------------------------------


def test_question_answer_follow_up_goodbye(tmp_path):
    async def body(x, fake, *_):
        await x.until("state", (w.LISTENING, 0))
        await x.say()
        i = await x.until("state", (w.SPEAKING, 0))
        i = await x.until("state", (w.LISTENING, 0), start=i)
        await x.say()
        i = await x.until("state", (w.SPEAKING, 0), start=i)
        i = await x.until("state", (w.LISTENING, 0), start=i)
        await x.say()
        await x.until("state", (w.ENDED, w.GOODBYE), start=i)
        await x.until("closed")
        assert fake.seen["sessions"] == 1 and fake.seen["ask"] == ["weather today", "and tomorrow?"], fake.seen
        assert x.states()[0] == (w.CONNECTING, 0) and (w.THINKING, 0) in x.states()
        assert sum(k == "end" for _, k, _ in x.events) >= 3
        assert x.max_queue <= 100

    case(tmp_path, [{"kind": "tool", "task": "weather today"}, {"kind": "tool", "task": "and tomorrow?"},
                    {"kind": "direct", "say": "Bye!"}], body)


def test_talking_over_the_reply_flushes_it(tmp_path):
    async def body(x, fake, *_):
        await x.until("state", (w.LISTENING, 0))
        await x.say()
        i = await x.until("state", (w.SPEAKING, 0))
        await asyncio.sleep(1.0)
        assert fake.seen["cancels"] == 0, "it interrupted itself"
        await x.say(0.4)
        await x.until("flush", start=i)
        await x.until("audio", start=len(x.events))  # the answer to the second question
        assert fake.seen["cancels"] >= 1

    case(tmp_path, [{"kind": "long", "say": "A long story about the sea."}, {"kind": "direct", "say": "It is 3 pm."}], body, echo=0.1)


def test_the_owner_is_heard_however_they_sound(tmp_path):
    """2026-12-27, the first real conversations: Dave's own next sentences were 'someone else', one was cut in
    the middle, a quiet one never started a turn."""
    async def body(x, fake, *_):
        await x.until("state", (w.LISTENING, 0))
        i = 0
        for n, (voice, level) in enumerate((("a", 115), ("b", 330), ("a", 600), ("b", 115)), 1):  # Dave: about 330
            x.voice = voice
            await x.say(1.0, level)
            i = await x.until("state", (w.SPEAKING, 0), start=i)
            assert len(fake.seen["utterances"]) == n
            i = await x.until("state", (w.LISTENING, 0), start=i)

    case(tmp_path, [{"kind": "direct", "say": f"Answer {n}."} for n in range(4)], body, {"conversationIdle": 6.0})


def test_a_sentence_is_not_cut_where_the_voice_changes(tmp_path):
    async def body(x, fake, *_):
        await x.until("state", (w.LISTENING, 0))
        await x.say(1.0, 330)
        i = await x.until("state", (w.LISTENING, 0), start=await x.until("state", (w.SPEAKING, 0)))
        before = len(fake.seen["up"])
        x.level = 330
        for voice in "abab":
            x.voice = voice
            await asyncio.sleep(0.8)
        x.level = 0
        await x.until("state", (w.SPEAKING, 0), start=i)
        sent = b"".join(base64.b64decode(e["audio"]) for e in fake.seen["up"][before:] if "audio" in e)
        heard = sum(td.rms(sent[k:k + 640]) > 0.01 for k in range(0, len(sent), 640)) * 0.02
        assert heard >= 3.1, f"{heard:.2f} s of 3.2 s reached Sophon"

    case(tmp_path, [{"kind": "direct", "say": "Yes?"}, {"kind": "direct", "say": "Done."}], body, {"conversationIdle": 6.0})


def test_heard_in_the_silent_rest_of_a_reply(tmp_path):
    """21:41: "The TV is on." came with 19 s of silence; "play some ..." was said into it."""
    s = w.Stream(1)
    s.add(np.concatenate([tone(0.5, rate=24000), np.zeros(19 * 24000)]).astype("<i2").tobytes())
    s.close()
    assert len(s.frames) <= 25 + w.QUIET_FRAMES + 2

    async def heard(audible):
        out = await w.Everyone(echo=lambda: audible).process([(tone(0.02, 330), True, None)], playing=True)
        return np.abs(out[0][0]).max()
    assert asyncio.run(heard(False)) > 3 * 330 >= asyncio.run(heard(True))


def test_an_unreported_question_is_waited_for_and_its_answer_played(tmp_path):
    """21:42:26: Sophon had not reported his speech; its Thai answer to an English request was dropped and the
    conversation ended for silence, 17 s after he spoke."""
    async def t():
        class Ws:
            closed, sent = False, []

            async def send_bytes(self, m):
                self.sent.append(m)

        class Up:
            closed, sent = False, []

            async def send_json(self, ev):
                self.sent.append(ev)

        async def slow(*_):
            await asyncio.sleep(1.2)
            return "(Say this to the user in English.) On it."
        bridge = b.Bridge({"tokenFile": "/nonexistent", "upstream": "", "askSocket": ""})
        bridge.tool_output = slow
        sock = w.WatchSocket(Ws(), 1)
        x = w.WatchDevice(bridge, sock, "t", {**FAST, "conversationIdle": 0.5, "tuningFile": "/nonexistent"})
        x.up, x.conv_open, x.conv_script = Up(), True, "latin"
        x.arm_quiet()
        await x.on_upstream({"type": "response.function_call_arguments.done", "call_id": "c", "name": "ask_hermes",
                             "arguments": '{"task": "use Netflix"}'})
        await asyncio.sleep(1.5)
        assert x.conv_open and [e["type"] for e in x.up.sent] == ["session.update", "conversation.item.create"]
        assert "speaking English" in x.up.sent[0]["session"]["instructions"]
        await x.on_upstream({"type": "response.created"})
        await x.on_upstream({"type": "response.output_audio_transcript.delta", "delta": "กำลังเปิด Netflix และปิดเสียงทีวีให้ครับ"})
        await x.on_upstream({"type": "response.output_audio.delta", "delta": base64.b64encode(td.noise(4800, 3000)).decode()})
        await x.on_upstream({"type": "response.done"})
        assert sock.streams and x.conv_open, "the answer was dropped"
        x.tasks["d"] = '{"task": "aircon to 27"}'
        await x.up_send({"type": "conversation.item.create",
                         "item": {"type": "function_call_output", "call_id": "d", "output": td.d.STALE_RESULT}})
        told = x.up.sent[-2]["session"]["instructions"]
        assert "aircon to 27" in told and "carried out" not in told and "asks for it again, pass it on" in told
        await x.end_conversation("stopped")
    asyncio.run(t())


def test_loudness():
    for level in (0.004, 0.02, 0.1, 0.4):
        l, rng = w.Loudness(), np.random.default_rng(2)
        out = [l(rng.normal(0, level * 32768, 320).clip(-32768, 32767).astype(np.float32), True) for _ in range(150)]
        rms = [float(np.sqrt((f * f).mean())) / 32768 for f in out]
        assert min(rms) > 0.0125 and max(np.abs(f).max() for f in out) <= 32768
        assert rms[-1] > min(0.03, 7 * level)
    room = rng.normal(0, 60, 320).astype(np.float32)
    assert l(room, False) is room


async def television(x, level, seconds):
    end = x.loop.time() + seconds
    while x.loop.time() < end and not x.over:
        await x.say(0.6, level)
        await asyncio.sleep(0.5)


def test_a_television_does_not_hold_the_conversation_open(tmp_path, monkeypatch):
    """Every voice goes on, so it used to restart the silence clock for ever."""
    for name, value in (("UNANSWERED_S", 3.0), ("LAST_WORD_S", 2.0), ("ANSWER_S", 1.5)):
        monkeypatch.setattr(w, name, value)

    async def body(x, fake, *_):
        await x.until("state", (w.LISTENING, 0))
        await x.say(1.0, 330)
        await x.until("state", (w.LISTENING, 0), start=await x.until("state", (w.SPEAKING, 0)))
        began = x.loop.time()
        await television(x, 330, 20)
        assert x.over and 3.5 < x.loop.time() - began < 12, x.loop.time() - began
        assert x.states()[-1] == (w.ENDED, w.SILENCE)

    case(tmp_path, [{"kind": "direct", "say": "It is 3 pm."}], body, {"conversationIdle": 1.0, "answerWait": 15.0})


def test_a_question_after_a_lot_of_other_talk_is_answered(tmp_path, monkeypatch):
    """Said over the limit, and Sophon takes its time."""
    monkeypatch.setattr(w, "UNANSWERED_S", 2.0)

    async def body(x, fake, *_):
        await x.until("state", (w.LISTENING, 0))
        await television(x, 330, 3.3)
        n = len(fake.seen["utterances"])
        fake.script[:] = [{"kind": "tool", "task": "slow story"}]
        await x.say(1.5, 330)
        await x.until("state", (w.SPEAKING, 0), timeout=8)
        await wait(lambda: fake.seen["ask"], 5)
        await x.until("state", (w.LISTENING, 0), timeout=8)
        await asyncio.sleep(2.5)  # the answer plays, the limit starts anew
        assert not x.over and len(fake.seen["utterances"]) == n + 1

    case(tmp_path, [], body, {"conversationIdle": 6.0, "answerWait": 15.0})


def test_when_unanswered_talk_ends_it(monkeypatch):
    """The rule itself, with a clock of its own: (seconds since served, since speech) -> ended."""
    now = [1000.0]
    monkeypatch.setattr(w.time, "monotonic", lambda: now[0])

    async def ended(served, spoke, **state):
        x = w.WatchDevice.__new__(w.WatchDevice)
        x.conv_open, x.conv_idle, x.timers, over = True, 10.0, {}, []
        x.open_calls, x.awaiting_answer, x.play_end, x.in_speech, x.open_resp = 0, False, 0.0, False, 0
        x.served_at, x.spoke_at = now[0] - served, now[0] - spoke
        vars(x).update(state)
        x.timer = lambda *_: None

        async def end(why):
            over.append(why)
        x.end_conversation = end
        await x.unanswered()
        return bool(over)

    async def t():
        assert not await ended(39, 20)
        assert await ended(41, 20)
        assert not await ended(41, 0.0)  # just said: Sophon takes seconds to answer
        assert not await ended(47, 7)
        assert await ended(49, 9)
        assert not await ended(60, 0, in_speech=True)
        assert await ended(71, 0, in_speech=True)  # a television without a pause
        assert not await ended(500, 100, open_calls=1)  # the assistant is at work
        assert not await ended(500, 100, play_end=now[0] + 5)
    asyncio.run(t())


def test_ends_on_silence_and_on_the_watchs_stop(tmp_path):
    async def silence(x, fake, *_):
        await x.until("state", (w.ENDED, w.SILENCE), timeout=5)
        await x.until("closed")

    async def stop(x, fake, *_):
        await x.until("state", (w.LISTENING, 0))
        await x.send(w.STOP, b"\1")
        await x.until("state", (w.ENDED, w.STOPPED), timeout=1)
        await wait(lambda: fake.seen["open"] == 0)  # Sophon's session is closed

    case(tmp_path, [], silence)
    case(tmp_path, [], stop)


def test_a_lost_link_ends_the_conversation(tmp_path, monkeypatch):
    monkeypatch.setattr(w, "LOST_S", 0.5)

    async def body(x, fake, *_):
        await x.until("state", (w.LISTENING, 0))
        x.silent = True
        await x.until("state", (w.ENDED, w.LOST), timeout=2)

    async def gone(x, fake, *_):
        await x.until("state", (w.LISTENING, 0))
        await x.close()
        await wait(lambda: fake.seen["open"] == 0)  # Sophon's session is closed

    case(tmp_path, [], body, {"conversationIdle": 5.0})
    case(tmp_path, [], gone, {"conversationIdle": 5.0})


def test_unreachable_engine_bad_version_garbage(tmp_path):
    async def body(x, fake, client, watches):
        await x.until("state", (w.ENDED, w.ENGINE))

    case(tmp_path, [], body, {"upstream": "ws://127.0.0.1:1/v1/realtime"})

    async def others(x, fake, client, watches):
        y = Watch(await watches.ws_connect("/v1/watch", headers={"X-Device": KEY}))
        await y.start(version=2)
        await y.until("state", (w.ENDED, w.VERSION))
        await y.close()
        for bad in (b"", b"\2\7", bytes([w.AUDIO, 7, 0, 0, 9, 50, 1]), bytes([w.PLAYED, 7, 1])):
            z = await watches.ws_connect("/v1/watch", headers={"X-Device": "cd" * 32})
            await z.send_bytes(bytes([w.START, 7, 1, 3]))
            await z.send_bytes(bad)
            await z.close()
        for headers in ({}, {"X-Device": "../x"}):
            assert (await watches.get("/v1/watch", headers=headers)).status == 400
        await x.until("state", (w.LISTENING, 0))  # the first one is untouched

    case(tmp_path, [], others)


def test_a_flood_a_deaf_peer_and_a_restart_end_the_conversation(tmp_path, monkeypatch):
    monkeypatch.setattr(w, "SEND_S", 0.3)

    async def flood(x, fake, client, watches):
        await x.until("state", (w.LISTENING, 0))
        before = len(fake.seen["up"])
        with contextlib.suppress(ConnectionError):
            for k in range(400):
                await x.send(w.AUDIO, struct.pack("<HB", (x.seq + 8 * k) & 0xFFFF, 8) + (bytes([25]) + bytes(25)) * 8)
        await wait(lambda: fake.seen["open"] == 0)
        got = sum(len(base64.b64decode(e["audio"])) for e in fake.seen["up"][before:] if "audio" in e) / 32000
        assert got < w.EARLY_S + 4, f"{got:.0f} s of audio reached Sophon"

    async def slow_dial(x, fake, client, watches):
        await x.until("state", (w.LISTENING, 0))
        for k in range(250):  # 10 s of speech that waited on the phone
            await x.send(w.AUDIO, struct.pack("<HB", (x.seq + 2 * k) & 0xFFFF, 2) + (bytes([25]) + bytes(25)) * 2)
        x.seq += 500
        await asyncio.sleep(1)
        assert fake.seen["open"] == 1 and x.states()[-1][0] != w.ENDED, x.states()

    async def restart(x, fake, client, watches):
        await x.until("state", (w.LISTENING, 0))
        closing = asyncio.ensure_future(watches.server.app.shutdown())
        await x.until("state", (w.ENDED, w.ENGINE), timeout=1)
        await closing

    async def deaf():
        class Ws:
            closed = False

            async def send_bytes(self, m):
                await asyncio.sleep(60)
        cut = []
        sock = w.WatchSocket(Ws(), 1)
        sock.transport = type("T", (), {"abort": lambda self: cut.append(1)})()
        await asyncio.wait_for(sock.send(w.STATE, b"\2\0"), 2)
        assert cut

    case(tmp_path, [], flood, {"conversationIdle": 6.0})
    case(tmp_path, [], slow_dial, {"conversationIdle": 6.0})
    case(tmp_path, [], restart, {"conversationIdle": 6.0})
    asyncio.run(deaf())


def test_a_second_start_replaces_the_first(tmp_path):
    async def body(x, fake, client, watches):
        await x.until("state", (w.LISTENING, 0))
        y = await connect(watches, session=8)
        await x.until("state", (w.ENDED, w.STOPPED))
        await y.until("state", (w.LISTENING, 0))
        await y.close()

    case(tmp_path, [], body)


def test_half_duplex_asks_for_a_closed_microphone(tmp_path):
    async def body(x, fake, *_):
        await x.until("state", (w.LISTENING, 0))
        await x.say()
        await x.until("state", (w.SPEAKING, w.MIC_PAUSED))

    case(tmp_path, [{"kind": "tool", "task": "weather today"}], body, {"echoMode": 0})


def test_voice_pe_and_watch_at_the_same_time(tmp_path):
    async def body(x, fake, client, watches):
        await x.until("state", (w.LISTENING, 0))
        dev = await td.connect(client)
        await dev.wake()
        await asyncio.sleep(0.4)
        assert fake.seen["open"] == 2
        await dev.say()
        await dev.until(lambda e: e[1] == "pcm")
        assert not any(k == "audio" for _, k, _ in x.events), "the watch got the Voice PE's reply"
        await x.say()
        await x.until("audio")
        await wait(lambda: len(fake.seen["ask"]) == 2)
        assert len(set(fake.seen["conversation"])) == 2, "the two share the agent's context"
        await dev.close()

    case(tmp_path, [{"kind": "tool", "task": "weather today"}, {"kind": "tool", "task": "and tomorrow?"}], body,
         {"conversationIdle": 6.0})


# --- echo ----------------------------------------------------------------------


@pytest.mark.parametrize("gain", [0.03, 0.3, 1.0, 1.5])
def test_echo_is_removed_wherever_it_plays(gain):
    """A reply that starts late and stalls once: Sophon must hear neither, but the user over it."""
    rng = np.random.default_rng(3)
    burst = np.repeat(rng.uniform(0.1, 1, 80), 1600)[: 6 * 16000]
    reply = (rng.normal(0, 3000, 6 * 16000) * burst).astype(np.float32)
    frames = list(reply.reshape(-1, 320))
    e = w.WatchEcho(w.OPTS["echoLate"])
    e.sup.user_floor = 0.02
    out, played, stall = [], 0, range(150, 190)
    for n in range(400):
        x = rng.normal(0, 10, 320).astype(np.float32)
        playing = 37 <= n and n not in stall and played < len(frames)
        if (n % 10 == 0 or n in (37, 150, 190)) and n >= 37:
            e.lay(n, frames[played:] if playing else [])
        if playing:
            x += gain * frames[played]
            played += 1
        user = 300 <= n < 330
        if user:
            x += rng.normal(0, 3000 * max(1, 2 * gain), 320)
        out.append(np.frombuffer(e.process(np.clip(x, -32768, 32767).astype("<i2").tobytes(), 0.0), "<i2").astype(np.float32))
    level = [float(np.sqrt((f * f).mean())) / 32768 for f in out]
    assert max(level[:300]) < 0.0101, f"Sophon hears itself: {max(level[:300])} at {int(np.argmax(level[:300]))}"
    assert np.median(level[304:330]) > 0.05, "the user over the reply does not get through"
