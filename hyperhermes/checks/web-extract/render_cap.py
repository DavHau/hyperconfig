"""Unit check of fetch.py's byte cap on the browser retry through the
residential proxy (no Camoufox here): pipe() stops copying once the run
is over RESIDENTIAL_RENDER_MAX_BYTES, the GuardProxy refuses new
connections then, and rendered() turns it into a too_large Failure that
both_failed() keeps. Runs in the extraction interpreter; argv: fetch.py.
"""
import asyncio
import importlib.util
import socket
import sys

spec = importlib.util.spec_from_file_location("fetch", sys.argv[1])
fetch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fetch)

failures = []


def check(name, cond, detail=""):
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else f": {detail}"))
    if not cond:
        failures.append(name)


check("render cap is 10 MB, the page cap 5 MB",
      fetch.RESIDENTIAL_RENDER_MAX_BYTES == 10 * 1024 * 1024 and fetch.RESIDENTIAL_MAX_BYTES == 5 * 1024 * 1024)
CAP = 200_000
fetch.RESIDENTIAL_RENDER_MAX_BYTES = CAP


class Sink:
    def __init__(self):
        self.got, self.closed = 0, False

    def write(self, data):
        self.got += len(data)

    async def drain(self):
        pass

    def close(self):
        self.closed = True


async def piped(total):
    reader = asyncio.StreamReader()
    reader.feed_data(b"x" * total)
    reader.feed_eof()
    sink = Sink()
    await fetch.pipe(reader, sink, count=True)
    return sink


# direct run: counted, never cut
fetch.RESIDENTIAL, fetch.RECEIVED = None, 0
sink = asyncio.run(piped(5 * CAP))
check("direct: pipe copies everything", sink.got == 5 * CAP and fetch.RECEIVED == 5 * CAP, sink.got)

# through the proxy: cut past the cap
fetch.RESIDENTIAL, fetch.RECEIVED = ("127.0.0.1", 1, "th"), 0
sink = asyncio.run(piped(5 * CAP))
check("proxy: pipe stops past the cap and closes the sink",
      sink.closed and sink.got <= CAP and fetch.RECEIVED <= CAP + 65536, (sink.got, fetch.RECEIVED))
check("proxy: over_render_cap() is set", fetch.over_render_cap())

# GuardProxy refuses new connections once over
# The refusal must come from the cap, not from a failed lookup (no DNS in the sandbox).
dialled = []
fetch.public_addr = lambda host, port: dialled.append(host) or "93.184.215.14"
guard = fetch.GuardProxy()
port = int(guard.server.rsplit(":", 1)[1])
with socket.create_connection(("127.0.0.1", port), timeout=5) as s:
    s.sendall(b"CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n")
    answer = s.recv(200)
check("proxy: GuardProxy refuses a new connection over the cap", answer.startswith(b"HTTP/1.1 403") and not dialled, (answer, dialled))

# rendered(): too_large with a next step, kept by both_failed()
fetch.render = lambda url, deadline: (url, 200, "<html><body>" + "<p>text</p>" * 100 + "</body></html>")
try:
    fetch.rendered("http://x.example/", "markdown", 0)
    check("rendered over the cap: too_large", False, "no Failure")
except fetch.Failure as exc:
    check("rendered over the cap: too_large with a next step",
          exc.kind == "too_large" and "residential proxy" in str(exc) and "browser_navigate" in str(exc), exc)
    merged = fetch.both_failed(fetch.Failure("blocked", "Forbidden (HTTP 403)", 403, fetch.BLOCK_NEXT), exc)
    check("both_failed keeps the cap failure", merged is exc, merged)


def broken(url, deadline):
    raise RuntimeError("NS_ERROR_NET_INTERRUPT")


fetch.render = broken
try:
    fetch.rendered("http://x.example/", "markdown", 0)
except fetch.Failure as exc:
    check("render broken by the cut: too_large", exc.kind == "too_large", exc)
except Exception as exc:  # noqa: BLE001
    check("render broken by the cut: too_large", False, exc)

fetch.RECEIVED = 0
try:
    fetch.rendered("http://x.example/", "markdown", 0)
except fetch.Failure as exc:
    check("render error under the cap: passed on", False, exc)
except RuntimeError:
    check("render error under the cap: passed on", True)

print("FAILED: " + ", ".join(failures) if failures else "all passed")
sys.exit(1 if failures else 0)
