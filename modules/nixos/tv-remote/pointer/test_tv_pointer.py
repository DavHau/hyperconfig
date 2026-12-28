"""The bridge against ./fake_adbd.py, which speaks adb: python3 test_tv_pointer.py. No TV needed."""

import asyncio
import contextlib
import os
import tempfile
import unittest

from aiohttp import ClientSession, UnixConnector, WSMsgType, WSServerHandshakeError, web

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa

import tv_pointer as t
from fake_adbd import FakeAdbd

TOKEN = b"0" * 64


def msg(kind, *values, session=7):
    return t.FORMATS[kind].pack(kind, session, *values)


KEY = rsa.generate_private_key(public_exponent=65537, key_size=2048)


class Lines(unittest.TestCase):
    def setUp(self):
        self.now = 100.0
        self.late = t.Lateness(lambda: self.now)

    def test_every_message_has_its_line(self):
        for m, want in [
            (msg(t.MOVE, 5, 10, 20), "p 10 20"),
            (msg(t.MOVE, 5, 0xFFFF, 0xFFFF), "h"),
            (msg(t.MOVE, 5, 0x8000 + 1919, 20), "a 1919 20"),
            (msg(t.KEY, 5, 4, 10), "k 4 again"),
            (msg(t.CLICK, 5, 3, 1919, 1079, 120), "c 3 1919 1079 120"),
            (msg(t.SCROLL, 5, 1, 2, -30, 30), "s 1 2 -30 30"),
            (msg(t.KEY, 5, 4, 1), "k 4 back"),
            (msg(t.ALIVE, 5), "t 0"),
            (msg(t.STOP), None),
        ]:
            self.assertEqual(t.line(m, self.late), want)

    def test_everything_else_is_refused(self):
        bad = [b"", b"\x00", b"\x09\x07", msg(t.MOVE, 5, 1920, 0), msg(t.MOVE, 5, 0xFFFF, 3), msg(t.CLICK, 5, 1, 0, 1080, 0)]
        bad += [msg(t.CLICK, 5, 1, 0, 0, 1001), msg(t.SCROLL, 5, 0, 0, 31, 0), msg(t.MOVE, 5, 0x8000 + 1920, 0), msg(t.KEY, 5, 1, 11), msg(t.KEY, 5, 1, 0), msg(t.MOVE, 5, 1, 1) + b"x"]
        for m in bad:
            with self.subTest(m), self.assertRaises(ValueError):
                t.line(m, self.late)

    def test_setting_the_watch_clock_blocks_nothing(self):
        for step in (-3_600_000, -2000, -600, -520, -300, 300, 3_600_000):
            with self.subTest(step=step):
                late, at = t.Lateness(lambda: self.now), 10_000_000
                for i in range(100):
                    self.now += 0.04
                    at += 40 + (step if i == 50 else 0)
                    self.assertEqual(t.line(msg(t.MOVE, at, 1, 1), late), "p 1 1", i)

    def test_late_ones_are_dropped_but_hiding_is_not(self):
        self.assertEqual(t.line(msg(t.MOVE, 1000, 1, 1), self.late), "p 1 1")
        self.now += 0.7  # 600 ms after it was sent
        self.assertIsNone(t.line(msg(t.MOVE, 1100, 1, 1), self.late))
        self.assertEqual(t.line(msg(t.CLICK, 1100, 9, 1, 1, 0), self.late), (9, "late"))
        self.assertEqual(t.line(msg(t.KEY, 1100, 9, 1), self.late), (9, "late"))
        self.assertEqual(t.line(msg(t.MOVE, 1100, 0xFFFF, 0xFFFF), self.late), "h")
        self.now += 0.3
        self.assertEqual(t.line(msg(t.MOVE, 1990, 2, 2), self.late), "p 2 2")

    def test_clock_of_the_watch_may_wrap(self):
        self.assertEqual(t.line(msg(t.MOVE, 0xFFFFFFF0, 1, 1), self.late), "p 1 1")
        self.now += 0.04
        self.assertEqual(t.line(msg(t.MOVE, 24, 2, 2), self.late), "p 2 2")
        self.now += 0.8
        self.assertIsNone(t.line(msg(t.MOVE, 64, 2, 2), self.late))


class Sessions(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.log = os.path.join(self.dir.name, "tv")
        key = os.path.join(self.dir.name, "key")
        with open(key, "wb") as f:
            f.write(KEY.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
        dex = os.path.join(self.dir.name, "dex")
        with open(dex, "wb") as f:
            f.write(b"x" * 21000)
        self.tv = await FakeAdbd(self.log).start()
        self.screen = await asyncio.start_server(lambda r, w: w.close(), "127.0.0.1", 0)
        port = self.screen.sockets[0].getsockname()[1]
        self.cfg = {"host": "127.0.0.1", "port": self.tv.port, "screenPort": port, "key": key, "dex": dex}
        app = web.Application()
        app.add_routes([web.get("/v1/pointer", t.Bridge(t.Tv(self.cfg), TOKEN).session)])
        self.runner = web.AppRunner(app, shutdown_timeout=1)
        await self.runner.setup()
        path = os.path.join(self.dir.name, "s")
        await web.UnixSite(self.runner, path).start()
        self.http = ClientSession(connector=UnixConnector(path))
        self.sockets = []

    async def asyncTearDown(self):
        for ws in self.sockets:
            await ws.close()
        await self.http.close()
        await self.runner.cleanup()
        self.screen.close()
        await self.tv.stop()
        self.dir.cleanup()

    async def dial(self, hello=b"\x01\x07\x01"):
        ws = await self.http.ws_connect("http://x/v1/pointer", headers={"Authorization": "Bearer " + TOKEN.decode()})
        self.sockets.append(ws)
        await ws.send_bytes(hello)
        return ws

    async def read(self, ws, n):
        return [(await asyncio.wait_for(ws.receive(), 5)).data for _ in range(n)]

    async def closed(self, ws):
        """The very next thing is the end, and at once: silence would end it too, after SILENT_S."""
        self.assertIn((await asyncio.wait_for(ws.receive(), t.SILENT_S / 3)).type, (WSMsgType.CLOSE, WSMsgType.CLOSING, WSMsgType.CLOSED))

    def told(self):
        with contextlib.suppress(FileNotFoundError), open(self.log) as f:
            return [l.split(" ", 1)[1] for l in f.read().split("\n")[:-1]]
        return []

    async def until(self, what):
        async with asyncio.timeout(5):
            while not what():
                await asyncio.sleep(0.02)

    async def test_a_session(self):
        ws = await self.dial()
        self.assertEqual(await self.read(ws, 4), [b"\x81\x07\x01", b"\x81\x07\x02", b"\x83\x07\x01", b"\x84\x07\x01"])
        await ws.send_bytes(msg(t.MOVE, 5, 10, 20))
        await ws.send_bytes(msg(t.CLICK, 6, 3, 10, 20, 0))
        self.assertEqual(await self.read(ws, 1), [b"\x82\x07\x03\x01"])
        await ws.send_bytes(msg(t.SCROLL, 7, 10, 20, 0, 5))  # answered with nonsense, which stays here
        await ws.send_bytes(msg(t.KEY, 7, 4, 2))
        self.assertEqual(await self.read(ws, 1), [b"\x82\x07\x04\x00"])
        await ws.send_bytes(msg(t.STOP))
        await self.until(lambda: "END" in self.told())
        self.assertEqual(self.told(), ["PUSH /data/local/tmp/tv-pointer.dex", "START", "p 10 20", "c 3 10 20 0", "s 10 20 0 5", "k 4 playpause", "END"])

    async def test_the_log_has_keys_and_answers_but_no_app(self):
        with self.assertLogs("tv-pointer", "INFO") as logs:
            ws = await self.dial()
            await self.read(ws, 4)
            await ws.send_bytes(msg(t.KEY, 7, 4, 1))
            self.assertEqual(await self.read(ws, 1), [b"\x82\x07\x04\x00"])
        self.assertIn("INFO:tv-pointer:key 4 back", logs.output)
        self.assertIn("INFO:tv-pointer:answer 4: ok", logs.output)
        self.assertNotIn("example", "".join(logs.output))

    async def test_nonsense_ends_it_and_reaches_nothing(self):
        for bad in (b"p 1 1\nk 1 back", msg(t.MOVE, 5, 5000, 1), msg(t.MOVE, 5, 1, 1, session=8)):
            ws = await self.dial()
            await self.read(ws, 4)
            await ws.send_bytes(bad)
            await self.closed(ws)
            await self.until(lambda: self.told()[-1:] == ["END"])
        self.assertEqual({l.split()[0] for l in self.told()}, {"PUSH", "START", "END"})

    async def test_silence_ends_it(self):
        t.SILENT_S, old = 0.3, t.SILENT_S
        try:
            await self.read(await self.dial(), 3)
            await self.until(lambda: "END" in self.told())
        finally:
            t.SILENT_S = old

    async def test_a_new_session_ends_the_old_one(self):
        first = await self.dial()
        await self.read(first, 4)
        end = asyncio.create_task(first.receive())
        second = await self.dial(b"\x01\x08\x01")
        self.assertEqual((await asyncio.wait_for(end, 5)).data, 4001)
        self.assertEqual((await self.read(second, 2))[1], b"\x81\x08\x02")
        self.assertEqual(self.told()[1:], ["START", "END", "PUSH /data/local/tmp/tv-pointer.dex", "START"], "one after the other")

    async def test_replaced_while_starting_leaves_one_service(self):
        self.tv.push_s = 0.6
        got = {}

        async def client(number):
            # Reads all the time, as the daemon does: then closing the old one takes no time and hides nothing
            ws = await self.dial(bytes([1, number, 1]))
            async for m in ws:
                got.setdefault(number, []).append(m.data)

        clients = []
        for number in (7, 8, 9):
            pushes = sum(l.startswith("PUSH") for l in self.told())
            clients.append(asyncio.create_task(client(number)))
            if number == 7:
                await self.until(lambda: sum(l.startswith("PUSH") for l in self.told()) > pushes)
            else:
                await asyncio.sleep(0.1)
        await self.until(lambda: b"\x81\x09\x02" in got.get(9, []))
        for c in clients:
            c.cancel()
        running = most = 0
        for l in self.told():
            running += (l == "START") - (l == "END")
            most = max(most, running)
        self.assertEqual((running, most), (1, 1), self.told())
        self.assertNotIn("PUSH PUSH", " ".join(l.split()[0] for l in self.told()))

    async def test_a_slow_start_is_waited_for_but_not_for_ever(self):
        self.tv.silent = True
        (t.SILENT_S, t.START_S), old = (0.2, 1.0), (t.SILENT_S, t.START_S)
        try:
            ws = await self.dial()
            await self.read(ws, 1)
            begun = asyncio.get_running_loop().time()
            answer = asyncio.create_task(self.read(ws, 1))
            await self.until(lambda: "START" in self.told())  # only now does anybody listen for silence
            await asyncio.sleep(0.5)  # longer than SILENT_S
            for i in range(30):
                if answer.done():
                    break
                await ws.send_bytes(msg(t.ALIVE, i * 100))
                await asyncio.sleep(0.1)
            self.assertEqual(await answer, [b"\x81\x07\x04"])
            self.assertGreater(asyncio.get_running_loop().time() - begun, 0.8)
        finally:
            t.SILENT_S, t.START_S = old

    async def test_a_screen_that_goes_off_is_said(self):
        ws = await self.dial()
        await self.read(ws, 4)
        await ws.send_bytes(msg(t.KEY, 5, 8, 9))  # the fake says so on this
        self.assertIn(b"\x81\x07\x03", await self.read(ws, 2))
        await self.until(lambda: self.told()[-1:] == ["END"])

    async def test_hiding_during_a_late_answer_is_not_lost(self):
        sent = []

        async def late(n):
            stream.send("h")

        stream = t.Stream(None, None, late)
        stream._packet = lambda kind, data=b"": (sent.append(data), stream.taken.set())
        stream.taken.set()
        stream.place, stream.queue = "p 1 1", [("c 3 1 1 0", 0)]
        stream.wake.set()
        job = asyncio.create_task(stream.write())
        await asyncio.sleep(0.05)
        job.cancel()
        self.assertEqual(sent, [b"p 1 1\n", b"h\n"])

    async def test_tv_off_or_gone_is_said(self):
        port = self.cfg["screenPort"]
        self.cfg["screenPort"] = 1
        self.assertEqual((await self.read(await self.dial(), 2))[1], b"\x81\x07\x03")
        self.assertEqual(self.told(), [], "adb isn't even tried")
        self.cfg["screenPort"] = port
        ws = await self.dial()
        await self.read(ws, 4)
        await ws.send_bytes(msg(t.KEY, 5, 9, 9))  # the fake ends on this
        self.assertIn(b"\x81\x07\x04", await self.read(ws, 2))

    async def test_a_tv_that_does_not_know_the_key_is_not_asked(self):
        self.tv.authorized = False
        self.assertEqual((await self.read(await self.dial(), 2))[1], b"\x81\x07\x05")
        self.assertEqual(self.told(), [])

    async def test_a_busy_tv_gets_only_the_newest_place_and_no_old_click(self):
        ws = await self.dial()
        await self.read(ws, 4)
        self.tv.confirm.clear()
        await ws.send_bytes(msg(t.MOVE, 1, 1, 1))
        await asyncio.sleep(0.1)  # this one is on its way, the others have to wait
        for x in range(2, 6):
            await ws.send_bytes(msg(t.MOVE, x, x, 1))
        await ws.send_bytes(msg(t.CLICK, 6, 3, 5, 1, 0))
        await asyncio.sleep(0.7)
        await ws.send_bytes(msg(t.MOVE, 700, 9, 1))
        await asyncio.sleep(0.05)
        self.tv.confirm.set()
        self.assertEqual(await self.read(ws, 1), [b"\x82\x07\x03\x04"])
        await self.until(lambda: "p 9 1" in self.told())
        places = [l for l in self.told() if l[0] in "pc"]
        self.assertLessEqual(len(places), 2, places)
        self.assertNotIn("c 3 5 1 0", places)

    async def test_a_hanging_tv_ends_it(self):
        ws = await self.dial()
        await self.read(ws, 4)
        self.tv.confirm.clear()
        for x in range(1, 40):
            if ws.closed:
                break
            await ws.send_bytes(msg(t.MOVE, x * 100, x, 1))
            await asyncio.sleep(0.1)
        self.assertEqual((await self.read(ws, 1)), [b"\x81\x07\x04"])
        self.tv.confirm.set()

    async def test_without_the_token_nothing_opens(self):
        for headers in ({}, {"Authorization": "Bearer " + "1" * 64}):
            with self.assertRaises(WSServerHandshakeError) as e:
                await self.http.ws_connect("http://x/v1/pointer", headers=headers)
            self.assertEqual(e.exception.status, 403)

    async def test_a_stranger_to_the_protocol_starts_nothing(self):
        for hello in (b"\x01\x07\x02", b"\x02\x07\x01", b"\x01"):
            ws = await self.dial(hello)
            await self.closed(ws)
        self.assertEqual(self.told(), [])


if __name__ == "__main__":
    unittest.main()
