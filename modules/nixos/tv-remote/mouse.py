"""Relay from the watch app "TV Mouse" to the TV's arrow keys (./mouse.nix).

Usage: mouse.py <tv-remote.json> <port>, credentials `adbkey` and `token`.

The app's phone script opens one WebSocket and sends the JSON commands of
github.com/TheBart91/pebble-mouse (PROTOCOL.md), the first one
{"t":"hello","pin":<token>}. Tilting arrives as a stream of small moves;
Steps turns it into arrow keys. Only keys of tv_control.KEYS ever reach the
TV, over ONE open adb connection: a new one costs about a second here.
Nothing is sent while the TV's screen is off (port 6466 closed, looked at
every 5 s at most), so a forgotten app does not wake it.
"""

import asyncio
import hmac
import json
import logging
import math
import os
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from aiohttp import WSMsgType, web

import tv_control

log = logging.getLogger("tv-mouse")

KEY = {
    "tap": "ok", "back": "back", "home": "home",
    ("scroll", "up"): "up", ("scroll", "down"): "down", ("scroll", "left"): "left", ("scroll", "right"): "right",
    ("media", "play"): "play_pause", ("media", "next"): "next", ("media", "prev"): "previous",
    ("media", "vup"): "volume_up", ("media", "vdown"): "volume_down",
}  # fmt: skip


class Steps:
    """A stream of moves -> single arrow keys: one step when the wrist tilts far enough, then repeats while held."""

    ON = 2.0  # move per 40 ms (the app's interval) that counts as tilted, about 15 degrees
    NEUTRAL_S = 0.35  # no such move for this long = back at rest
    FIRST_S, NEXT_S = 0.6, 0.3
    MAX = 12  # steps without a rest in between: the arm was probably put down

    def __init__(self):
        self.dir, self.last, self.due, self.count, self.before = None, 0.0, 0.0, 0, 0.0

    def move(self, dx, dy, now):
        # A slow link sums several intervals up in one message.
        gap, self.before = now - self.before, now
        n = 1 if gap > self.NEUTRAL_S else min(max(gap / 0.04, 1), 5)
        dx, dy = dx / n, dy / n
        if now - self.last > self.NEUTRAL_S:
            self.dir, self.count = None, 0
        if max(abs(dx), abs(dy)) < self.ON:
            return None
        self.last = now
        if abs(dx) >= abs(dy):
            to = "right" if dx > 0 else "left"
        else:
            to = "down" if dy > 0 else "up"
        # A slanted tilt must not flip between two directions.
        slanted = min(abs(dx), abs(dy)) * 2 > max(abs(dx), abs(dy))
        if self.dir is None:
            self.dir, self.due = to, now + self.FIRST_S
        elif now < self.due or self.count >= self.MAX:
            return None
        else:
            if to != self.dir and not slanted:
                self.dir = to
            self.due = now + self.NEXT_S
        self.count += 1
        return self.dir


class Keys:
    """The open adb connection. One key at a time; what comes while it is busy is dropped, clicks may wait."""

    LATE_S = 1.5  # an older key would land on another screen than the one it was meant for

    def __init__(self, cfg):
        self.cfg, self.tv, self.pool = cfg, None, ThreadPoolExecutor(1)
        self.waiting, self.seen_on, self.used = 0, 0.0, 0.0

    async def screen_on(self):
        now = time.monotonic()
        if now - self.seen_on < 5:
            return True
        try:
            _, w = await asyncio.wait_for(asyncio.open_connection(self.cfg["host"], self.cfg.get("screenPort", 6466)), 1)
            w.close()
        except (OSError, asyncio.TimeoutError):
            return False
        self.seen_on = now
        return True

    def _press(self, key, asked):
        # Only a look at the connection is repeated, never a key: after a timeout the TV may have it already.
        if self.tv and time.monotonic() - self.used > 5:
            try:
                self.tv.sh("true", timeout=1)
            except Exception:
                self.close()
        try:
            if self.tv is None:
                self.tv = tv_control.TV(self.cfg)
            if key and time.monotonic() - asked >= self.LATE_S:
                log.warning("key %s dropped, the TV took too long", key)
            elif key:
                self.tv.sh("input keyevent KEYCODE_" + tv_control.KEYS[key], timeout=3)
            self.used = time.monotonic()
        except Exception:
            self.close()
            raise

    def close(self):
        tv, self.tv = self.tv, None
        if tv:
            try:
                tv.dev.close()
            except Exception:
                pass

    async def press(self, key, droppable=False):
        if self.waiting >= (1 if droppable else 3):
            return "busy"
        self.waiting += 1
        asked = time.monotonic()
        try:
            if not await self.screen_on():
                return "off"
            await asyncio.get_running_loop().run_in_executor(self.pool, self._press, key, asked)
            return "ok"
        except Exception as e:
            log.warning("key %s failed: %s: %s", key, type(e).__name__, e)
            return "error"
        finally:
            self.waiting -= 1

    async def rest(self):
        await asyncio.get_running_loop().run_in_executor(self.pool, self.close)


class Relay:
    def __init__(self, cfg, token):
        self.keys, self.token, self.current, self.tasks = Keys(cfg), token, None, set()

    def go(self, key, droppable=False):
        t = asyncio.ensure_future(self.keys.press(key, droppable))
        self.tasks.add(t)
        t.add_done_callback(self.tasks.discard)

    async def handle(self, request):
        ws = web.WebSocketResponse(max_msg_size=4096, heartbeat=20, timeout=1)
        await ws.prepare(request)
        try:
            async with asyncio.timeout(5):  # receive's own timeout starts again with every ping
                first = json.loads(await ws.receive_str())
            pin = first.get("pin") if first.get("t") == "hello" else None
            ok = isinstance(pin, str) and hmac.compare_digest(pin.encode(), self.token)
        except (ValueError, TypeError, AttributeError, RecursionError, asyncio.TimeoutError):
            ok = False
        if not ok:
            log.warning("refused a client without the token")
            await ws.close(code=4001)
            return ws
        old, self.current = self.current, ws
        if old:
            await old.close()
        await ws.send_str('{"t":"ok"}')
        self.go(None)  # connect now, not at the first key
        steps = Steps()
        try:
            async for msg in ws:
                if msg.type != WSMsgType.TEXT:
                    continue
                try:
                    m = json.loads(msg.data)
                    t = m["t"]
                    if t == "move":
                        dx, dy = float(m["dx"]), float(m["dy"])
                        key = steps.move(dx, dy, time.monotonic()) if math.isfinite(dx + dy) else None
                    else:
                        key = KEY.get(t) or KEY.get((t, m.get("dir") or m.get("a")))
                except (ValueError, TypeError, KeyError, OverflowError, RecursionError):
                    continue
                if t == "ping":
                    await ws.send_str('{"t":"pong"}')
                elif key:
                    self.go(key, droppable=t == "move")
        finally:
            if self.current is ws:
                self.current = None
                await self.keys.rest()
        return ws


def main():
    logging.basicConfig(level=logging.WARNING, format="%(message)s")
    credentials = Path(os.environ["CREDENTIALS_DIRECTORY"])
    cfg = json.loads(Path(sys.argv[1]).read_text()) | {"key": str(credentials / "adbkey")}
    token = (credentials / "token").read_bytes().strip()
    assert len(token) >= 32, "token too short"
    app = web.Application()
    app.router.add_get("/", Relay(cfg, token).handle)
    web.run_app(app, host="::", port=int(sys.argv[2]), access_log=None, print=None)


if __name__ == "__main__":
    main()
