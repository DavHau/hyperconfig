"""The server end of one phone's adb tunnel. Python's standard library only.

Three Unix sockets, and no network of its own:
  phone    behind nginx, which terminates TLS and has made the client prove its key (ssl_verify_client
           optional_no_ca). The certificate's hash is the identity; only approved ones get past 403.
  control  one JSON request per connection (phoneadb.py): status, approve, revoke.
  adb      `adb connect localfilesystem:<path>`: each connection becomes one to port 5555 on the phone.
Who may open control and adb is decided by file permissions (../default.nix).

The phone keeps one connection, /v1/control. For each adb connection it is told an id, dials /v1/stream/<id>
and copies bytes. This side can ask for nothing else. Frames: length (4 bytes, big endian), then as many bytes.
"""

import argparse
import asyncio
import contextlib
import hashlib
import json
import logging
import os
import re
import secrets
import socket
import ssl
import struct
import time
import urllib.parse
from pathlib import Path

log = logging.getLogger("phone-adb")

# An incoming packet wakes a dozing phone, its own timers do not run. The app gives up on a silent
# connection after 9 minutes (Tunnel.kt), so this must stay below half of that.
PING_SECONDS = 240
PONG_SECONDS = 60
# `phoneadb status` asks the phone, as a dead connection looks open until something is unanswered.
PROBE_SECONDS = 10
# From "somebody wants adb" to the phone's second connection; it may have to wake up.
STREAM_SECONDS = 20
HEAD_SECONDS = 15
MAX_HEAD = 32 * 1024
MAX_FRAME = 1 << 20
MAX_STREAMS = 8
MAX_STRANGERS = 64
MAX_PENDING = 20
CHUNK = 1 << 16

NEEDS = {
    "not-paired": "the phone's adb does not know the app's key: open the app Phone adb and pair it (Wireless debugging, Pair device with pairing code)",
    "developer-options-off": "developer options are off: Settings, About phone, tap Build number seven times",
    "wifi-not-allowed": "Android asks whether wireless debugging is allowed on this Wi-Fi network: choose Always allow, then Try again in the app's notification",
    "usb-debugging-off": "USB debugging is off and Android does not let the app switch it on: switch it on in the developer options",
}
STATES = ("off", "starting", "open", "working", "no-wifi", "needs-person", "failed")


class Refused(Exception):
    def __init__(self, code):
        self.code = code


def text(value, limit=200):
    """Anything from the phone that an agent will read: one short printable line."""
    return "".join(c if c.isprintable() else " " for c in str(value))[:limit]


def clean(status):
    """The phone's report, reduced to what is known about it."""
    last = status.get("lastRecovery")
    when = last.get("time") if isinstance(last, dict) else None
    needs = status.get("needs")
    return {
        "version": text(status.get("version"), 40),
        "port5555": status.get("port5555") is True,
        "state": status.get("state") if status.get("state") in STATES else "unknown",
        "needs": needs if isinstance(needs, str) and needs in NEEDS else None,
        "notifications": status.get("notifications") is True,
        "lastRecovery": {"ok": last.get("ok") is True, "text": text(last.get("text")), "time": int(when) if isinstance(when, (int, float)) and 0 <= when < 1 << 40 else 0}
        if isinstance(last, dict)
        else None,
    }


async def read_frame(reader):
    size = struct.unpack(">I", await reader.readexactly(4))[0]
    if size > MAX_FRAME:
        raise ValueError("frame too large")
    return await reader.readexactly(size)


def write_frame(writer, data):
    writer.write(struct.pack(">I", len(data)) + data)


async def request_head(reader):
    head = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), HEAD_SECONDS)
    first, *lines = head.decode("latin-1").split("\r\n")
    method, path, _ = first.split(" ", 2)
    headers = {}
    for line in filter(None, lines):
        name, _, value = line.partition(":")
        headers[name.strip().lower()] = value.strip()
    if method != "GET":
        raise ValueError("not GET")
    return path, headers


class Phone:
    """The one control connection."""

    def __init__(self, key, writer):
        self.key, self.writer = key, writer
        self.since = int(time.time())
        self.pong = asyncio.Event()

    def send(self, message):
        write_frame(self.writer, json.dumps(message).encode())

    async def answers(self, seconds):
        self.pong.clear()
        self.send({"type": "ping"})
        try:
            await asyncio.wait_for(self.pong.wait(), seconds)
            return True
        except TimeoutError:
            log.info("no answer to a ping, dropping the connection")
            self.writer.transport.abort()
            return False


class Server:
    def __init__(self, state: Path):
        self.file = state / "phones.json"
        # key -> name, approved, seen, status
        self.approved = json.loads(self.file.read_text()) if self.file.exists() else {}
        self.pending = {}
        self.phone = None
        self.wanted = {}  # stream id -> (key, future of its reader and writer)
        self.streams = {}  # writer of a running stream -> the control connection it was asked for on
        self.strangers = 0

    def save(self):
        tmp = self.file.with_suffix(".tmp")
        with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
            json.dump(self.approved, f)
        tmp.replace(self.file)

    # --- the phone

    def authenticate(self, headers):
        try:
            pem = urllib.parse.unquote(headers["x-client-cert"])
            key = hashlib.sha256(ssl.PEM_cert_to_DER_cert(pem)).hexdigest()
        except (KeyError, ValueError):
            raise Refused(403)
        if key not in self.approved:
            if key not in self.pending:
                log.info("unknown key %s", key)
            self.pending.pop(key, None)
            self.pending[key] = {"address": text(headers.get("x-real-ip"), 45), "seen": int(time.time())}
            if len(self.pending) > MAX_PENDING:
                del self.pending[next(iter(self.pending))]
            raise Refused(403)
        return key

    async def on_phone(self, reader, writer):
        # Until its key is approved, a connection is a stranger's.
        if self.strangers >= MAX_STRANGERS:
            writer.transport.abort()
            return
        self.strangers += 1
        waiting = True
        try:
            path, headers = await request_head(reader)
            key = self.authenticate(headers)
            self.strangers -= 1
            waiting = False
            stream = re.fullmatch(r"/v1/stream/([0-9a-f]{32})", path)
            if path != "/v1/control" and not stream:
                raise Refused(404)
            want = self.wanted.get(stream[1]) if stream else None
            if stream and (want is None or want[0] != key or want[1].done()):
                raise Refused(404)
            writer.write(b"HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: phone-adb\r\n\r\n")
            if stream:
                want[1].set_result((reader, writer))
                writer = None  # on_adb closes it
            else:
                await self.control_link(key, reader, writer)
        except Refused as e:
            writer.write(b"HTTP/1.1 %d No\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" % e.code)
            with contextlib.suppress(OSError, TimeoutError):
                await asyncio.wait_for(writer.drain(), 5)
        except (OSError, EOFError, ValueError, TypeError, AttributeError, RecursionError, TimeoutError, asyncio.LimitOverrunError) as e:
            log.debug("phone connection: %r", e)
        finally:
            if waiting:
                self.strangers -= 1
            if writer is not None:
                writer.close()

    async def control_link(self, key, reader, writer):
        phone, old = Phone(key, writer), self.phone
        self.phone = phone
        if old is not None:
            self.end_streams(old)
            if old.key != key:
                old.send({"type": "replaced"})
                old.writer.close()
            else:
                old.writer.transport.abort()
        log.info("connected: %s", key[:16])
        pinger = asyncio.create_task(self.ping(phone))
        try:
            while True:
                message = json.loads(await read_frame(reader))
                if key not in self.approved:
                    return
                self.approved[key]["seen"] = int(time.time())
                if message.get("type") == "pong":
                    phone.pong.set()
                elif message.get("type") == "status":
                    self.approved[key]["status"] = clean(message)
                    self.save()
        finally:
            pinger.cancel()
            if self.phone is phone:
                self.phone = None
                self.end_streams(phone)
                log.info("disconnected: %s", key[:16])
            if key in self.approved:
                self.save()

    def end_streams(self, phone):
        """After a change of network the phone has dropped them, which nobody tells this side: adb would hang."""
        for writer in [w for w, p in self.streams.items() if p is phone]:
            writer.transport.abort()

    async def ping(self, phone):
        while True:
            await asyncio.sleep(PING_SECONDS)
            if not await phone.answers(PONG_SECONDS):
                return

    # --- adb

    async def on_adb(self, reader, writer):
        far_writer = None
        try:
            phone = self.phone
            if phone is None or len(self.streams) + len(self.wanted) >= MAX_STREAMS:
                return
            # An adb server goes on trying for minutes: that must not wake a phone that has nothing to offer.
            if not self.approved.get(phone.key, {}).get("status", {}).get("port5555"):
                return
            stream, future = secrets.token_hex(16), asyncio.get_running_loop().create_future()
            self.wanted[stream] = (phone.key, future)
            try:
                phone.send({"type": "open", "id": stream})
                far, far_writer = await asyncio.wait_for(future, STREAM_SECONDS)
            except TimeoutError:
                # Its port may be closed, or the connection is dead without anybody having noticed.
                asyncio.create_task(phone.answers(PROBE_SECONDS))
                return
            finally:
                del self.wanted[stream]
            if phone is not self.phone or phone.key not in self.approved:
                return
            self.streams[far_writer] = phone
            idle = asyncio.Event()

            async def down():
                while data := await reader.read(CHUNK):
                    idle.set()
                    write_frame(far_writer, data)
                    await far_writer.drain()

            async def up():
                while True:
                    if data := await read_frame(far):
                        writer.write(data)
                        await writer.drain()

            async def keep():
                """NAT forgets a silent connection, and the phone hears that this end is there."""
                while True:
                    idle.clear()
                    try:
                        await asyncio.wait_for(idle.wait(), PING_SECONDS)
                    except TimeoutError:
                        write_frame(far_writer, b"")

            tasks = [asyncio.create_task(t()) for t in (down, up, keep)]
            try:
                await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            finally:
                for t in tasks:
                    t.cancel()
                await asyncio.gather(*tasks, return_exceptions=True)
        finally:
            self.streams.pop(far_writer, None)
            # Not a polite close: what is still unsent may never go out.
            for w in filter(None, (writer, far_writer)):
                w.close()
                asyncio.get_running_loop().call_later(5, w.transport.abort)

    # --- control

    async def on_control(self, reader, writer):
        try:
            line = await asyncio.wait_for(reader.readline(), HEAD_SECONDS)
            request = json.loads(line)
            command = {"status": self.status, "approve": self.approve, "revoke": self.revoke}[request["command"]]
            answer = await command(request)
        except (KeyError, ValueError, TypeError, TimeoutError, RecursionError) as e:
            answer = {"error": f"bad request: {type(e).__name__}"}
        with contextlib.suppress(OSError):
            writer.write(json.dumps(answer).encode() + b"\n")
            await writer.drain()
        writer.close()

    async def status(self, _):
        phone = self.phone
        connected = phone is not None and await phone.answers(PROBE_SECONDS)
        latest = phone.key if connected else max(self.approved, key=lambda k: self.approved[k].get("seen", 0), default=None)
        report = self.approved.get(latest, {}).get("status")
        now = connected and report is not None
        return {
            "connected": connected,
            "since": phone.since if connected else None,
            "lastSeen": self.approved.get(latest, {}).get("seen"),
            "adb": bool(now and report["port5555"]),
            "personMustDo": NEEDS.get(report["needs"]) if report else None,
            # From an earlier connection when `connected` is false.
            "phone": report,
            "adbConnections": len(self.streams),
            "approved": {k: {"name": p["name"], "approved": p["approved"], "seen": p.get("seen")} for k, p in self.approved.items()},
            "pending": self.pending,
        }

    async def approve(self, request):
        key = str(request["key"])
        # A whole key needs no pending entry: strangers can push it off that list.
        matches = [key] if re.fullmatch("[0-9a-f]{64}", key) else [k for k in self.pending if k.startswith(key)]
        if len(key) < 16 or len(matches) != 1:
            return {"error": "give at least 16 digits of a pending key, or all 64 of any"}
        self.pending.pop(matches[0], None)
        self.approved[matches[0]] = {"name": text(request.get("name") or "phone", 80), "approved": int(time.time())}
        self.save()
        return {"approved": matches[0]}

    async def revoke(self, request):
        key = str(request["key"])
        matches = [k for k in self.approved if k.startswith(key)]
        if len(key) < 16 or len(matches) != 1:
            return {"error": "give at least 16 digits of an approved key"}
        del self.approved[matches[0]]
        self.save()
        if self.phone is not None and self.phone.key == matches[0]:
            self.phone.writer.transport.abort()
            self.end_streams(self.phone)
        return {"revoked": matches[0]}


def ready():
    """Tells systemd (Type=notify) that all sockets listen."""
    if path := os.environ.get("NOTIFY_SOCKET"):
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as s:
            s.connect("\0" + path[1:] if path[0] == "@" else path)
            s.sendall(b"READY=1")


async def serve(args):
    server = Server(args.state)
    for path, handler in ((args.phone, server.on_phone), (args.control, server.on_control), (args.adb, server.on_adb)):
        path.unlink(missing_ok=True)
        await asyncio.start_unix_server(handler, path, limit=MAX_HEAD)
        # The directories decide who gets this far (../default.nix).
        path.chmod(0o666)
    ready()
    await asyncio.Event().wait()


def main():
    p = argparse.ArgumentParser()
    for name in ("state", "phone", "control", "adb"):
        p.add_argument(f"--{name}", type=Path, required=True)
    logging.basicConfig(level=logging.INFO, format="%(message)s")
    asyncio.run(serve(p.parse_args()))


if __name__ == "__main__":
    main()
