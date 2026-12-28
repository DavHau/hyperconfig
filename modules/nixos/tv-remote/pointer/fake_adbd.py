"""A TV for tests: adb's wire protocol and, behind it, a stand-in for PointerService that notes what it is told.

Usage: fake_adbd.py <port> <log> [address]; as a module: FakeAdbd(log).start(). Accepts one key and never a new one.
"""

import asyncio
import contextlib
import struct
import sys
import time

CNXN, AUTH, OPEN, OKAY, WRTE, CLSE = (int.from_bytes(n, "little") for n in (b"CNXN", b"AUTH", b"OPEN", b"OKAY", b"WRTE", b"CLSE"))


class FakeAdbd:
    def __init__(self, log, authorized=True):
        self.log, self.authorized = log, authorized
        self.confirm = asyncio.Event()  # cleared: the TV is busy and confirms nothing
        self.confirm.set()
        self.silent = False  # the service never says it is ready
        self.push_s = 0  # a slow TV
        self.tasks = set()

    async def start(self, port=0, host="127.0.0.1"):
        self.server = await asyncio.start_server(self.client, host, port)
        self.port = self.server.sockets[0].getsockname()[1]
        return self

    async def stop(self):
        self.server.close()
        for t in self.tasks:
            t.cancel()
        await asyncio.gather(*self.tasks, return_exceptions=True)

    def note(self, text):
        with open(self.log, "a") as f:
            f.write(f"{time.time():.4f} {text}\n")

    async def client(self, reader, writer):
        self.tasks.add(asyncio.current_task())
        # The end of a connection ends the service as well
        streams = {}
        try:
            await self.serve(reader, writer, streams)
        except (asyncio.IncompleteReadError, ConnectionError, asyncio.CancelledError):
            pass
        finally:
            for kind in streams.values():
                if kind == "service":
                    self.note("END")
            writer.close()
            self.tasks.discard(asyncio.current_task())

    async def serve(self, reader, writer, streams):
        def send(kind, a, b, data=b""):
            writer.write(struct.pack("<6I", kind, a, b, len(data), sum(data) & 0xFFFFFFFF, kind ^ 0xFFFFFFFF) + data)

        rest = {}
        while True:
            kind, a, b, size, total, magic = struct.unpack("<6I", await reader.readexactly(24))
            data = await reader.readexactly(size)
            if total != sum(data) & 0xFFFFFFFF or magic != kind ^ 0xFFFFFFFF:
                self.note("BAD PACKET")
                return
            if kind == CNXN:
                send(AUTH, 1, 0, b"t" * 20)
            elif kind == AUTH:
                if a == 3:
                    self.note("PUBLIC KEY OFFERED")  # a dialog on the TV's screen
                elif self.authorized:
                    send(CNXN, 0x01000000, 4096, b"device::fake\0")
                else:
                    send(AUTH, 1, 0, b"t" * 20)
            elif kind == OPEN:
                name = data.rstrip(b"\0").decode()
                send(OKAY, a, a)
                if name == "sync:":
                    streams[a], rest[a] = "sync", b""
                elif name.startswith("exec:") and "PointerService" in name:
                    streams[a], rest[a] = "service", b""
                    self.note("START")
                    if not self.silent:
                        send(WRTE, a, a, b"ready\nm org.exam")  # cut anywhere, as a stream is
                        send(WRTE, a, a, b"ple.tv 3\nn keys\n")
                else:
                    self.note(f"UNEXPECTED {name}")
            elif kind == WRTE and a in streams:
                await self.confirm.wait()
                send(OKAY, a, a)
                rest[a] += data
                if streams[a] == "sync":
                    if rest[a][-8:-4] == b"DONE":
                        self.note("PUSH " + rest[a][8 : 8 + int.from_bytes(rest[a][4:8], "little")].decode().split(",")[0])
                        await asyncio.sleep(self.push_s)
                        send(WRTE, a, a, b"OKAY\0\0\0\0")
                    continue
                *lines, rest[a] = rest[a].split(b"\n")
                for text in lines:
                    self.note(text.decode())
                    w = text.decode().split()
                    if w[0] in "ck":
                        send(WRTE, a, a, f"r {w[1]} {'ok' if w[0] == 'k' else 'none'}\n".encode())
                    if w[0] == "s":
                        send(WRTE, a, a, b"nonsense $(rm)\n")
                    if w == ["k", "8", "ok"]:  # the screen went off
                        send(WRTE, a, a, b"off\n")
                    if w == ["k", "9", "ok"]:  # the service dies
                        self.note("END")
                        del streams[a]
                        send(CLSE, a, a)
                        break
            elif kind == CLSE and a in streams:
                if streams.pop(a) == "service":
                    self.note("END")
                send(CLSE, a, a)
            await writer.drain()


async def main():
    fake = await FakeAdbd(sys.argv[2]).start(int(sys.argv[1]), *sys.argv[3:])
    with contextlib.suppress(asyncio.CancelledError):
        await fake.server.serve_forever()


if __name__ == "__main__":
    asyncio.run(main())
