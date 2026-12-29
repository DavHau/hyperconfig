"""The server end of the Pebble link.

Two Unix sockets:
  phone socket    behind nginx, which terminates TLS and has made the client prove its key
                  (ssl_verify_client optional_no_ca). The certificate's public key is the identity;
                  only approved keys get past 403.
  control socket  for pebblectl. Whoever can open it controls the watch: file permissions decide.

/v1/voice on the phone socket is passed on to the voice assistant (--voice-socket): the watch's
conversation, unread and unlogged here. /v1/pointer likewise to the TV pointer (--pointer-socket).
"""

import argparse
import asyncio
import contextlib
import gc
import hashlib
import io
import json
import logging
import math
import os
import re
import secrets
import socket
import time
import traceback
import urllib.parse
import zipfile
from pathlib import Path

from aiohttp import ClientError, ClientSession, ClientTimeout, UnixConnector, WSMsgType, web
from cryptography import x509
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

import preset

log = logging.getLogger("pebble-link")

MAX_BLOB = 400 * 1024 * 1024
# Of a JSON request; files are streamed and have MAX_BLOB.
MAX_JSON = 4 * 1024 * 1024
# Of /call, /approve and /revoke. The largest known call is an app message: 8 KiB, twice that in hex.
MAX_CALL = 64 * 1024
MAX_CALLS = 8
# Documents and apps for a preset that are being received at once, and documents being sent
MAX_WRITES = 2
MAX_READS = 4
MAX_DEVICES = 20
MAX_NAME = 80
MAX_PENDING = 20
# How long `pebblectl expect` waits for the phone that has the token
EXPECT_SECONDS = 7 * 86400
BLOB_TTL = 3600
# Whose app an APK is (../stamp-apk.sh)
APP_STAMP = "assets/pebble-link.json"
MAX_APP_DIRECTORY = 1024 * 1024
# An app sent along for a preset; it is stamped in memory.
MAX_PRESET_APP = 16 * 1024 * 1024
# Such apps that wait for the phone at once
MAX_PRESETS = 8
# An app with a token in it (preset.py) goes when its installation ends, or after this time without one.
PRESET_TTL = 600
# An incoming packet wakes a dozing phone, its own timers do not run. The app gives up on a silent
# link after 9 minutes (Link.kt), so this must stay below half of that.
PING_SECONDS = 240
PONG_SECONDS = 60
ACK_SECONDS = 30
PASS_ON_SECONDS = 5
PROBE_SECONDS = 10
# How long a command waits for a phone that is away, unless its caller asks for more.
REACH_SECONDS = 4
# How long one that is on its way to the phone waits for the ack: a phone slow to wake up still carries it out,
# and must not be reported as failed.
ANSWER_SECONDS = 60
ADB_SECONDS = 110
# The largest voice message is about 700 bytes.
# Seconds; aiohttp gives up after one and a half. The bridge answers no ping while the TV starts, and the watch waits 12 s for that.
POINTER_HEARTBEAT = 8
MAX_VOICE = 2048


def fingerprint(header: str) -> str:
    cert = x509.load_pem_x509_certificate(urllib.parse.unquote(header).encode())
    return hashlib.sha256(
        cert.public_key().public_bytes(Encoding.DER, PublicFormat.SubjectPublicKeyInfo)
    ).hexdigest()


class OneLine(logging.Formatter):
    """Also aiohttp's own errors: strangers and a container can cause many, with text of their choice."""

    def format(self, record):
        text = record.getMessage()
        if record.exc_info and record.exc_info[0]:
            kind, _, tb = record.exc_info
            at = traceback.extract_tb(tb)[-1:]
            text += f" [{kind.__name__}{''.join(f' at {Path(f.filename).name}:{f.lineno}' for f in at)}]"
        return text[:500].encode("unicode_escape").decode("ascii")


class Few:
    """Lines that others cause at will. Kept well under the unit's LogRateLimitBurst (default.nix), so that journald
    never drops the rest: connected, disconnected, adb."""

    LINES, SECONDS = 40, 30

    def __init__(self):
        self.since, self.count = 0, 0

    def __call__(self, text, *args):
        if self.room():
            log.info(text, *args)

    def filter(self, record):
        """On the log's handler: what aiohttp and asyncio report, such as a request that is no HTTP."""
        return record.name == log.name or self.room()

    def room(self):
        now = time.monotonic()
        if now - self.since > self.SECONDS:
            if self.count > self.LINES:
                log.info("... and %d more of these", self.count - self.LINES)
            self.since, self.count = now, 0
        self.count += 1
        return self.count <= self.LINES


def log_handler():
    handler = logging.StreamHandler()
    handler.setFormatter(OneLine())
    handler.addFilter(Few())
    return handler


async def read_object(request, limit):
    """The JSON object a control client sent. Whatever is wrong with it is the client's fault."""
    if (request.charset or "utf-8").lower() not in ("utf-8", "utf8"):
        raise web.HTTPBadRequest(text="JSON is UTF-8")
    data = bytearray()
    async for chunk in request.content.iter_chunked(1 << 16):
        data += chunk
        if len(data) > limit:
            raise web.HTTPRequestEntityTooLarge(max_size=limit, actual_size=len(data))
    try:
        body = json.loads(data)
    except (ValueError, RecursionError):
        raise web.HTTPBadRequest(text="no JSON")
    if not isinstance(body, dict):
        raise web.HTTPBadRequest(text="no JSON object")
    return body


class CallError(Exception):
    pass


class ClientLeft(Exception):
    """The control client closed its request before the answer."""


class Call:
    def __init__(self, cmd, args, timeout):
        self.id = secrets.token_hex(16)
        self.message = {"type": "call", "id": self.id, "cmd": cmd, "args": args, "timeout": timeout}
        self.cmd = cmd
        self.instance = None
        self.sent = None  # when it last went to the phone
        self.acked = asyncio.Event()
        self.events = asyncio.Queue()


class Blobs:
    def __init__(self, directory: Path):
        self.dir = directory
        self.dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        # Files of an earlier run have no owner any more.
        for f in self.dir.iterdir():
            f.unlink()
        self.meta = {}
        self.receiving = 0

    async def receive(self, request, direction):
        self.expire()
        if sum(m["size"] for m in self.meta.values()) + self.receiving * MAX_BLOB > 2 * MAX_BLOB:
            raise web.HTTPInsufficientStorage(text="too many files in transit")
        blob_id = secrets.token_hex(16)
        path = self.dir / blob_id
        digest, size = hashlib.sha256(), 0
        self.receiving += 1
        try:
            with open(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as f:
                async for chunk in request.content.iter_chunked(1 << 16):
                    size += len(chunk)
                    if size > MAX_BLOB:
                        raise web.HTTPRequestEntityTooLarge(max_size=MAX_BLOB, actual_size=size)
                    digest.update(chunk)
                    f.write(chunk)
        except BaseException:
            path.unlink(missing_ok=True)
            raise
        finally:
            self.receiving -= 1
        self.meta[blob_id] = {"direction": direction, "size": size, "time": time.monotonic()}
        return {"id": blob_id, "size": size, "sha256": digest.hexdigest()}

    def path(self, blob_id, direction):
        self.expire()
        if self.meta.get(blob_id, {}).get("direction") != direction:
            raise web.HTTPNotFound(text="no such file")
        return self.dir / blob_id

    def remove(self, blob_id):
        self.meta.pop(blob_id, None)
        (self.dir / blob_id).unlink(missing_ok=True)

    def preset(self, source, *values):
        """A copy of the app with address and token in it."""
        self.expire()
        if sum("ttl" in m for m in self.meta.values()) >= MAX_PRESETS:
            raise web.HTTPInsufficientStorage(text="too many apps with a preset wait for the phone")
        blob_id = secrets.token_hex(16)
        path = self.dir / blob_id
        try:
            preset.stamp(source, path, *values)
            data = path.read_bytes()
        except BaseException:
            path.unlink(missing_ok=True)
            raise
        self.meta[blob_id] = {"direction": "to-phone", "size": len(data), "time": time.monotonic(), "ttl": PRESET_TTL}
        return {"id": blob_id, "size": len(data), "sha256": hashlib.sha256(data).hexdigest()}

    def expire(self):
        for blob_id in [b for b, m in self.meta.items() if time.monotonic() - m["time"] > m.get("ttl", BLOB_TTL)]:
            self.remove(blob_id)


class Server:
    def __init__(self, state: Path, host: str, adb_socket: Path | None = None, voice_socket: Path | None = None, pointer_socket: Path | None = None, pointer_token: Path | None = None, presets: dict | None = None):
        self.host = host
        self.presets = presets or {}
        self.adb_socket = adb_socket
        # What the phone may talk to beside this daemon: name -> socket, path there, headers
        token = {"Authorization": "Bearer " + pointer_token.read_text().strip()} if pointer_token else {}
        self.passed_on = {"voice": (voice_socket, "/v1/watch", {}), "pointer": (pointer_socket, "/v1/pointer", token)}
        # The bridge is on another machine: without a heartbeat a dead path would only show when TCP gives up
        self.heartbeats = {"pointer": POINTER_HEARTBEAT}
        self.passing = {}
        self.adb_file = state / "adb.json"
        self.adb_task = None
        self.devices_file = state / "devices.json"
        self.devices = json.loads(self.devices_file.read_text()) if self.devices_file.exists() else {}
        self.pending = {}
        # The hash of a token that one phone was given on a way of its own (its device manager): {"sha256", "until"}
        self.expected_file = state / "expected.json"
        self.expected = json.loads(self.expected_file.read_text()) if self.expected_file.exists() else None
        self.blobs = Blobs(state / "blobs")
        self.state = state
        self.running = None
        self.status_file = state / "last-status.json"
        self.checking = None
        self.socket = None
        self.fpr = None
        self.hello = None
        self.connected = asyncio.Condition()
        self.calls = {}
        self.callers = {}  # task -> its request
        self.writes, self.reads = asyncio.Semaphore(MAX_WRITES), asyncio.Semaphore(MAX_READS)
        self.log_stranger, self.log_call = Few(), Few()
        self.pong = asyncio.Event()

    def save(self):
        self.store(self.devices_file, self.devices)

    @staticmethod
    def store(path, value):
        tmp = path.with_suffix(".tmp")
        tmp.touch(mode=0o600)
        tmp.write_text(json.dumps(value))
        tmp.replace(path)

    # --- phone side

    def authenticate(self, request):
        header = request.headers.get("X-Client-Cert", "")
        try:
            fpr = fingerprint(header)
        except Exception:  # anybody can send one, and an odd one raises more than ValueError (InvalidVersion)
            raise web.HTTPForbidden(text="no client certificate")
        if fpr not in self.devices:
            if fpr not in self.pending:
                self.log_stranger("unknown key %s", fpr)
            before = self.pending.pop(fpr, {})
            self.pending[fpr] = {"address": request.headers.get("X-Real-IP", ""), "seen": int(time.time()), "proof": self.proof(request) or before.get("proof")}
            if len(self.pending) > MAX_PENDING:
                # Strangers can fill the list; the phone that is waited for stays on it.
                del self.pending[next((f for f in self.pending if not self.holds(f)), next(iter(self.pending)))]
            raise web.HTTPForbidden(text="key not approved")
        return fpr

    def proof(self, request):
        """The hash of the token an unknown key came with. TLS has proven the key in the same connection."""
        token = request.headers.get("X-Enroll-Token")
        return hashlib.sha256(token.encode("utf-8", "replace")).hexdigest() if token else None

    def holds(self, fpr):
        """Whether this pending key came with the token that is expected now."""
        proof = self.pending[fpr]["proof"]
        if proof is None or self.expected is None or time.time() > self.expected["until"]:
            return False
        return secrets.compare_digest(proof, self.expected["sha256"])

    def listed(self):
        """The pending keys. The token is for one phone: with two that have it, none is proven."""
        holders = [f for f in self.pending if self.holds(f)]
        return {f: {"address": p["address"], "seen": p["seen"], "proven": holders == [f]} for f, p in self.pending.items()}

    async def phone_link(self, request):
        fpr = self.authenticate(request)
        ws = web.WebSocketResponse(max_msg_size=8 << 20)
        await ws.prepare(request)
        ws["transport"] = request.transport
        try:
            first = await asyncio.wait_for(ws.receive(), 30)
            hello = json.loads(first.data) if first.type == WSMsgType.TEXT else {}
        except (TimeoutError, ValueError):
            hello = {}
        if hello.get("type") != "hello" or hello.get("protocol") != 1:
            await ws.close(code=4000, message=b"bad hello")
            return ws
        if fpr not in self.devices:  # revoked while we waited
            await ws.close(code=4003, message=b"revoked")
            return ws
        old, self.socket = self.socket, ws
        self.fpr, self.hello = fpr, hello
        self.devices[fpr]["lastSeen"] = int(time.time())
        self.save()
        log.info("connected: %.80r %.80r", self.devices[fpr]["name"], str(hello.get("phone", {}).get("version")))
        if old is not None:
            # Not awaited: the old socket is usually dead and its close would block.
            asyncio.create_task(old.close(code=4001, message=b"replaced"))
        async with self.connected:
            self.connected.notify_all()
        pinger = asyncio.create_task(self.ping(ws))
        try:
            await self.resend(ws)
            async for msg in ws:
                if msg.type == WSMsgType.TEXT:
                    if fpr in self.devices:
                        now, last = int(time.time()), self.devices[fpr].get("lastSeen", 0)  # none after another approve
                        self.devices[fpr]["lastSeen"] = now
                        if now // 60 != last // 60:  # a stop of this service runs no `finally`
                            self.save()
                    self.incoming(json.loads(msg.data))
        except (ValueError, KeyError, ConnectionError) as e:
            log.warning("link dropped: %r", e)
        finally:
            pinger.cancel()
            if self.socket is ws:
                self.socket = None
                log.info("disconnected")
            self.save()  # lastSeen: its last message, a dead link can end much later
        return ws

    async def resend(self, ws):
        """A call the phone may have missed goes out again under its id; the app runs an id once."""
        for call in list(self.calls.values()):
            if call.instance in (None, self.hello["instance"]):
                await self.deliver(call, ws)
            else:
                # Another app process: whether the call took effect is unknown, so it is not repeated.
                call.events.put_nowait({"type": "restarted"})
                call.acked.set()

    async def deliver(self, call, ws):
        call.instance = self.hello["instance"]
        call.sent = asyncio.get_running_loop().time()
        with contextlib.suppress(ConnectionError):
            await ws.send_json(call.message)

    def incoming(self, msg):
        kind = msg.get("type")
        if kind == "pong":
            self.pong.set()
        elif kind == "adb":
            if self.adb_task is None or self.adb_task.done():
                self.adb_task = asyncio.create_task(self.adb(msg))
        elif kind in ("ack", "progress", "result"):
            call = self.calls.get(msg.get("id"))
            if call is not None:
                call.acked.set()
                if kind != "ack":
                    call.events.put_nowait(msg)

    async def adb(self, msg):
        """The phone is reachable for adb. This process has no network: another service (adb_recover.py) dials."""
        try:
            async with asyncio.timeout(ADB_SECONDS):
                reader, writer = await asyncio.open_unix_connection(self.adb_socket)
                try:
                    writer.write(json.dumps({k: msg.get(k) for k in ("addresses", "port", "nonce")}).encode() + b"\n")
                    await writer.drain()
                    result = json.loads(await reader.readline())
                finally:
                    writer.close()
        except (OSError, TypeError, ValueError) as e:
            result = {"ok": False, "text": f"adb service: {type(e).__name__}", "time": int(time.time())}
        log.info("adb: %s", result["text"])
        self.adb_file.write_text(json.dumps(result))
        # On the current link: the phone may have reconnected meanwhile.
        if self.socket is not None:
            with contextlib.suppress(ConnectionError):
                await self.socket.send_json({"type": "adb-done", "nonce": msg.get("nonce"), "ok": result["ok"], "text": result["text"]})

    async def ping(self, ws):
        while True:
            await asyncio.sleep(PING_SECONDS)
            await self.probe(ws, PONG_SECONDS)

    async def probe(self, ws, seconds):
        self.pong.clear()
        try:
            await ws.send_json({"type": "ping"})
            await asyncio.wait_for(self.pong.wait(), seconds)
            return True
        except (TimeoutError, ConnectionError):
            log.info("no answer to a ping, dropping the link")
            # A close handshake would wait for the dead peer.
            if (transport := ws.get("transport")) is not None:
                transport.abort()
            return False

    async def check(self, ws, seconds):
        """A dead socket looks open until something is unanswered."""
        if not await self.probe(ws, seconds) and self.socket is ws:
            self.socket = None

    async def phone_pass_on(self, request):
        """One conversation of the watch: messages go through as they are, either end closing closes both."""
        fpr = self.authenticate(request)
        name = request.path.rsplit("/", 1)[1]
        socket, path, headers = self.passed_on[name]
        if socket is None:
            raise web.HTTPNotFound(text=f"no {name} here")
        async with ClientSession(connector=UnixConnector(str(socket)), timeout=ClientTimeout(total=None, connect=PASS_ON_SECONDS)) as http:
            try:
                there = await asyncio.wait_for(
                    http.ws_connect(f"http://{name}{path}", headers={"X-Device": fpr, **headers}, max_msg_size=MAX_VOICE,
                                    heartbeat=self.heartbeats.get(name)), PASS_ON_SECONDS
                )
            except (ClientError, OSError, TimeoutError) as e:
                log.warning("%s: %s", name, type(e).__name__)
                raise web.HTTPServiceUnavailable(text=f"{name} does not answer")
            async with there:
                here = web.WebSocketResponse(max_msg_size=MAX_VOICE)
                await here.prepare(request)
                here["transport"] = request.transport
                self.passing.setdefault(fpr, set()).add(here)
                log.info("%s: open", name)

                async def copy(source, target):
                    async for msg in source:
                        if msg.type != WSMsgType.BINARY:
                            return
                        await target.send_bytes(msg.data)

                ways = [asyncio.create_task(copy(here, there)), asyncio.create_task(copy(there, here))]
                try:
                    if fpr in self.devices:  # not revoked while we connected
                        await asyncio.wait(ways, return_when=asyncio.FIRST_COMPLETED)
                finally:
                    for way in ways:
                        way.cancel()
                    await asyncio.gather(*ways, return_exceptions=True)
                    self.passing[fpr].discard(here)
                    log.info("%s: closed", name)
                    with contextlib.suppress(ConnectionError):
                        await here.close()
                return here

    async def phone_get_blob(self, request):
        self.authenticate(request)
        return web.FileResponse(self.blobs.path(request.match_info["id"], "to-phone"))

    async def phone_put_blob(self, request):
        self.authenticate(request)
        return web.json_response(await self.blobs.receive(request, "from-phone"))

    # --- control side

    async def call(self, cmd, args, timeout, wait, answer):
        """Yields progress messages, then one result."""
        if not self.devices:
            raise CallError("no phone approved yet: pebblectl devices, then pebblectl approve")
        if cmd == "app.update":
            self.check_app(args.get("blob"))
        call = Call(cmd, args, timeout)
        deadline = asyncio.get_running_loop().time() + wait
        self.calls[call.id] = call
        maybe = "" if cmd == "status" else "; it may still carry this out"
        try:
            while not call.acked.is_set():
                if call.sent:
                    deadline = max(deadline, call.sent + answer)
                remaining = deadline - asyncio.get_running_loop().time()
                if self.socket is None:
                    try:
                        async with self.connected:
                            await asyncio.wait_for(
                                self.connected.wait_for(lambda: self.socket is not None), max(remaining, 0.01)
                            )
                    except TimeoutError:
                        if self.socket is None:
                            raise CallError(f"the phone is not connected ({self.last_seen()})" + (maybe if call.sent else ""))
                ws = self.socket
                if ws is not None and call.instance is None:
                    await self.deliver(call, ws)
                now = asyncio.get_running_loop().time()
                if call.sent:
                    deadline = max(deadline, call.sent + answer)
                patience = min(max(deadline - now, 0.01), ACK_SECONDS)
                try:
                    await asyncio.wait_for(call.acked.wait(), patience)
                except TimeoutError:
                    if ws is not None and self.socket is ws and (self.checking is None or self.checking.done()):
                        # Not awaited, and an impatient caller does not cut a slow phone's link earlier.
                        self.checking = asyncio.create_task(self.check(ws, ACK_SECONDS - patience + PROBE_SECONDS))
                    # Sent again meanwhile, after a reconnect: that one has its own time.
                    if asyncio.get_running_loop().time() >= max(deadline, (call.sent or 0) + answer):
                        raise CallError("the phone does not answer" + maybe)
            end = asyncio.get_running_loop().time() + timeout
            while True:
                try:
                    event = await asyncio.wait_for(call.events.get(), max(end - asyncio.get_running_loop().time(), 0.01))
                except TimeoutError:
                    raise CallError(f"no result after {timeout} s; the phone may still be working on it")
                if event["type"] == "restarted":
                    if cmd == "app.update":
                        yield {"type": "result", "ok": True, "result": {"outcome": "restarted", "phone": self.hello["phone"]}}
                        return
                    raise CallError("the phone app restarted during the call; check the state before repeating it")
                if cmd == "status" and event["type"] == "result" and event["ok"]:
                    try:
                        self.store(self.status_file, {"time": int(time.time()), **event["result"]})
                    except OSError as e:
                        log.warning("last status not kept: %s", e)
                yield event
                if event["type"] == "result":
                    return
        finally:
            del self.calls[call.id]
            blob = args.get("blob")
            if isinstance(blob, dict) and isinstance(blob.get("id"), str) and "ttl" in self.blobs.meta.get(blob.get("id"), {}):
                self.blobs.remove(blob["id"])  # it carries a token

    def check_app(self, blob):
        """Every person's app has the same id and signing key, so Android would put another one's over this one."""
        try:
            path = self.blobs.path(blob["id"], "to-phone")
            # ZipFile() reads the whole directory at once, and millions of empty files make it gigabytes. An APK
            # ends in a plain end record: no comment, no zip64.
            with open(path, "rb") as f:
                f.seek(-42, os.SEEK_END)
                end = f.read()
            if end[20:24] != b"PK\5\6" or end[40:] != b"\0\0" or end[:4] == b"PK\6\7":
                raise ValueError("no plain zip file")
            if int.from_bytes(end[32:36], "little") > MAX_APP_DIRECTORY:
                raise ValueError("too many files in it")
            with zipfile.ZipFile(path) as z:
                if z.namelist().count(APP_STAMP) != 1:
                    raise ValueError(f"not exactly one {APP_STAMP}")
                with z.open(APP_STAMP) as f:
                    host = json.loads(f.read(1 << 16))["host"]
        except web.HTTPNotFound:
            raise CallError("no such file")
        except Exception as e:  # a broken file raises whatever its compression does
            raise CallError(f"not an app of this link: {str(e)[:200] or type(e).__name__}")
        if host != self.host:
            raise CallError(f"this app belongs to {str(host)[:100]!r}, not to {self.host}: not sent to the phone")

    def last_seen(self):
        seen = max((d.get("lastSeen", 0) for d in self.devices.values()), default=0)
        return "never seen" if not seen else f"last seen {int(time.time()) - seen} s ago"

    async def control_call(self, request):
        if len(self.callers) >= MAX_CALLS:
            # One whose client was killed runs on until its time is up: it makes room.
            gone = next((t for t, r in self.callers.items() if r.transport is None or r.transport.is_closing()), None)
            if gone is None:
                raise web.HTTPServiceUnavailable(text=f"{MAX_CALLS} commands are running; wait for one of them")
            del self.callers[gone]
            gone.cancel()
        task = asyncio.current_task()
        self.callers[task] = request
        try:
            return await self.run_call(request)
        finally:
            self.callers.pop(task, None)

    async def run_call(self, request):
        body = await read_object(request, MAX_CALL)
        # It goes into the host's journal, and the client may be in a container.
        try:
            seconds = [float(body.get(k, d)) for k, d in (("timeout", 120), ("wait", REACH_SECONDS), ("answer", ANSWER_SECONDS))]
            assert all(map(math.isfinite, seconds)) and re.fullmatch(r"[a-z.-]{1,40}", body["cmd"]) and isinstance(body.get("args", {}), dict)
        except (AssertionError, KeyError, OverflowError, TypeError, ValueError):
            raise web.HTTPBadRequest(text="no such command")
        response = web.StreamResponse(headers={"Content-Type": "application/x-ndjson"})
        await response.prepare(request)

        async def send(obj):
            # Only this write: a connection error from anywhere else stays an error.
            try:
                await response.write(json.dumps(obj).encode() + b"\n")
            except ConnectionError as e:
                raise ClientLeft from e

        self.log_call("call %s", body["cmd"])
        events = self.call(body["cmd"], body.get("args", {}), *seconds)
        try:
            try:
                async with contextlib.aclosing(events):
                    async for event in events:
                        event.pop("id", None)
                        await send(event)
            except CallError as e:
                await send({"type": "result", "ok": False, "error": str(e)})
        except ClientLeft:
            self.log_call("call %s: the client left before the answer", body["cmd"])
        # Ended by aiohttp, which takes a closed connection quietly.
        return response

    def last_status(self):
        try:
            return json.loads(self.status_file.read_text())
        except (OSError, ValueError):
            return None

    async def control_devices(self, request):
        return web.json_response(
            {
                "connected": self.socket is not None,
                "key": self.fpr,
                "phone": self.hello and self.hello.get("phone"),
                "approved": self.devices,
                "pending": self.listed(),
                "lastStatus": self.last_status(),
            }
        )

    async def control_adb(self, request):
        return web.json_response(json.loads(self.adb_file.read_text()) if self.adb_file.exists() else None)

    @staticmethod
    async def read_key(request):
        body = await read_object(request, MAX_CALL)
        if not isinstance(body.get("key"), str):
            raise web.HTTPBadRequest(text="no key")
        return body

    async def control_expect(self, request):
        body = await read_object(request, MAX_CALL)
        if not isinstance(body.get("sha256"), str) or not re.fullmatch("[0-9a-f]{64}", body["sha256"]):
            raise web.HTTPBadRequest(text="no SHA-256")
        self.expected = {"sha256": body["sha256"], "until": int(time.time()) + EXPECT_SECONDS}
        self.store(self.expected_file, self.expected)
        return web.json_response({"until": self.expected["until"]})

    async def control_approve(self, request):
        body = await self.read_key(request)
        name = body.get("name", "phone")
        if not isinstance(name, str) or len(name) > MAX_NAME:
            raise web.HTTPBadRequest(text=f"a name has at most {MAX_NAME} characters")
        matches = [f for f in self.pending if f.startswith(body["key"])]
        # A whole key needs no pending entry: strangers can push it off that list.
        if re.fullmatch("[0-9a-f]{64}", body["key"]):
            matches = [body["key"]]
        if len(body["key"]) < 16 or len(matches) != 1:
            raise web.HTTPBadRequest(text="give at least 16 digits of a pending key, or all 64 of any")
        if matches[0] not in self.devices and len(self.devices) >= MAX_DEVICES:
            raise web.HTTPBadRequest(text=f"{MAX_DEVICES} keys are approved already; revoke one first")
        held = matches[0] in self.pending and self.holds(matches[0])
        self.pending.pop(matches[0], None)
        if held:
            # Good for one phone
            self.expected = None
            self.expected_file.unlink(missing_ok=True)
        self.devices[matches[0]] = {"name": name, "approved": int(time.time())}
        self.save()
        return web.json_response({"approved": matches[0]})

    async def control_revoke(self, request):
        body = await self.read_key(request)
        matches = [f for f in self.devices if f.startswith(body["key"])]
        if len(body["key"]) < 16 or len(matches) != 1:
            raise web.HTTPBadRequest(text="give at least 16 digits of an approved key")
        del self.devices[matches[0]]
        self.save()
        self.status_file.unlink(missing_ok=True)
        # Cut, not closed: a close waits for a peer that does not read, and it may be the one being shut out.
        ours = [self.socket] if self.fpr == matches[0] and self.socket is not None else []
        for ws in [*self.passing.get(matches[0], ()), *ours]:
            if (transport := ws.get("transport")) is not None:
                transport.abort()
        return web.json_response({"revoked": matches[0]})

    def document(self, request):
        path = self.state / f"{request.match_info['name']}.json"
        return path, json.loads(path.read_text()) if path.exists() else {}

    @contextlib.asynccontextmanager
    async def one_of(self, few):
        """Megabytes per request, so only a few at once."""
        if few.locked():
            raise web.HTTPServiceUnavailable(text="too many of these at once; try again")
        async with few:
            try:
                yield
            except BaseException:
                gc.collect()  # an aborted request keeps its megabytes in a cycle
                raise

    async def control_get_document(self, request):
        """declared: the last `pebblectl apply`. private: what must not be in the public file (declared.py)."""
        async with self.one_of(self.reads):
            response = web.json_response(self.document(request)[1])
            await response.prepare(request)
            await response.write_eof()  # here, or it would be sent after the slot is free
        return response

    async def control_put_document(self, request):
        async with self.one_of(self.writes):
            body = await read_object(request, MAX_JSON)
        if not isinstance(body.get("presets", {}), dict):
            raise web.HTTPBadRequest(text="presets: {name: {...}} expected")
        path, old = self.document(request)
        if path.name == "private.json" and (unknown := set(body.get("presets", {})) - set(self.presets)):
            raise web.HTTPBadRequest(text=f"no preset {sorted(unknown)} on this host; it has {sorted(self.presets)}")
        if path.name == "declared.json":
            if body.get("revision", 0) != old.get("revision", 0):
                raise web.HTTPConflict(text="another apply ran meanwhile; run pebblectl plan")
            body["revision"] = old.get("revision", 0) + 1
        self.store(path, body)
        return web.json_response({"revision": body.get("revision")})

    async def control_lock(self, request):
        """One apply, reapply or key press at a time. Held as long as the client keeps this request open."""
        if self.running:
            raise web.HTTPConflict(text=f"{self.running} is running")
        self.running = request.query.get("what", "another command")
        try:
            response = web.StreamResponse()
            await response.prepare(request)
            await response.write(b"locked\n")
            while request.transport is not None and not request.transport.is_closing():
                await asyncio.sleep(0.1)
        finally:
            self.running = None
        return response

    async def control_put_blob(self, request):
        return web.json_response(await self.blobs.receive(request, "to-phone"))

    async def control_preset(self, request):
        async with self.one_of(self.writes):
            return await self.make_preset(request)

    async def make_preset(self, request):
        """An app with its address and token, ready for the phone; the client only learns the hashes. ?hash: keep no file.

        Which app: the host's own. An uploaded one could send the token anywhere, so the body is not even read,
        unless the preset names no app (`pbw = null` in default.nix): then the client's build is the body.
        """
        name = request.match_info["name"]
        if name not in self.presets:
            raise web.HTTPBadRequest(text=f"no preset {name} on this host; it has {sorted(self.presets)}")
        p, path = self.presets[name], self.state / "private.json"
        private = json.loads(path.read_text()) if path.exists() else {}
        rows = private.get("presets", {}).get(name, {}).get("favourites", [])
        if "pbw" in p:
            source = Path(p["pbw"])
        else:
            data = bytearray()
            async for chunk in request.content.iter_chunked(1 << 16):
                data += chunk
                if len(data) > MAX_PRESET_APP:
                    raise web.HTTPRequestEntityTooLarge(max_size=MAX_PRESET_APP, actual_size=len(data))
            if not data:
                raise web.HTTPBadRequest(text=f"preset {name}: the app's file is gone: build the declaration again and apply it")
            source = io.BytesIO(data)
        try:
            digest = hashlib.sha256(source.read_bytes() if "pbw" in p else data).hexdigest()
            blob = self.blobs.preset(source, p["url"], p["token"], rows)
        except (OSError, ValueError, zipfile.BadZipFile) as e:
            raise web.HTTPBadRequest(text=f"preset {name}: {e}")
        if "hash" in request.query:
            self.blobs.remove(blob["id"])
        return web.json_response({**blob, "source": digest})

    async def control_get_blob(self, request):
        """Once: health data and screenshots do not stay here after they were fetched."""
        blob_id = request.match_info["id"]
        with open(self.blobs.path(blob_id, "from-phone"), "rb") as f:
            response = web.StreamResponse()
            response.content_length = os.fstat(f.fileno()).st_size
            await response.prepare(request)
            while chunk := f.read(1 << 16):
                await response.write(chunk)
        await response.write_eof()
        self.blobs.remove(blob_id)
        return response


def read_presets(path):
    """{name: {"url": ..., "pbw": ...}} from the file, each token from the service's credentials. No pbw: any build."""
    if path is None:
        return {}
    credentials = Path(os.environ["CREDENTIALS_DIRECTORY"])
    return {k: {**v, "token": (credentials / f"preset-{k}").read_text().strip()} for k, v in json.loads(path.read_text()).items()}


def ready():
    """Tells systemd (Type=notify) that both sockets listen."""
    if path := os.environ.get("NOTIFY_SOCKET"):
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as s:
            s.connect("\0" + path[1:] if path[0] == "@" else path)
            s.sendall(b"READY=1")


async def serve(args):
    server = Server(args.state, args.host, args.adb_socket, args.voice_socket, args.pointer_socket, args.pointer_token, read_presets(args.presets))
    phone = web.Application(client_max_size=MAX_BLOB)
    phone.add_routes(
        [
            web.get("/v1/link", server.phone_link),
            web.get("/v1/voice", server.phone_pass_on),
            web.get("/v1/pointer", server.phone_pass_on),
            web.get("/v1/blob/{id:[0-9a-f]{32}}", server.phone_get_blob),
            web.post("/v1/blob", server.phone_put_blob),
        ]
    )
    control = web.Application(client_max_size=MAX_JSON)
    control.add_routes(
        [
            web.post("/call", server.control_call),
            web.get("/devices", server.control_devices),
            web.get("/adb", server.control_adb),
            web.post("/approve", server.control_approve),
            web.post("/expect", server.control_expect),
            web.post("/revoke", server.control_revoke),
            web.get("/{name:declared|private}", server.control_get_document),
            web.put("/{name:declared|private}", server.control_put_document),
            web.post("/lock", server.control_lock),
            web.post("/blob", server.control_put_blob),
            web.post("/preset/{name:[a-z0-9-]+}", server.control_preset),
            web.get("/blob/{id:[0-9a-f]{32}}", server.control_get_blob),
        ]
    )
    runners = []
    # No control client compresses, and unpacking happens before anything here can count the bytes.
    for app, path, unpack in ((phone, args.phone_socket, True), (control, args.control_socket, False)):
        runner = web.AppRunner(app, access_log=None, shutdown_timeout=2, auto_decompress=unpack)
        runners.append(runner)
        await runner.setup()
        path.unlink(missing_ok=True)
        await web.UnixSite(runner, str(path)).start()
        # The directories decide who gets this far (default.nix).
        path.chmod(0o666)
    ready()
    try:
        while True:
            await asyncio.sleep(600)
            server.blobs.expire()
    finally:
        for runner in runners:
            await runner.cleanup()


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--state", type=Path, required=True)
    p.add_argument("--host", required=True, help="this server's name, as the phone app has it")
    p.add_argument("--phone-socket", type=Path, required=True)
    p.add_argument("--control-socket", type=Path, required=True)
    p.add_argument("--adb-socket", type=Path, help="where reports for adb_recover.py go")
    p.add_argument("--presets", type=Path, help="JSON: apps with the address they get along with a token (preset.py)")
    p.add_argument("--voice-socket", type=Path, help="the voice assistant's (../../voice-sophon/watch.py)")
    p.add_argument("--pointer-socket", type=Path, help="the TV pointer's (../../tv-remote/pointer/tv_pointer.py)")
    p.add_argument("--pointer-token", type=Path, help="file with the token it asks for")
    handler = log_handler()
    logging.basicConfig(level=logging.INFO, handlers=[handler])
    asyncio.run(serve(p.parse_args()))


if __name__ == "__main__":
    main()
