"""The voice conversation in the end-to-end test. Two halves:

run(), in run.py's process, drives phone and scenarios. The rest runs under VOICE_PYTHON (numpy, aiohttp,
pysilero-vad, sherpa-onnx) and holds the real listener (VOICE_SOPHON=../../voice-sophon) with a fake Sophon,
and a proxy in the console line between the app and the emulated watch: a simulated watch speaks the voice
endpoint there, next to the firmware's own traffic. So the app, nginx and the daemon are the real ones and the
firmware needs no voice support. Bluetooth is not covered. One command per line on stdin, one JSON line back.
"""

import asyncio
import base64
import json
import logging
import os
import struct
import subprocess
import sys
import time
import zlib
from pathlib import Path

ENDPOINT = 0xDA1E
START, END = b"\x1b_", b"\x1b\\"


def words(e):
    """What the app's live text notification shows, None without one."""
    text = e.shell("dumpsys notification --noredact")
    for x in text.split("NotificationRecord(")[1:]:
        if "channel=voice-text" in x and "android.bigText=" in x:
            return x.split("android.bigText=", 1)[1].splitlines()[0]
    return None


def run(e, until, sdk, emu_port, watch_port, commands):
    proxy_port = watch_port + 2
    p = subprocess.Popen([os.environ["VOICE_PYTHON"], __file__, str(e.dir / "voice.sock"), str(watch_port + 1), str(proxy_port)],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=open(e.dir / "voice.log", "ab"), text=True, env=e.env)
    e.children.append(("voice", p))

    def begin(*what):
        p.stdin.write(json.dumps(what) + "\n")
        p.stdin.flush()

    def result():
        line = p.stdout.readline()
        r = json.loads(line) if line else {"error": "the voice process died, see voice.log"}
        assert "error" not in r, r
        return r

    def ask(*what):
        begin(*what)
        return result()

    assert result() == {"ready": True}
    before = max(w["lastConnected"] for w in e.ctl("status")["watches"])
    e.adb("reverse", "--remove-all")
    e.adb("reverse", f"tcp:{watch_port + 1}", f"tcp:{proxy_port}")
    e.ctl("disconnect")
    e.ctl("connect")
    until("watch back through the proxy", 120, lambda: (s := e.connected()) and s["watches"][0]["lastConnected"] > before)

    out = {}
    out["foreground"] = ask("talk")
    # Everything else on the same connection goes on meanwhile.
    begin("long")
    out["commands"] = commands("voice")
    e.ctl("notify", "During", "a conversation")
    out["with commands"] = result()

    e.shell("dumpsys battery unplug; input keyevent KEYCODE_SLEEP")
    e.shell("dumpsys deviceidle enable; dumpsys deviceidle force-idle deep")
    assert e.shell("dumpsys deviceidle get deep") == "IDLE"
    out["doze"] = ask("talk")
    assert e.shell("dumpsys deviceidle get deep") == "IDLE", "the phone left doze"
    e.shell("dumpsys deviceidle unforce; dumpsys battery reset; input keyevent KEYCODE_WAKEUP")
    assert "pebble-link:voice" not in e.shell("dumpsys power | grep -A40 'Wake Locks: size'"), "the wake lock is still held"

    # The network goes in the middle of a conversation: both ends notice.
    begin("lose")
    assert result() == {"listening": True}
    e.shell("svc wifi disable; svc data disable")
    out["network lost"] = result()
    assert out["network lost"]["ended"] in (5, 8, 11), out
    out["offline"] = ask("refused")
    assert out["offline"]["ended"] == 11, out
    e.shell("svc wifi enable; svc data enable")
    until("link back", 300, lambda: e.ctl("devices")["connected"] and e.connected())
    out["after the loss"] = ask("talk")

    out["stopped"] = ask("stop")
    assert out["stopped"]["ended"] == 10, out
    # No assistant: said at once
    ask("listener", "off")
    out["no assistant"] = ask("refused")
    assert out["no assistant"]["ended"] == 5, out
    ask("listener", "on")
    text = e.shell("logcat -d")
    assert "218, 30" not in text and "-38, 30" not in text, "speech in logcat"  # Kotlin prints bytes signed
    return json.dumps(out)


def run_firmware(e, until, watch_port):
    """The same with firmware that has services/talk: taps, microphone and speaker of the emulated watch
    (TALK = the emulator's talk.py), nothing simulated but the assistant."""
    import importlib.util
    os.environ.update(PEBBLE_EMU_STATE=e.env["PEBBLE_EMU_STATE"], PEBBLE_EMU_PORT_BASE=str(watch_port))
    spec = importlib.util.spec_from_file_location("talk", os.environ["TALK"])
    talk = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(talk)
    wavs = Path(os.environ["VOICE_WAVS"])

    p = subprocess.Popen([os.environ["VOICE_PYTHON"], __file__, str(e.dir / "voice.sock"), str(watch_port + 1), str(watch_port + 2)],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=open(e.dir / "voice.log", "ab"), text=True, env=e.env)
    e.children.append(("voice", p))
    assert json.loads(p.stdout.readline()) == {"ready": True}
    log = e.dir / "voice.log"

    def ask(*what):
        p.stdin.write(json.dumps(what) + "\n")
        p.stdin.flush()
        r = json.loads(p.stdout.readline())
        assert "error" not in r, r
        return r

    def lines(text):
        return log.read_text(errors="replace").count(text)

    def conversation(name, script, turns, end, ended):
        opened, over = lines("watch: "), lines("conversation over")
        ask("script", script)
        begun = lines(" start: flags")
        time.sleep(0.8)  # the watch takes a double tap only after 0.6 s without a touch
        talk.Qmp().tap()
        until(f"{name}: a conversation", 10, lambda: lines(" start: flags") > begun)
        until(f"{name}: open", 10, lambda: ask("seen")["open"] == 1)
        for k in range(turns):
            done, played = lines(" done: "), lines("(played out)")
            e.watch("screenshot", str(e.dir / f"talk-{name}-listening.png"))
            talk.mic(talk.read_wav(str(wavs / "en1.wav")) + bytes(32000))
            until(f"{name}: answered", 20, lambda: lines(" done: ") > done)
            if not (end is None and k == turns - 1):
                until(f"{name}: the words on the phone", 10, lambda: "31 degrees" in (words(e) or ""))
            e.watch("screenshot", str(e.dir / f"talk-{name}-speaking.png"))
            if k < turns - 1 or end:
                until(f"{name}: played", 20, lambda: lines("(played out)") > played)
        if end:
            end(talk)
        until(f"{name}: over", 30, lambda: lines("conversation over") > over)
        until(f"{name}: closed", 10, lambda: ask("seen")["open"] == 0)
        text = log.read_text(errors="replace")
        assert f"conversation over ({ended}" in text[text.rindex("conversation over"):], text[-1500:]
        until(f"{name}: the words are gone from the phone", 5, lambda: words(e) is None)
        e.watch("screenshot", str(e.dir / f"talk-{name}-after.png"))
        until(f"{name}: summary", 5, lambda: lines("watch: ") > opened)
        return [x for x in log.read_text(errors="replace").splitlines() if "watch: " in x][-1].split("watch: ")[1]

    weather, bye = {"kind": "tool", "task": "weather today"}, {"kind": "direct", "say": "Bye!"}
    out = {"goodbye": conversation("goodbye", [weather, weather, bye], 3, None, "goodbye")}
    out["double tap"] = conversation("tap", [weather], 1, lambda t: t.Qmp().tap(), "stopped on the watch")
    out["silence"] = conversation("silence", [weather], 1, lambda t: None, "no speech")
    asked = ask("seen")["ask"]
    assert asked >= 4, asked
    assert "31 degrees" not in e.shell("logcat -d"), "words in logcat"
    return json.dumps(out)


# --- under VOICE_PYTHON


def frame(channel: int, seq: int, payload: bytes) -> bytes:
    body = bytes([seq]) + payload
    return START + bytes([channel]) + base64.b64encode(body + struct.pack("<I", zlib.crc32(bytes([channel]) + body))) + END


class Parser:
    """Console bytes -> ("text", bytes) | ("frame", channel, seq, payload)"""

    def __init__(self):
        self.buf = b""

    def feed(self, data):
        self.buf += data
        while True:
            i = self.buf.find(START)
            if i < 0:
                keep = 1 if self.buf.endswith(b"\x1b") else 0
                text, self.buf = self.buf[: len(self.buf) - keep], self.buf[len(self.buf) - keep:]
                if text:
                    yield ("text", text)
                return
            if i:
                yield ("text", self.buf[:i])
                self.buf = self.buf[i:]
            j = self.buf.find(END, 2)
            if j < 0:
                return
            whole, self.buf = self.buf[: j + 2], self.buf[j + 2:]
            try:
                raw = base64.b64decode(whole[3:-2], validate=True)
                yield ("frame", whole[2], raw[0], raw[1:-4]) if len(raw) >= 5 else ("text", whole)
            except ValueError:
                yield ("text", whole)


class Messages:
    """Pebble Protocol messages in a stream of pieces; whole = at a boundary."""

    def __init__(self):
        self.buf = b""

    def add(self, piece):
        self.buf += piece
        while len(self.buf) >= 4 and len(self.buf) >= 4 + struct.unpack(">H", self.buf[:2])[0]:
            n = 4 + struct.unpack(">H", self.buf[:2])[0]
            m, self.buf = self.buf[:n], self.buf[n:]
            yield struct.unpack(">H", m[2:4])[0], m[4:]

    @property
    def whole(self):
        return not self.buf


class Proxy:
    """Passes the console through; the voice endpoint goes to and comes from self.watch."""

    def __init__(self, port):
        self.port = port
        self.watch = None
        self.phone = None
        self.waiting = []
        self.up = Messages()

    async def inject(self, message):
        self.waiting.append(struct.pack(">HH", len(message), ENDPOINT) + message)
        self.pour()

    def pour(self):
        # Only between two messages of the firmware. Sequence number 0: no acknowledgment.
        while self.waiting and self.phone is not None and self.up.whole:
            m = self.waiting.pop(0)
            for i in range(0, len(m), 500):
                self.phone.write(frame(ord("P"), 0, b"\1" + m[i:i + 500]))

    async def connection(self, reader, writer):
        there_r, there_w = await asyncio.open_connection("127.0.0.1", self.port)
        self.phone, self.up, down, acks, seq, ours = writer, Messages(), Messages(), {}, 0, False

        async def from_phone():
            nonlocal seq, ours
            parser = Parser()
            while data := await reader.read(65536):
                for x in parser.feed(data):
                    if x[0] == "text":
                        there_w.write(x[1])
                        continue
                    _, channel, n, payload = x
                    if channel == ord("P") and payload[:1] == b"\1" and n:
                        if down.whole:
                            ours = struct.unpack(">H", payload[3:5])[0] == ENDPOINT
                        got = list(down.add(payload[1:]))
                        if ours:
                            writer.write(frame(ord("A"), 0, bytes([n])))
                            for _, m in got:
                                if self.watch is not None and m[1] == self.watch.session:
                                    self.watch.got(m)
                            continue
                        # Renumbered: the firmware must not take a gap for a repetition.
                        seq = seq % 255 + 1
                        acks[seq] = n
                        n = seq
                    there_w.write(frame(channel, n, payload))
                await there_w.drain()

        async def from_watch():
            parser = Parser()
            while data := await there_r.read(65536):
                for x in parser.feed(data):
                    if x[0] == "text":
                        writer.write(x[1])
                        continue
                    _, channel, n, payload = x
                    if channel == ord("A") and payload:
                        payload = bytes([acks.pop(payload[0], payload[0])])
                    if channel == ord("P") and payload[:1] == b"\1":
                        list(self.up.add(payload[1:]))
                    writer.write(frame(channel, n, payload))
                self.pour()
                await writer.drain()

        tasks = [asyncio.create_task(from_phone()), asyncio.create_task(from_watch())]
        await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        for t in tasks:
            t.cancel()
        writer.close()
        there_w.close()
        if self.phone is writer:
            self.phone = None


async def serve(sock, port, proxy_port):
    sys.path.insert(0, os.environ["VOICE_SOPHON"])
    from aiohttp import web

    import bridge
    import test_device as td  # its fake Sophon, and stand-ins for the voice models
    import watch as w
    import watch_bench as wb

    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s")
    fake = td.FakeSophon([])
    asked = []

    async def fake_ask(req):
        asked.append((await req.json())["text"])
        await asyncio.sleep(1)  # so that the lead-in and the answer are two streams
        return web.json_response({"reply": "Sunny, 31 degrees."})

    async def site(app, path):
        Path(path).unlink(missing_ok=True)
        runner = web.AppRunner(app)
        await runner.setup()
        await web.UnixSite(runner, path).start()
        return runner

    engine, ask_app = web.Application(), web.Application()
    engine.router.add_get("/v1/realtime", fake.handler)
    ask_app.router.add_post("/v1/ask", fake_ask)
    await site(engine, sock + ".sophon")
    await site(ask_app, sock + ".ask")
    cfg = {"upstream": "ws://sophon/v1/realtime", "upstreamSocket": sock + ".sophon", "askSocket": sock + ".ask", "tokenFile": "/nonexistent",
           **{k: v for k, v in td.FAST.items() if k in ("idleGrace", "tuningFile")}, "conversationIdle": 6.0}

    async def listener():
        return await site(w.app(bridge.Bridge(cfg), cfg), sock)

    running = await listener()
    proxy = Proxy(port)
    await asyncio.start_server(proxy.connection, "127.0.0.1", proxy_port)
    session = 0
    loop = asyncio.get_running_loop()

    def new(script=()):
        nonlocal session
        session = session % 255 + 1
        fake.script[:] = script
        x = wb.SimWatch(proxy.inject, session=session, echo=0.1)
        x.level = 0
        x.mic = lambda: wb.np.frombuffer(td.noise(320, x.level), "<i2")
        proxy.watch = x
        x.task = asyncio.create_task(x.run())
        return x

    async def say(x, seconds=0.4):
        x.level = td.SPEECH / w.GAIN
        await asyncio.sleep(seconds)
        x.level = 0
        return loop.time() - x.t0

    async def over(x, timeout=20):
        i = await x.until("state", None, timeout, next((k for k, ev in enumerate(x.events) if ev[1] == "state" and ev[2][0] == w.ENDED), len(x.events) - 1))
        while x.events[i][2][0] != w.ENDED:
            i = await x.until("state", None, timeout, i + 1)
        x.over = True
        x.task.cancel()
        return {"ended": x.events[i][2][1], "at": round(x.events[i][0], 2)}

    async def talk(turns):
        x = new([{"kind": "tool", "task": "weather today"}] * turns + [{"kind": "direct", "say": "Bye!"}])
        begin = loop.time()
        await x.start()
        i = await x.until("state", (w.LISTENING, 0), 15)
        out = {"listening after": round(loop.time() - begin, 2), "first audio": []}
        for _ in range(turns):
            await asyncio.sleep(0.2)
            end = await say(x)
            j = await x.until("play", None, 10, i)
            out["first audio"].append(round(x.events[j][0] - end, 2))
            # the lead-in, then the answer
            await x.until("quiet", None, 10, await x.until("play", None, 10, await x.until("quiet", None, 10, j)))
            i = await x.until("state", (w.LISTENING, 0), 10, len(x.events) - 3)
        await say(x)
        await x.until("state", (w.ENDED, w.GOODBYE), 15, i)
        await asyncio.sleep(0.7)
        out.update(await over(x))
        out.update({"ran dry": x.dry, "most queued": x.max_queue, "microphone frames": x.seq - 65500})
        assert x.queue == [] and x.max_queue <= 100, out
        return out

    async def do(what, arg=None):
        nonlocal running
        if what in ("talk", "long"):
            return await talk(2 if what == "talk" else 8)
        if what == "listener":
            if arg == "off":
                await running.cleanup()
            else:
                running = await listener()
            return {}
        if what == "script":
            fake.script[:] = arg
            return {}
        if what == "seen":
            return {"open": fake.seen["open"], "ask": len(asked)}
        x = new()
        await x.start()
        if what == "refused":
            return await over(x)
        await x.until("state", (w.LISTENING, 0), 15)
        if what == "lose":
            print(json.dumps({"listening": True}), flush=True)
            out = await over(x, 25)
            for _ in range(300):
                if not fake.seen["open"]:
                    break
                await asyncio.sleep(0.1)
            assert fake.seen["open"] == 0, "the server's side is still open"
            return out
        await x.send(w.STOP, b"\1")
        return await over(x)

    print(json.dumps({"ready": True}), flush=True)
    while line := await loop.run_in_executor(None, sys.stdin.readline):
        try:
            out = await do(*json.loads(line))
        except Exception as err:  # noqa: BLE001
            import traceback
            traceback.print_exc()
            out = {"error": repr(err)[:1500]}
        print(json.dumps(out), flush=True)


if __name__ == "__main__":
    asyncio.run(serve(sys.argv[1], int(sys.argv[2]), int(sys.argv[3])))
