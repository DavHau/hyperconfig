"""asyncio.run() on a simulated clock, for tests.

Time stands still while anything can run and jumps to the next timer when
nothing can: a test of seconds takes only its computing, and means the same
on a busy host as on an idle one.

  - time.monotonic() is the simulated clock, the event loop's and everybody's
    who did not import the function itself (aiohttp's keep-alive did).
  - Work given to a thread (run_in_executor) takes no time. A stand-in for
    slow work calls sleep() there.
  - Sockets must be unix sockets: what is sent is at the other end at once.
    TCP, also on loopback, can still be under way when the clock jumps.
  - Not seen here: what blocks the loop or a thread in real time. How long
    a conversation really takes is the benches' to measure (*_bench.py).
"""

import asyncio
import os
import selectors
import socket
import threading
import time

from aiohttp import ClientSession, UnixConnector, web

LONGEST = 3600.0  # simulated s: something repeats for ever
STUCK = 600  # real s without the clock moving; only a hang takes that long

_real = time.monotonic
_now = 1000.0  # goes on from one run() to the next, as a real one
_job = threading.local()
_sleepers = set()


class _Selector(selectors.DefaultSelector):
    def __init__(self):
        super().__init__()
        self.now = self.start = _now
        self.moved = _real()
        self.working = set()  # jobs in threads that will have a result without the clock

    def register(self, fileobj, events, data=None):
        with socket.socket(fileno=os.dup(fileobj if isinstance(fileobj, int) else fileobj.fileno())) as s:
            assert s.family == socket.AF_UNIX, "not a unix socket"
        return super().register(fileobj, events, data)

    def select(self, timeout=None):
        ready = super().select(0)
        if ready or timeout == 0:
            assert _real() - self.moved < STUCK, "something is always ready to run: the clock stands still"
            return ready
        if self.working:
            ready = super().select(STUCK)
            assert ready, "a thread hangs"
            return ready
        assert timeout is not None, "everything waits, and for nothing that can come"
        self.now += max(timeout, 0)
        self.moved = _real()
        assert self.now < self.start + LONGEST, "does not end"
        return ready


class _Loop(asyncio.SelectorEventLoop):
    def __init__(self):
        self.clock = _Selector()
        super().__init__(self.clock)

    def run_in_executor(self, executor, func, *args):
        job = threading.Event()  # set: nobody waits for it any more

        def work():
            _job.current = job, self
            return func(*args)

        def done(_):
            job.set()
            self.clock.working.discard(job)
        self.clock.working.add(job)
        fut = super().run_in_executor(executor, work)
        fut.add_done_callback(done)
        return fut


_loop = None


def sleep(seconds: float) -> None:
    """time.sleep() in simulated time, for work in a thread of run()'s loop."""
    (job, loop), over = _job.current, threading.Event()
    assert loop is _loop, "work left over from an earlier run()"

    def begin():
        loop.clock.working.discard(job)
        loop.call_later(seconds, end)

    def end():
        if not job.is_set():
            loop.clock.working.add(job)
        over.set()
    _sleepers.add(over)
    try:
        loop.call_soon_threadsafe(begin)
        over.wait()
    finally:
        _sleepers.discard(over)


def run(coro):
    global _loop, _now
    assert _loop is None, "one at a time: the clock is everybody's"
    try:
        with asyncio.Runner(loop_factory=_Loop) as runner:
            _loop = runner.get_loop()
            clock = _loop.clock
            time.monotonic = lambda: clock.now
            return runner.run(coro)
    finally:
        time.monotonic, _loop, _now = _real, None, clock.now
        for over in list(_sleepers):  # a failed test's
            over.set()


class Served:
    """An application on a unix socket, and a client of it (aiohttp's TestServer and TestClient use TCP)."""

    def __init__(self, app: web.Application, path: str):
        self.app, self.path = app, path

    async def start(self) -> "Served":
        self.runner = web.AppRunner(self.app, handler_cancellation=True)
        await self.runner.setup()
        await web.UnixSite(self.runner, self.path).start()
        self.http = ClientSession("http://test", connector=UnixConnector(self.path))
        self.get, self.ws_connect = self.http.get, self.http.ws_connect
        return self

    async def close(self) -> None:
        await self.http.close()
        await self.runner.cleanup()
