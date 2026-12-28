"""The watch's pointer on the TV: from the phone link to the service on the TV (./PointerService.java).

Usage: tv_pointer.py <config.json>, credentials `adbkey` and `token`.
One WebSocket is one session. Only pebble-link's daemon has the token, and it lets only an approved phone in.
Every message is checked here and becomes one of a few fixed lines; no text of the watch reaches the TV.

Messages, little endian; `at` is the watch's clock in ms (u32, may wrap):
  watch -> here   01 HELLO  session version           02 MOVE   session at x y (u16, FFFF FFFF: hide;
                                                             x + 8000: arrow without a frame)
                  03 CLICK  session at n x y ago      04 SCROLL session at x y dx dy (i8, tenths of a notch)
                  05 KEY    session at n key          06 STOP   session
                  07 ALIVE  session at
  here -> watch   81 STATE  session state             82 RESULT session n result
                  83 PLAYS  session playing (0 no, 1 yes, 2 paused, 3 unknown)
                  84 STEERS session how (0 arrow, 1 arrow keys: a click is OK, aimed or not)
"""

import asyncio
import contextlib
import hmac
import json
import logging
import os
import re
import socket
import struct
import sys
import time
from pathlib import Path

from aiohttp import WSMsgType, web

import tv_control

log = logging.getLogger("tv-pointer")
HELLO, MOVE, CLICK, SCROLL, KEY, STOP, ALIVE = range(1, 8)
STATE, RESULT, PLAYS, STEERS = 0x81, 0x82, 0x83, 0x84
CONNECTING, READY, TV_OFF, TV_GONE, REFUSED = range(1, 6)
FORMATS = {
    HELLO: struct.Struct("<BBB"),
    MOVE: struct.Struct("<BBIHH"),
    CLICK: struct.Struct("<BBIBHHH"),
    SCROLL: struct.Struct("<BBIHHbb"),
    KEY: struct.Struct("<BBIBB"),
    STOP: struct.Struct("<BB"),
    ALIVE: struct.Struct("<BBI"),
}
KEYS = {1: "back", 2: "playpause", 3: "louder", 4: "quieter", 5: "up", 6: "down", 7: "left", 8: "right", 9: "ok", 10: "again"}  # again: no key, the TV shows "Once more to go back"
RESULTS = {"ok": 0, "none": 1, "changed": 2, "failed": 3, "late": 4}
VERSION = 1
LATE_MS = 500  # U8 of the UX review: nothing is delivered later than this
SILENT_S = 3
START_S = 10  # a TV just switched on is slow
NO_FRAME = 0x8000
W, H = 1920, 1080
FROM_TV = re.compile(r"r (\d{1,3}) (ok|none|changed|failed)|m ([A-Za-z0-9_.-]{1,100}) (-?\d{1,2})|(ready)|(broken) .*|(off)|n (keys|arrow)")


class Lateness:
    """How much later than the quickest message of late one arrives: the clocks differ, their difference hardly moves."""

    def __init__(self, clock=time.monotonic):
        self.clock, self.seen, self.last = clock, [], None

    def __call__(self, at):
        now = self.clock() * 1000
        # They arrive in order, so this is the watch's clock being set back: measure anew
        if self.last is not None and 0 < ((self.last - at) & 0xFFFFFFFF) < 0x80000000:
            self.seen = []
        self.last = at
        difference = (int(now) - at) & 0xFFFFFFFF
        self.seen = [(t, d) for t, d in self.seen if now - t < 30_000][-3000:] + [(now, difference)]
        # Signed distance, so a wrap of either clock does not matter
        return max(((difference - d + 0x80000000) & 0xFFFFFFFF) - 0x80000000 for _, d in self.seen)


def line(message, late):
    """The line for the TV, a result to give at once, or None. Raises ValueError for anything that is not ours."""
    kind = message[0] if message else 0
    if kind not in FORMATS or len(message) != FORMATS[kind].size:
        raise ValueError("no such message")
    _, _, *v = FORMATS[kind].unpack(message)
    if kind in (HELLO, STOP):
        return None
    too_late = late(v[0]) > LATE_MS
    if kind == ALIVE:
        return None if too_late else "t 0"
    if kind == MOVE:
        if v[1:] == [0xFFFF, 0xFFFF]:
            return "h"  # hiding is never too late
        x = v[1] & ~NO_FRAME
        if x >= W or v[2] >= H:
            raise ValueError("outside the screen")
        return None if too_late else f"{'a' if v[1] & NO_FRAME else 'p'} {x} {v[2]}"
    if kind == CLICK:
        _, n, x, y, ago = v
        if x >= W or y >= H or ago > 1000:
            raise ValueError("outside the screen")
        return (n, "late") if too_late else f"c {n} {x} {y} {ago}"
    if kind == SCROLL:
        _, x, y, dx, dy = v
        if x >= W or y >= H or abs(dx) > 30 or abs(dy) > 30:
            raise ValueError("outside the screen")
        return None if too_late else f"s {x} {y} {dx} {dy}"
    _, n, key = v
    if key not in KEYS:
        raise ValueError("no such key")
    return (n, "late") if too_late else f"k {n} {KEYS[key]}"


def playing(package, state):
    if state == 3:
        return 1
    if state == 2:
        return 2
    return 0 if state in (-1, 0, 1, 7) else 3  # buffering, connecting, winding: a film as well


class Asleep(Exception):
    """The screen went off during a session."""


class Stream:
    """The service on the TV over one adb stream. adb takes one piece at a time and confirms it; what comes
    meanwhile waits here, of positions only the newest."""

    OPEN, OKAY, WRTE, CLSE = (int.from_bytes(n, "little") for n in (b"OPEN", b"OKAY", b"WRTE", b"CLSE"))
    ID = 0x7001  # beyond those the library used on this connection
    DEAD_S = 2

    def __init__(self, reader, writer, late):
        self.reader, self.writer, self.late = reader, writer, late
        self.peer, self.place, self.queue = 0, None, []
        self.wake, self.taken = asyncio.Event(), asyncio.Event()

    def _packet(self, kind, data=b""):
        head = struct.pack("<6I", kind, self.ID, self.peer, len(data), sum(data) & 0xFFFFFFFF, kind ^ 0xFFFFFFFF)
        self.writer.write(head + data)

    async def _next(self):
        """The next packet of this stream."""
        while True:
            kind, peer, mine, size, _, _ = struct.unpack("<6I", await self.reader.readexactly(24))
            if size > 1 << 20:
                raise ConnectionError("not adb")
            data = await self.reader.readexactly(size)
            if mine == self.ID:
                return kind, peer, data

    async def open(self, command):
        self._packet(self.OPEN, b"exec:" + command.encode() + b"\0")
        kind, self.peer, _ = await asyncio.wait_for(self._next(), 5)
        if kind != self.OKAY:
            raise ConnectionError("the TV starts no command")
        self.taken.set()

    def send(self, text):
        if text[0] in "pah":
            self.place = text
        elif text[0] != "s" or not any(t[0] == "s" for t, _ in self.queue):
            self.queue = [*self.queue[-15:], (text, time.monotonic())]
        self.wake.set()

    async def write(self):
        while True:
            await self.wake.wait()
            await asyncio.wait_for(self.taken.wait(), self.DEAD_S)
            self.wake.clear()
            # Taken out before the first await: what comes during it is the next round's
            place, queue, self.place, self.queue = self.place, self.queue, None, []
            now, out = time.monotonic(), [place] if place else []
            for text, asked in queue:
                if now - asked <= LATE_MS / 1000:
                    out.append(text)
                elif text[0] in "ck":
                    await self.late(int(text.split()[1]))
            if out:
                self.taken.clear()
                self._packet(self.WRTE, "".join(t + "\n" for t in out).encode())

    async def lines(self):
        rest = b""
        while True:
            kind, _, data = await self._next()
            if kind == self.OKAY:
                self.taken.set()
            elif kind == self.CLSE:
                return
            elif kind == self.WRTE:
                self._packet(self.OKAY)
                *whole, rest = (rest + data).split(b"\n")
                rest = rest[-4096:]
                for text in whole:
                    yield text.decode(errors="replace").strip()

    async def close(self):
        """Ends the service's input, and with it the service, its arrow and frame."""
        with contextlib.suppress(OSError):
            self._packet(self.CLSE)
            self.writer.write_eof()
            await asyncio.wait_for(self.writer.drain(), 1)
        self.writer.close()


class Tv:
    COMMAND = "CLASSPATH=/data/local/tmp/tv-pointer.dex exec app_process /system/bin PointerService"

    def __init__(self, cfg):
        self.cfg = cfg

    async def awake(self):
        """This port only answers while the screen is on. The TV is never switched on by asking."""
        try:
            _, w = await asyncio.wait_for(asyncio.open_connection(self.cfg["host"], self.cfg.get("screenPort", 6466)), 1)
        except (OSError, TimeoutError):
            return False
        w.close()
        return True

    def _connect(self):
        """With Home Assistant's key. tv_control.TV never offers its public half, so the TV asks nothing on its screen."""
        tv = tv_control.TV(self.cfg)
        try:
            tv.dev.push(self.cfg["dex"], "/data/local/tmp/tv-pointer.dex")
            # The library can only run a command and collect its output: from here on the connection is Stream's
            transport = tv.dev._io_manager._transport
            connection, transport._connection = transport._connection, None
        except BaseException:
            tv.dev.close()
            raise
        return connection

    async def start(self, late):
        try:
            connection = await asyncio.get_running_loop().run_in_executor(None, self._connect)
        except tv_control.Refused as e:
            raise ConnectionError("unauthorized") from e
        except Exception as e:  # the library has many kinds
            raise ConnectionError(f"{type(e).__name__}: {e}") from e
        connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        stream = Stream(*await asyncio.open_connection(sock=connection), late)
        try:
            await stream.open(self.COMMAND)
        except BaseException:
            await stream.close()
            raise
        return stream


class Bridge:
    def __init__(self, tv, token):
        self.tv, self.token = tv, token
        self.now = None  # the running session's socket: a new one ends it
        self.one = asyncio.Lock()  # around everything on the TV: only one service fits there

    async def session(self, request):
        if not hmac.compare_digest(request.headers.get("Authorization", "").encode(errors="replace"), b"Bearer " + self.token):
            raise web.HTTPForbidden()
        ws = web.WebSocketResponse(max_msg_size=64, heartbeat=5)
        await ws.prepare(request)
        try:
            first = await asyncio.wait_for(ws.receive(), 5)
            if first.type != WSMsgType.BINARY or len(first.data) != 3 or first.data[0] != HELLO or first.data[2] != VERSION:
                return ws
            number = first.data[1]
            old, self.now = self.now, ws
            if old is not None:
                with contextlib.suppress(ConnectionError, TimeoutError):
                    await asyncio.wait_for(old.close(code=4001, message=b"replaced"), 1)

            async def tell(kind, *values):
                await ws.send_bytes(bytes([kind, number, *values]))

            async def late(n):
                await tell(RESULT, n, RESULTS["late"])

            await tell(STATE, CONNECTING)
            try:
                async with self.one:
                    if self.now is not ws:
                        return ws
                    if not await self.tv.awake():
                        raise Asleep
                    stream = await self.tv.start(late)
                    try:
                        await self.run(ws, stream, number, tell)
                    finally:
                        await stream.close()
            except Asleep:
                await tell(STATE, TV_OFF)
            except (OSError, TimeoutError, asyncio.IncompleteReadError) as e:
                log.warning("%s: %s", type(e).__name__, e)
                await tell(STATE, REFUSED if "unauthorized" in str(e) else TV_GONE)
        except (TimeoutError, ConnectionError, asyncio.IncompleteReadError):
            pass
        finally:
            if self.now is ws:
                self.now = None
            with contextlib.suppress(ConnectionError):
                await ws.close()
            log.info("session over")
        return ws

    async def run(self, ws, stream, number, tell):
        ready = asyncio.Event()

        async def from_tv():
            async for text in stream.lines():
                m = FROM_TV.fullmatch(text)
                if m is None:
                    continue
                if m[5]:
                    ready.set()
                    await tell(STATE, READY)
                    log.info("ready")
                elif m[7]:
                    raise Asleep
                elif m[6]:
                    log.warning("on the TV: %s", m[0][:200])
                    return
                elif m[1]:
                    log.info("answer %s: %s", m[1], m[2])  # which app: nobody's business, not even the log's
                    await tell(RESULT, int(m[1]) & 0xFF, RESULTS[m[2]])
                elif m[8]:
                    await tell(STEERS, int(m[8] == "keys"))
                else:
                    await tell(PLAYS, playing(m[3], int(m[4])))

        async def from_watch():
            late = Lateness()
            while True:
                msg = await asyncio.wait_for(ws.receive(), SILENT_S if ready.is_set() else START_S)
                if msg.type != WSMsgType.BINARY or msg.data[1:2] != bytes([number]) or msg.data[0] == STOP:
                    return
                try:
                    out = line(msg.data, late)
                except ValueError as e:
                    log.warning("refused: %s", e)
                    return
                if isinstance(out, tuple):
                    await tell(RESULT, out[0], RESULTS[out[1]])
                elif out is not None and ready.is_set():
                    if out[0] in "ck":
                        log.info("%s", "click " + out.split()[1] if out[0] == "c" else "key " + out[2:])
                    stream.send(out)

        async def in_time():
            await asyncio.wait_for(ready.wait(), START_S)
            await asyncio.Event().wait()

        ways = [asyncio.create_task(w) for w in (from_tv(), from_watch(), stream.write(), in_time())]
        try:
            done, _ = await asyncio.wait(ways, return_when=asyncio.FIRST_COMPLETED)
            if ways[0] in done and isinstance(ways[0].exception(), Asleep):
                raise Asleep
            if ways[1] not in done:
                raise ConnectionError("the service on the TV ended or hangs")
        finally:
            for w in ways:
                w.cancel()
            await asyncio.gather(*ways, return_exceptions=True)


def main():
    logging.basicConfig(level=logging.INFO, format="%(message)s")
    credentials = Path(os.environ["CREDENTIALS_DIRECTORY"])
    cfg = json.loads(Path(sys.argv[1]).read_text()) | {"key": str(credentials / "adbkey")}
    token = (credentials / "token").read_bytes().strip()
    if len(token) < 32:
        raise SystemExit("token too short")
    app = web.Application()
    app.add_routes([web.get("/v1/pointer", Bridge(Tv(cfg), token).session)])
    web.run_app(app, host=cfg.get("listen", "::"), port=cfg["listenPort"], access_log=None, print=None, shutdown_timeout=2)


if __name__ == "__main__":
    main()
