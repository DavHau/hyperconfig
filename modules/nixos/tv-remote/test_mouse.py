"""Relay tests against a fake TV; run by the build of ./mouse.nix."""

import asyncio
import unittest

from aiohttp import ClientSession, web

import mouse
import tv_control

TOKEN = b"t" * 64
sent, opened = [], []


class FakeTV:
    broken = slow = False

    def __init__(self, cfg):
        opened.append(1)
        self.dev = self

    def sh(self, cmd, timeout=10):
        if FakeTV.broken:
            FakeTV.broken = False
            raise ConnectionError
        if cmd != "true":
            sent.append(cmd.removeprefix("input keyevent KEYCODE_"))
        if FakeTV.slow:
            FakeTV.slow = False
            raise TimeoutError

    def close(self):
        pass


class Tilt(unittest.TestCase):
    def feed(self, moves, step=0.04):
        s, t, out = mouse.Steps(), 100.0, []
        for dx, dy in moves:
            t += step
            out.append(s.move(dx, dy, t))
        return [k for k in out if k]

    def test_one_step_then_repeat(self):
        self.assertEqual(self.feed([(3, 0)] * 10), ["right"])
        self.assertEqual(self.feed([(0, -3)] * 25), ["up"] * 3)

    def test_small_and_summed_moves(self):
        self.assertEqual(self.feed([(1, 1)] * 100), [])
        self.assertEqual(self.feed([(1, 0)] + [(4, 0)] * 10, step=0.12), [])

    def test_after_a_stall(self):
        """Accepted: what piled up in a gap longer than NEUTRAL_S counts as one interval and can give one step."""
        self.assertEqual(self.feed([(7.5, 0)], step=0.5), ["right"])

    def test_ends_by_itself(self):
        self.assertEqual(len(self.feed([(0, 5)] * 2000)), mouse.Steps.MAX)

    def test_rest_allows_the_next_step(self):
        s = mouse.Steps()
        self.assertEqual([s.move(-3, 0, 1.0), s.move(-3, 0, 1.04), s.move(-3, 0, 2.0)], ["left", None, "left"])


class Socket(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        sent.clear(), opened.clear()
        tv_control.TV = FakeTV
        self.screen = await asyncio.start_server(lambda r, w: w.close(), "127.0.0.1", 0)
        port = self.screen.sockets[0].getsockname()[1]
        self.relay = mouse.Relay({"host": "127.0.0.1", "screenPort": port}, TOKEN)
        app = web.Application()
        app.router.add_get("/", self.relay.handle)
        self.runner = web.AppRunner(app)
        await self.runner.setup()
        site = web.TCPSite(self.runner, "127.0.0.1", 0)
        await site.start()
        self.url = f"http://127.0.0.1:{site._server.sockets[0].getsockname()[1]}/"
        self.http = ClientSession()

    async def asyncTearDown(self):
        await self.http.close()
        await self.runner.cleanup()
        self.screen.close()

    async def hello(self, pin=TOKEN.decode()):
        ws = await self.http.ws_connect(self.url)
        await ws.send_json({"t": "hello", "pin": pin})
        return ws

    async def settle(self):
        """Until the relay has nothing left to press."""
        for _ in range(500):
            await asyncio.sleep(0.01)
            if not self.relay.tasks:
                return
        self.fail("a key is still waiting")

    async def press(self, ws, m):
        await ws.send_json(m)
        await ws.send_json({"t": "ping"})  # answered after m was handled
        self.assertEqual((await ws.receive_json(timeout=10))["t"], "pong")
        await self.settle()

    async def ready(self):
        ws = await self.hello()
        self.assertEqual((await ws.receive_json())["t"], "ok")
        return ws

    async def test_no_token_no_key(self):
        for first in ('{"t":"hello","pin":"x"}', '{"t":"tap"}', "[" * 4000, "[]", '{"t":"hello","pin":{}}'):
            ws = await self.http.ws_connect(self.url)
            await ws.send_str(first)
            await ws.send_str('{"t":"tap"}')
            await ws.receive()
            self.assertEqual(ws.close_code, 4001)
        self.assertEqual((sent, opened), ([], []))

    async def test_keys_on_one_connection(self):
        ws = await self.ready()
        for m in ({"t": "tap"}, {"t": "back"}, {"t": "scroll", "dir": "up"}, {"t": "move", "dx": 5, "dy": 0}):
            await self.press(ws, m)
        self.assertEqual((sent, len(opened)), (["DPAD_CENTER", "BACK", "DPAD_UP", "DPAD_RIGHT"], 1))

    async def test_nothing_else_gets_through(self):
        ws = await self.ready()
        for m in ({"t": "text", "s": "x; reboot"}, {"t": "scroll", "dir": "; reboot"}, {"t": "media", "a": "power"}, {"t": []}, {"t": "move", "dx": "1e999", "dy": 10**400}, {"t": "move", "dx": float("nan"), "dy": 0}, []):
            await ws.send_json(m)
        await ws.send_json({"t": "ping"})
        self.assertEqual((await ws.receive_json())["t"], "pong")
        self.assertEqual(sent, [])

    async def test_screen_off(self):
        self.screen.close()
        ws = await self.ready()
        await self.press(ws, {"t": "tap"})
        self.assertEqual((sent, opened), ([], []))

    async def test_lost_connection(self):
        ws = await self.ready()
        await self.settle()
        FakeTV.broken = True
        self.relay.keys.used -= 10
        await self.press(ws, {"t": "tap"})
        self.assertEqual((sent, len(opened)), (["DPAD_CENTER"], 2))

    async def test_no_key_twice(self):
        ws = await self.ready()
        await self.settle()
        FakeTV.slow = True
        await self.press(ws, {"t": "tap"})
        self.assertEqual(sent, ["DPAD_CENTER"])

    async def test_no_late_key(self):
        ws = await self.ready()
        await self.settle()
        self.relay.keys.LATE_S = 0
        await self.press(ws, {"t": "tap"})
        self.assertEqual(sent, [])

    async def test_pings_do_not_hold_a_stranger(self):
        ws = await self.http.ws_connect(self.url, autoping=False)
        begin = asyncio.get_running_loop().time()

        async def ping():
            while True:
                await ws.ping()
                await asyncio.sleep(1)

        t = asyncio.ensure_future(ping())
        while (await ws.receive(timeout=10)).type.name == "PONG":
            pass
        t.cancel()
        self.assertLess(asyncio.get_running_loop().time() - begin, 7)

    async def test_a_new_client_replaces_the_old(self):
        old = await self.ready()
        await self.ready()
        await old.receive()
        self.assertTrue(old.closed)


if __name__ == "__main__":
    unittest.main()
