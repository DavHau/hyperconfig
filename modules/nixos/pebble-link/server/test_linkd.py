"""The daemon with a fake phone on its phone socket and the real pebblectl on the other."""

import asyncio
import functools
import contextlib
import datetime
import hashlib
import io
import ipaddress
import json
import logging
import socket
import ssl
import sys
import tempfile
import tracemalloc
import unittest
import unittest.mock
import urllib.parse
import warnings
import zipfile
import zlib
from pathlib import Path

import aiohttp
import aiohttp.web
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID

import adb_recover
import pebble_linkd as linkd

HERE = Path(__file__).parent
HANGS = 300  # s: only a hang takes that long, on any host
LIMIT = aiohttp.ClientWSTimeout(ws_receive=HANGS)


def certificate():
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "t")])
    now = datetime.datetime.now(datetime.UTC)
    cert = (
        x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
        .serial_number(1).not_valid_before(now).not_valid_after(now + datetime.timedelta(days=1)).sign(key, hashes.SHA256())
    )
    return urllib.parse.quote(cert.public_bytes(serialization.Encoding.PEM).decode())


class LinkTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        d = Path(self.tmp.name)
        self.control = d / "c"
        # The debug mode of these tests warns about what a busy host makes slow
        asyncio.get_running_loop().slow_callback_duration = HANGS
        self.start(d)
        async with asyncio.timeout(HANGS):
            while not self.control.exists():
                self.assertFalse(self.task.done(), "the daemon ended")
                await asyncio.sleep(0.01)
        self.http = aiohttp.ClientSession(connector=aiohttp.UnixConnector(str(d / "p")))
        self.cert = certificate()

    def start(self, d):
        (d / "token").write_text("secret\n")
        # What passes messages on has all the time it needs, but for the test of the heartbeat itself
        patient = {"PASS_ON_SECONDS": HANGS, "POINTER_HEARTBEAT": HANGS}
        if self._testMethodName == "test_a_dead_way_to_the_tv_ends_the_pointer":
            del patient["POINTER_HEARTBEAT"]
        patch = unittest.mock.patch.multiple(linkd, **patient)
        patch.start()
        self.addCleanup(patch.stop)

        class Args:
            state, phone_socket, control_socket, adb_socket = d, d / "p", d / "c", d / "a"
            voice_socket, pointer_socket, pointer_token = d / "v", d / "tv", d / "token"
            host = "watch.example"
            presets = d / "presets.json"

        Args.presets.write_text(json.dumps({"home": {"url": "https://home.example", "pbw": str(d / "home.pbw")}, "any": {"url": "https://any.example"}}))
        (d / "preset-any").write_text("dd.ee.ff\n")
        (d / "preset-home").write_text("aa.bb.cc\n")
        credentials = unittest.mock.patch.dict("os.environ", {"CREDENTIALS_DIRECTORY": str(d)})
        credentials.start()
        self.addCleanup(credentials.stop)
        self.task = asyncio.create_task(linkd.serve(Args))

    async def asyncTearDown(self):
        await self.http.close()
        self.task.cancel()
        await asyncio.gather(self.task, return_exceptions=True)
        self.tmp.cleanup()

    async def ctl(self, *args, wait=HANGS):
        """wait None: pebblectl's own limit, which a busy host can exceed."""
        p = await asyncio.create_subprocess_exec(
            sys.executable, str(HERE / "pebblectl.py"), *(["--wait", str(wait)] if wait else []), *args, env={"PEBBLE_LINK_SOCKET": str(self.control)},
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
        )
        out, err = await asyncio.wait_for(p.communicate(), 2 * HANGS)
        return p.returncode, (json.loads(out) if out else None), err.decode()

    async def logged(self, logs, text):
        async with asyncio.timeout(HANGS):
            while not any(text in r.getMessage() for r in logs.records):
                await asyncio.sleep(0.01)

    def headers(self, cert=None):
        return {"X-Client-Cert": self.cert if cert is None else cert}

    async def phone(self, instance="one"):
        ws = await self.http.ws_connect("http://x/v1/link", headers=self.headers(), timeout=LIMIT)
        await ws.send_json({"type": "hello", "protocol": 1, "instance": instance, "phone": {"version": "1"}})
        return ws

    async def approve(self):
        with self.assertRaises(aiohttp.WSServerHandshakeError) as e:
            await self.phone()
        self.assertEqual(e.exception.status, 403)
        _, devices, _ = await self.ctl("devices")
        (key,) = devices["pending"]
        code, _, err = await self.ctl("approve", key[:15])
        self.assertEqual(code, 1, err)
        self.assertEqual((await self.ctl("approve", key[:16]))[0], 0)
        return key

    async def test_only_approved_keys(self):
        for cert in ("", "junk", certificate()):
            async with self.http.get("http://x/v1/blob/" + "0" * 32, headers=self.headers(cert)) as r:
                self.assertEqual(r.status, 403)
            async with self.http.post("http://x/v1/blob", data=b"x", headers=self.headers(cert)) as r:
                self.assertEqual(r.status, 403)
        self.cert = certificate()
        with self.assertRaises(aiohttp.WSServerHandshakeError):
            await self.phone()
        _, devices, _ = await self.ctl("devices")
        self.assertEqual(len(devices["pending"]), 2)
        key = linkd.fingerprint(self.cert)
        self.assertEqual((await self.ctl("approve", key))[0], 0)
        ws = await self.phone()
        self.assertEqual((await self.ctl("revoke", key))[0], 0)
        self.assertIn((await ws.receive()).type, (aiohttp.WSMsgType.CLOSED, aiohttp.WSMsgType.ERROR))
        with self.assertRaises(aiohttp.WSServerHandshakeError):
            await self.phone()

    async def test_an_odd_certificate_is_no_traceback(self):
        der = ssl.PEM_cert_to_DER_cert(urllib.parse.unquote(self.cert))
        version = bytes.fromhex("a003020102")  # v3
        self.assertEqual(der.count(version), 1)
        odd = urllib.parse.quote(ssl.DER_cert_to_PEM_cert(der.replace(version, bytes.fromhex("a003020106"))))
        with self.assertNoLogs():
            async with self.http.get("http://x/v1/blob/" + "0" * 32, headers=self.headers(odd)) as r:
                self.assertEqual(r.status, 403)

    async def test_strangers_leave_few_lines(self):
        with self.assertLogs("pebble-link") as logs:
            for _ in range(linkd.Few.LINES + 5):
                async with self.http.get("http://x/v1/blob/" + "0" * 32, headers=self.headers(certificate())) as r:
                    self.assertEqual(r.status, 403)
            self.cert = certificate()
            self.assertEqual((await self.ctl("approve", linkd.fingerprint(self.cert)))[0], 0)
            await self.phone()
            await self.logged(logs, "connected: ")
        self.assertEqual(sum("unknown key" in x for x in logs.output), linkd.Few.LINES)

    async def test_only_so_many_calls_at_once(self):
        async with asyncio.timeout(HANGS):
            await self.approve()
            control = aiohttp.ClientSession(connector=aiohttp.UnixConnector(str(self.control)))
            self.addAsyncCleanup(control.close)
            ws = await self.phone()
            body = {"cmd": "health.export", "timeout": 2 * HANGS}
            running = []
            for _ in range(linkd.MAX_CALLS):
                running.append(await control.post("http://x/call", json=body))
                await ws.send_json({"type": "ack", "id": (await ws.receive_json())["id"]})
            async with control.post("http://x/call", json=body) as r:
                self.assertEqual((r.status, "wait for one" in await r.text()), (503, True))
            # a client that was killed makes room, once the daemon has noticed
            running.pop().close()
            async with asyncio.timeout(HANGS):
                while (r := await control.post("http://x/call", json=body)).status == 503:
                    await asyncio.sleep(0.01)
            self.assertEqual(r.status, 200)
            # and its slot is not free twice
            async with control.post("http://x/call", json=body) as again:
                self.assertEqual(again.status, 503)
            for r in (*running, r):
                r.close()

    def test_other_loggers_leave_few_lines(self):
        (few,) = linkd.log_handler().filters
        record = lambda name: logging.LogRecord(name, 40, "f", 1, "x", (), None)
        self.assertEqual(sum(few.filter(record("aiohttp.server")) for _ in range(500)), few.LINES)
        self.assertTrue(few.filter(record("pebble-link")))
        # aiohttp's, calls and strangers, and room for the daemon's own under the unit's limit
        self.assertLessEqual(3 * (few.LINES + 1), 200 - 50)

    def test_the_daemon_logs_that_way(self):
        def serve(_):
            raise RuntimeError("line\nforged")

        root = logging.getLogger()
        with unittest.mock.patch.object(root, "handlers", []), unittest.mock.patch.object(linkd, "serve", serve), \
                unittest.mock.patch.object(sys, "argv", ["linkd", "--state", "/x", "--host", "x", "--phone-socket", "/p", "--control-socket", "/c"]):
            with self.assertRaises(RuntimeError):
                linkd.main()
            (handler,) = root.handlers
        self.assertIsInstance(handler.formatter, linkd.OneLine)
        self.assertIsInstance(handler.filters[0], linkd.Few)

    def test_every_log_record_is_one_short_line(self):
        try:
            raise LookupError("x\n" * 9000)
        except LookupError:
            text = linkd.OneLine().format(logging.LogRecord("a", 40, "f", 1, "Error from %s", ("a\nb",), sys.exc_info()))
        self.assertRegex(text, r"^Error from a\\nb \[LookupError at test_linkd.py:\d+\]$")
        self.assertLessEqual(len(linkd.OneLine().format(logging.LogRecord("a", 40, "f", 1, "x" * 9000, (), None))), 500)

    async def test_workout_correct_sends_only_what_is_asked(self):
        await self.approve()
        ws = await self.phone()

        async def sent(*args):
            asking = asyncio.create_task(self.ctl("workout-correct", "1000", *args))
            call = await ws.receive_json()
            while call["type"] != "call":
                call = await ws.receive_json()
            await ws.send_json({"type": "result", "id": call["id"], "ok": True, "result": {}})
            self.assertEqual((await asking)[0], 0)
            return call["args"]

        self.assertEqual(await sent("--estimate-calories"), {"start": 1000, "apply": False, "estimateCalories": True})
        self.assertEqual(await sent("--active-kcal", "0", "--apply"), {"start": 1000, "apply": True, "activeKcal": 0})
        self.assertEqual(await sent("--end", "2000"), {"start": 1000, "apply": False, "end": 2000, "pauses": []})
        self.assertEqual(await sent("--pause", "1100", "1200"), {"start": 1000, "apply": False, "pauses": [{"start": 1100, "end": 1200}]})
        code, _, err = await self.ctl("workout-correct", "1000", "--apply")
        self.assertEqual(code, 1)
        self.assertIn("nothing to change", err)
        code, _, err = await self.ctl("workout-correct", "1000", "--active-kcal", "5", "--estimate-calories")
        self.assertEqual(code, 2)

    async def test_voice(self):
        seen, over, flooded = [], asyncio.Event(), asyncio.Event()

        async def assistant(request):
            seen.append(request.headers["X-Device"])
            self.assertNotIn("Authorization", request.headers, "the TV's token")
            ws = aiohttp.web.WebSocketResponse()
            await ws.prepare(request)
            async for msg in ws:
                if msg.data == b"bye":
                    break
                if msg.data == b"flood":  # until the client's side is full
                    with contextlib.suppress(ConnectionError):
                        while True:
                            try:
                                await asyncio.wait_for(ws.send_bytes(bytes(2000)), 0.5)
                            except TimeoutError:
                                flooded.set()
                                await asyncio.sleep(3600)
                await ws.send_bytes(msg.data[::-1])
            over.set()
            return ws

        # A server that closes instead of cutting waits for the peer: here longer than the test does
        response = unittest.mock.patch.object(linkd.web, "WebSocketResponse", functools.partial(aiohttp.web.WebSocketResponse, timeout=10 * HANGS))
        response.start()
        self.addCleanup(response.stop)
        voice = lambda: self.http.ws_connect("http://x/v1/voice", headers={**self.headers(), "X-Device": "f" * 64}, timeout=LIMIT)
        with self.assertRaises(aiohttp.WSServerHandshakeError) as e:
            await voice()
        self.assertEqual(e.exception.status, 403)
        key = await self.approve()
        with self.assertRaises(aiohttp.WSServerHandshakeError) as e:
            await voice()
        self.assertEqual(e.exception.status, 503)

        app = aiohttp.web.Application()
        app.router.add_get("/v1/watch", assistant)
        runner = aiohttp.web.AppRunner(app, shutdown_timeout=0.1)
        await runner.setup()
        self.addAsyncCleanup(runner.cleanup)
        await aiohttp.web.UnixSite(runner, str(Path(self.tmp.name) / "v")).start()

        # Next to the link, which goes on working
        link = await self.phone()
        ws = await voice()
        await ws.send_bytes(b"\1abc")
        self.assertEqual((await ws.receive()).data, b"cba\1")
        self.assertEqual(seen, [key], "the approved key, not what the client claims")
        self.assertFalse(link.closed)
        await ws.send_bytes(b"bye")
        self.assertIn((await ws.receive()).type, (aiohttp.WSMsgType.CLOSE, aiohttp.WSMsgType.CLOSED))
        # The phone goes: so does the assistant's end
        over.clear()
        ws = await voice()
        await ws.close()
        await asyncio.wait_for(over.wait(), HANGS)
        # Too large: closed
        over.clear()
        ws = await voice()
        await ws.send_bytes(b"x" * 3000)
        self.assertEqual((await ws.receive()).type, aiohttp.WSMsgType.CLOSE)
        await asyncio.wait_for(over.wait(), HANGS)
        # Revoked: cut at once on the assistant's side too, and a client that does not read cannot hold it up
        over.clear()
        ws, deaf = await voice(), await voice()
        deaf._response.connection.transport.pause_reading()
        await deaf.send_bytes(b"flood")
        await asyncio.wait_for(flooded.wait(), HANGS)
        self.assertEqual((await asyncio.wait_for(self.ctl("revoke", key), HANGS))[0], 0)
        await asyncio.wait_for(over.wait(), HANGS)
        self.assertIn((await ws.receive()).type, (aiohttp.WSMsgType.CLOSED, aiohttp.WSMsgType.ERROR, aiohttp.WSMsgType.CLOSE))

    async def test_pointer(self):
        """Like the voice assistant, on its own socket; the watch's voice never lands on the TV or the other way round."""

        async def tv(request):
            self.assertEqual(request.headers["Authorization"], "Bearer secret")
            ws = aiohttp.web.WebSocketResponse()
            await ws.prepare(request)
            async for msg in ws:
                await ws.send_bytes(b"tv" + msg.data)
            return ws

        pointer = lambda: self.http.ws_connect("http://x/v1/pointer", headers=self.headers(), timeout=LIMIT)
        with self.assertRaises(aiohttp.WSServerHandshakeError) as e:
            await pointer()
        self.assertEqual(e.exception.status, 403)
        key = await self.approve()
        app = aiohttp.web.Application()
        app.router.add_get("/v1/pointer", tv)
        runner = aiohttp.web.AppRunner(app)
        await runner.setup()
        self.addAsyncCleanup(runner.cleanup)
        await aiohttp.web.UnixSite(runner, str(Path(self.tmp.name) / "tv")).start()
        ws = await pointer()
        await ws.send_bytes(b"\1")
        self.assertEqual((await ws.receive()).data, b"tv\1")
        with self.assertRaises(aiohttp.WSServerHandshakeError) as e:
            await self.http.ws_connect("http://x/v1/voice", headers=self.headers())
        self.assertEqual(e.exception.status, 503)
        self.assertEqual((await self.ctl("revoke", key))[0], 0)
        self.assertIn((await ws.receive()).type, (aiohttp.WSMsgType.CLOSED, aiohttp.WSMsgType.ERROR))

    async def test_no_voice_and_no_pointer_here(self):
        """An instance without them says 404, which the app takes for: there is none."""
        with tempfile.TemporaryDirectory() as t:
            server = linkd.Server(Path(t), "watch.example")
            server.devices = {linkd.fingerprint(self.cert): {"name": "x"}}
            for name in ("voice", "pointer"):
                request = unittest.mock.Mock(headers=self.headers(), path=f"/v1/{name}")
                with self.assertRaises(aiohttp.web.HTTPNotFound):
                    await server.phone_pass_on(request)

    async def test_text_of_the_phone_is_harmless_in_a_terminal(self):
        await self.approve()
        ws = await self.phone()
        asking = asyncio.create_task(self.ctl("connect"))
        async with asyncio.timeout(HANGS):
            call = await ws.receive_json()
        for event in ({"type": "progress", "text": "a\x1b]0;x\x07b\x9bc"}, {"type": "result", "ok": False, "error": "d\x1b[2Je\rf \u202eg ü"}):
            await ws.send_json({"id": call["id"], **event})
        code, _, err = await asking
        self.assertEqual((code, err), (1, "a\\x1b]0;x\\x07b\\x9bc\nconnect: d\\x1b[2Je\\rf \\u202eg ü\n"))

    async def test_json_is_harmless_in_a_terminal_and_unchanged(self):
        await self.approve()
        ws = await self.phone()
        result = {"a": "\x1b[2J\x9b\x9d\x7f\u202e\U000e0001\n", "b": "ü ไทย 😀"}
        asking = asyncio.create_task(self.ctl("connect"))
        async with asyncio.timeout(HANGS):
            call = await ws.receive_json()
        shown = []
        loads = json.loads
        with unittest.mock.patch.object(json, "loads", lambda x, **k: shown.append(x) or loads(x, **k)):
            await ws.send_json({"id": call["id"], "type": "result", "ok": True, "result": result})
            self.assertEqual((await asking)[1], result)
        text = next(x.decode() for x in shown if isinstance(x, bytes) and x.startswith(b"{\n"))
        self.assertTrue(all(c.isprintable() or c == "\n" for c in text), ascii(text))
        self.assertIn("ü ไทย 😀", text)

    async def test_a_dead_way_to_the_tv_ends_the_pointer(self):
        """The far end keeps its socket open but answers nothing, not even a ping."""
        await self.approve()
        stuck = asyncio.Event()

        async def tv(request):
            ws = aiohttp.web.WebSocketResponse(autoping=False)
            await ws.prepare(request)
            await stuck.wait()
            return ws

        app = aiohttp.web.Application()
        app.router.add_get("/v1/pointer", tv)
        runner = aiohttp.web.AppRunner(app, shutdown_timeout=0.1)
        await runner.setup()
        self.addAsyncCleanup(runner.cleanup)
        self.addCleanup(stuck.set)
        await aiohttp.web.UnixSite(runner, str(Path(self.tmp.name) / "tv")).start()
        begun = asyncio.get_running_loop().time()
        ws = await self.http.ws_connect("http://x/v1/pointer", headers=self.headers(), timeout=LIMIT)
        msg = await ws.receive()
        self.assertGreater(asyncio.get_running_loop().time() - begun, 11, "a TV that starts slowly answers no ping either")
        self.assertIn(msg.type, (aiohttp.WSMsgType.CLOSED, aiohttp.WSMsgType.ERROR, aiohttp.WSMsgType.CLOSE))

    async def test_strangers_cannot_block_enrolment(self):
        mine = self.cert
        for _ in range(linkd.MAX_PENDING + 5):
            async with self.http.get("http://x/v1/blob/" + "0" * 32, headers=self.headers(certificate())) as r:
                self.assertEqual(r.status, 403)
        _, devices, _ = await self.ctl("devices")
        self.assertEqual(len(devices["pending"]), linkd.MAX_PENDING)
        self.assertEqual((await self.ctl("approve", linkd.fingerprint(mine)))[0], 0)
        await self.phone()

    async def test_the_expected_phone_is_proven(self):
        token = "ab" * 32

        async def knock(cert, token=None):
            headers = self.headers(cert) | ({"X-Enroll-Token": token} if token else {})
            async with self.http.get("http://x/v1/link", headers=headers) as r:
                self.assertEqual(r.status, 403, "a token opens nothing by itself")

        async def proven():
            return {k for k, p in (await self.ctl("devices"))[1]["pending"].items() if p["proven"]}

        await knock(self.cert, token)
        self.assertEqual(await proven(), set(), "nobody is expected yet")
        self.assertEqual((await self.ctl("expect", "short"))[0], 1)
        self.assertEqual((await self.ctl("expect", hashlib.sha256(token.encode()).hexdigest()))[0], 0)
        self.assertEqual(await proven(), {linkd.fingerprint(self.cert)}, "it may knock before `expect` is through")
        for wrong in (None, "", "cd" * 32, "\u00fc"):
            await knock(certificate(), wrong)
        self.assertEqual(await proven(), {linkd.fingerprint(self.cert)})
        await knock(self.cert, token)
        mine = linkd.fingerprint(self.cert)
        self.assertEqual(await proven(), {mine})
        for _ in range(linkd.MAX_PENDING + 5):
            await knock(certificate(), "cd" * 32)
        await knock(self.cert)
        self.assertEqual(await proven(), {mine}, "strangers do not push it off the list")
        second = certificate()
        await knock(second, token)
        self.assertEqual(await proven(), set(), "two have the token: nobody can say which is the phone")
        self.assertEqual((await self.ctl("approve", mine))[0], 0)
        await self.phone()
        self.assertIn(linkd.fingerprint(second), (await self.ctl("devices"))[1]["pending"])
        self.assertEqual(await proven(), set(), "the other one is not proven by that")
        await knock(certificate(), token)
        self.assertEqual(await proven(), set(), "good for one phone")

    async def test_an_expectation_ends(self):
        token = "ab" * 32
        await self.ctl("expect", hashlib.sha256(token.encode()).hexdigest())
        async with self.http.get("http://x/v1/link", headers=self.headers() | {"X-Enroll-Token": token}):
            pass

        async def proven():
            return [p["proven"] for p in (await self.ctl("devices"))[1]["pending"].values()]

        self.assertEqual(await proven(), [True])
        with unittest.mock.patch.object(linkd.time, "time", return_value=linkd.time.time() + linkd.EXPECT_SECONDS + 1):
            self.assertEqual(await proven(), [False], "came in time, but that is over")

    async def test_call_and_files(self):
        await self.approve()
        ws = await self.phone()
        pbw = Path(self.tmp.name) / "a.pbw"
        pbw.write_bytes(b"app")
        ctl = asyncio.create_task(self.ctl("install", str(pbw), "--network", "deny"))
        msg = await ws.receive_json()
        self.assertEqual((msg["cmd"], msg["args"]["network"]), ("app.install", False))
        url = "http://x/v1/blob/"
        async with self.http.get(url + msg["args"]["blob"]["id"], headers=self.headers()) as r:
            self.assertEqual(await r.read(), b"app")
        await ws.send_json({"type": "ack", "id": msg["id"]})
        await ws.send_json({"type": "progress", "id": msg["id"], "text": "half"})
        await ws.send_json({"type": "result", "id": msg["id"], "ok": True, "result": {"running": True}})
        self.assertEqual(await ctl, (0, {"running": True}, "half\n"))

        shot = Path(self.tmp.name) / "s.png"
        ctl = asyncio.create_task(self.ctl("screenshot", str(shot)))
        msg = await ws.receive_json()
        async with self.http.post("http://x/v1/blob", data=b"png", headers=self.headers()) as r:
            blob = await r.json()
        async with self.http.get(url + blob["id"], headers=self.headers()) as r:
            self.assertEqual(r.status, 404)  # what a phone sent is not readable from the phone side
        await ws.send_json({"type": "result", "id": msg["id"], "ok": True, "result": {"blob": blob}})
        self.assertEqual((await ctl)[0], 0)
        self.assertEqual(shot.read_bytes(), b"png")

    async def test_preset(self):
        await self.approve()
        control = aiohttp.ClientSession(connector=aiohttp.UnixConnector(str(self.control)))
        self.addAsyncCleanup(control.close)

        def app(script):
            data = io.BytesIO()
            with zipfile.ZipFile(data, "w") as z:
                z.writestr(zipfile.ZipInfo("pebble-js-app.js"), script)
            return data.getvalue()

        async def post(name):
            async with control.post("http://x/preset/" + name) as r:
                return r.status, await (r.json() if r.status == 200 else r.text())

        rows = [{"entity_id": "light.x", "name": 'K\u00fcche "1"'}]
        async with control.put("http://x/private", json={"presets": {"home": {"favourites": rows}}}) as r:
            self.assertEqual(r.status, 200)
        host = Path(self.tmp.name) / "home.pbw"
        host.write_bytes(app('var P = "@WATCH_PRESET@";'))
        status, blob = await post("home")
        self.assertEqual(status, 200)
        async with self.http.get("http://x/v1/blob/" + blob["id"], headers=self.headers()) as r:
            data = await r.read()
        self.assertEqual((hashlib.sha256(data).hexdigest(), len(data)), (blob["sha256"], blob["size"]))
        script = zipfile.ZipFile(io.BytesIO(data)).read("pebble-js-app.js").decode()
        self.assertEqual(json.loads(script.removeprefix("var P = ").removesuffix(";")), {"url": "https://home.example", "token": "aa.bb.cc", "favourites": rows})
        # Not for the side that asked, nor for a phone without a key
        async with control.get("http://x/blob/" + blob["id"]) as r:
            self.assertEqual(r.status, 404)
        async with self.http.get("http://x/v1/blob/" + blob["id"], headers=self.headers(certificate())) as r:
            self.assertEqual(r.status, 403)
        blobs = Path(self.tmp.name) / "blobs"
        self.assertEqual([f.stat().st_mode & 0o777 for f in blobs.iterdir()], [0o600])
        # Only the hash, which is the same every time; no file stays
        self.assertEqual(blob["source"], hashlib.sha256(host.read_bytes()).hexdigest())
        status, again = await post("home?hash")
        self.assertEqual((status, again["sha256"]), (200, blob["sha256"]))
        async with self.http.get("http://x/v1/blob/" + again["id"], headers=self.headers()) as r:
            self.assertEqual(r.status, 404)
        for name, data in (("other", None), ("home", app("nothing")), ("home", b"no zip"), ("home", None)):
            host.unlink(missing_ok=True) if data is None else host.write_bytes(data)
            status, text = await post(name)
            self.assertEqual(status, 400, text)
            self.assertNotIn("aa.bb.cc", text)
        self.assertEqual(len(list(blobs.iterdir())), 1)
        async with control.put("http://x/private", json={"presets": {"typo": {"favourites": rows}}}) as r:
            self.assertEqual(r.status, 400)
        # An uploaded app never gets the token
        async with control.post("http://x/blob?preset=home", data=app('var P = "@WATCH_PRESET@";')) as r:
            other = await r.json()
        async with self.http.get("http://x/v1/blob/" + other["id"], headers=self.headers()) as r:
            self.assertNotIn(b"aa.bb.cc", await r.read())
        (blobs / other["id"]).unlink()
        # Gone as soon as the installation has ended
        ws = await self.phone()
        call = asyncio.create_task(control.post("http://x/call", json={"cmd": "app.install", "args": {"blob": blob}}))
        msg = await ws.receive_json()
        await ws.send_json({"type": "ack", "id": msg["id"]})
        self.assertEqual(len(list(blobs.iterdir())), 1)
        await ws.send_json({"type": "result", "id": msg["id"], "ok": True, "result": {}})
        self.assertIn('"ok": true', await (await call).text())
        self.assertEqual(list(blobs.iterdir()), [])

    async def test_preset_for_any_build(self):
        """A preset without an app of the host stamps the build that comes along; the others never do."""
        await self.approve()
        control = aiohttp.ClientSession(connector=aiohttp.UnixConnector(str(self.control)))
        self.addAsyncCleanup(control.close)

        def app(note):
            data = io.BytesIO()
            with zipfile.ZipFile(data, "w") as z:
                z.writestr(zipfile.ZipInfo("pebble-js-app.js"), f'var P = "@WATCH_PRESET@"; // {note}')
            return data.getvalue()

        async def script(name, body):
            async with control.post("http://x/preset/" + name, data=body) as r:
                if r.status != 200:
                    return r.status, await r.text()
                blob = await r.json()
            async with self.http.get("http://x/v1/blob/" + blob["id"], headers=self.headers()) as r:
                return blob, zipfile.ZipFile(io.BytesIO(await r.read())).read("pebble-js-app.js").decode()

        mine = app("mine")
        blob, text = await script("any", mine)
        self.assertEqual(blob["source"], hashlib.sha256(mine).hexdigest())
        self.assertIn("dd.ee.ff", text)
        self.assertIn("// mine", text)
        # The host's app is taken where the host names one, whatever comes along
        (Path(self.tmp.name) / "home.pbw").write_bytes(app("host"))
        blob, text = await script("home", mine)
        self.assertIn("// host", text)
        self.assertNotIn("// mine", text)
        with unittest.mock.patch.object(linkd, "MAX_PRESET_APP", 1000):
            for body, status in ((None, 400), (b"no zip", 400), (b"x" * 1001, 413)):
                got, text = await script("any", body)
                self.assertEqual(got, status, text)
                self.assertNotIn("dd.ee.ff", text)

    async def test_no_app_of_another_host(self):
        """update-app with another person's app: refused here, the phone never hears of it."""
        async with asyncio.timeout(HANGS):
            await self.approve()
            ws = await self.phone()
            file = Path(self.tmp.name) / "x.apk"

            def app(*stamps):
                with zipfile.ZipFile(file, "w") as z, warnings.catch_warnings(action="ignore"):
                    z.writestr("classes.dex", "x")
                    for s in stamps:
                        z.writestr("assets/pebble-link.json", s)

            own, other = (json.dumps({"host": h, "port": 443}) for h in ("watch.example", "watch-roman.example"))
            for stamps, reason in (((other,), "belongs to 'watch-roman.example'"), ((own, other), "not exactly one"), ((), "not exactly one"),
                                   (("[]",), "not an app"), (("{}",), "not an app"), (("no json",), "not an app")):
                app(*stamps)
                code, _, err = await self.ctl("update-app", str(file))
                self.assertEqual(code, 1, stamps)
                self.assertIn(reason, err)
            # Files that break the reader: no zip, a comment, a corrupt stream, a directory of 2 MB
            broken = [b"no zip", b"x" * 100]
            app(own)
            broken.append(file.read_bytes()[:-2] + b"\1\0x")
            with zipfile.ZipFile(file, "w", zipfile.ZIP_DEFLATED) as z:
                z.writestr("assets/pebble-link.json", own * 50)
            data = bytearray(file.read_bytes())
            data[30 + len("assets/pebble-link.json")] = 0xFF
            broken.append(bytes(data))
            with zipfile.ZipFile(file, "w") as z:
                z.writestr("assets/pebble-link.json", own)
                for i in range(20000):
                    z.writestr(f"{i:060}", "")
            broken.append(file.read_bytes())
            reasons = []
            for data in broken:
                file.write_bytes(data)
                code, _, err = await self.ctl("update-app", str(file))
                self.assertEqual(code, 1)
                self.assertIn("app.update: not an app of this link: ", err)
                reasons.append(err)
            self.assertIn("no plain zip", reasons[2])
            self.assertIn("too many files", reasons[4])
            # The next call is the first the phone sees: its own app
            app(own)
            asking = asyncio.create_task(self.ctl("update-app", str(file)))
            call = await ws.receive_json()
            while call["type"] != "call":
                call = await ws.receive_json()
            self.assertEqual(call["cmd"], "app.update")
            async with self.http.get("http://x/v1/blob/" + call["args"]["blob"]["id"], headers=self.headers()) as r:
                self.assertEqual(await r.read(), file.read_bytes())
            await ws.send_json({"type": "result", "id": call["id"], "ok": True, "result": {"outcome": "installed"}})
            self.assertEqual((await asking)[0], 0)

    async def test_a_client_that_means_harm(self):
        """The control socket of a space: no bomb, no pile of files, nothing of its own in the journal."""
        control = aiohttp.ClientSession(connector=aiohttp.UnixConnector(str(self.control)))
        self.addAsyncCleanup(control.close)
        good = io.BytesIO()

        size = 8 * linkd.preset.MAX_UNPACKED + 0x123457  # bytes that stand nowhere else in the file

        def bomb(claimed):
            data = io.BytesIO()
            with zipfile.ZipFile(data, "w", zipfile.ZIP_BZIP2) as z:
                z.writestr("pebble-js-app.js", '"@WATCH_PRESET@"')
                z.writestr("big", bytes(size))
            # the size as it stands in both headers
            assert data.getvalue().count(size.to_bytes(4, "little")) == 2
            return data.getvalue().replace(size.to_bytes(4, "little"), (claimed or size).to_bytes(4, "little"))

        with zipfile.ZipFile(good, "w") as z:
            z.writestr("pebble-js-app.js", '"@WATCH_PRESET@"')
        for claimed in (None, 1):
            body = bomb(claimed)
            self.assertEqual(zipfile.ZipFile(io.BytesIO(body)).getinfo("big").file_size, claimed or size)
            tracemalloc.start()
            async with control.post("http://x/preset/any", data=body) as r:
                text = await r.text()
            peak = tracemalloc.get_traced_memory()[1]
            tracemalloc.stop()
            self.assertEqual(r.status, 400, text)
            self.assertLess(peak, 4 * linkd.preset.MAX_UNPACKED)
        answers = []
        for _ in range(linkd.MAX_PRESETS + 2):
            async with control.post("http://x/preset/any", data=good.getvalue()) as r:
                answers.append(r.status)
        self.assertEqual(answers, [200] * linkd.MAX_PRESETS + [507] * 2)
        self.assertEqual(len(list((Path(self.tmp.name) / "blobs").iterdir())), linkd.MAX_PRESETS)
        with self.assertNoLogs("pebble-link"):
            for body in (*({"cmd": c} for c in ("status\nforged line", "x" * 41, "", None, 1)), [], "status", {},
                         {"cmd": "status", "timeout": "x\ny"}, {"cmd": "status", "answer": "x"}, {"cmd": "status", "args": []},
                         {"cmd": "status", "wait": float("nan")}, {"cmd": "status", "timeout": float("inf")}):
                async with control.post("http://x/call", json=body) as r:
                    self.assertEqual(r.status, 400, body)
            async with control.post("http://x/call", data=b" " * (linkd.MAX_JSON + 1)) as r:
                self.assertEqual(r.status, 413)
            status_call, too_long = json.dumps({"cmd": "status"}).encode(), json.dumps({"cmd": "status", "args": {"x": "x" * (1 << 16)}}).encode()
            plain = "application/json"
            for path in ("call", "approve", "revoke"):
                for status, data, kind in ((400, status_call, plain + "; charset=" + "x" * 7000), (400, b"[" * 60_000, plain), (400, b"\xff", plain),
                                           (400, b"{}", plain), (400, b'{"key": 1}', plain), (413, too_long, plain),
                                           (400, b'{"cmd": "status", "timeout": 1' + b"0" * 400 + b"}", plain)):
                    async with control.post("http://x/" + path, data=data, headers={"Content-Type": kind}) as r:
                        self.assertEqual(r.status, status, (path, data[:40], kind[:40]))
            for data in (b'{"presets": 5}', b'{"presets": [{}]}'):
                async with control.put("http://x/private", data=data) as r:
                    self.assertEqual(r.status, 400, data)
            # it would unpack to far more than it is
            async with control.post("http://x/call", data=zlib.compress(status_call), headers={"Content-Encoding": "deflate"}) as r:
                self.assertEqual(r.status, 400)
        # documents that never end
        async def endless():
            yield b"{"
            await asyncio.sleep(3600)

        held = [asyncio.create_task(control.put("http://x/private", data=endless())) for _ in range(linkd.MAX_WRITES)]
        async with asyncio.timeout(HANGS):
            while (r := await control.put("http://x/private", json={})).status == 200:
                await asyncio.sleep(0.01)
            self.assertEqual(r.status, 503)
            async with control.post("http://x/preset/any", data=good.getvalue()) as r:
                self.assertEqual(r.status, 503)
            collect = unittest.mock.patch.object(linkd.gc, "collect")
            collected = collect.start()
            self.addCleanup(collect.stop)
            for task in held:
                task.cancel()
            while (r := await control.put("http://x/private", json={})).status == 503:
                await asyncio.sleep(0.01)
            self.assertEqual(r.status, 200)
            self.assertGreaterEqual(collected.call_count, len(held))
        # nested deeply, a document stays as large as it is
        nested = b'{"health": ' + b"[" * 900 + b"]" * 900 + b"}"
        async with control.put("http://x/private", data=nested) as r:
            self.assertEqual(r.status, 200)
        self.assertLess((Path(self.tmp.name) / "private.json").stat().st_size, 2 * len(nested))
        # answers that nobody reads
        async with control.put("http://x/private", json={"health": "x" * 3_000_000}) as r:
            self.assertEqual(r.status, 200)
        unread = []
        for _ in range(linkd.MAX_READS):
            reader, writer = await asyncio.open_unix_connection(str(self.control), limit=1024)
            self.addCleanup(writer.close)
            writer.write(b"GET /private HTTP/1.1\r\nHost: x\r\n\r\n")
            self.assertIn(b"200", await reader.readline())
            unread.append(writer)
        async with control.get("http://x/private") as r:
            self.assertEqual(r.status, 503)
        for writer in unread:
            writer.close()
        async with asyncio.timeout(HANGS):
            while (r := await control.get("http://x/private")).status == 503:
                await asyncio.sleep(0.01)
            self.assertEqual(len((await r.json())["health"]), 3_000_000)
        async with control.put("http://x/private", json={}) as r:
            self.assertEqual(r.status, 200)
        key = await self.approve()
        async with asyncio.timeout(HANGS):
            with self.assertNoLogs("aiohttp"):
                async with control.post("http://x/call", json={"cmd": "notify", "wait": 0, "args": {"blob": {"id": []}}}) as r:
                    self.assertIn("not connected", await r.text())
        for i in range(1, linkd.MAX_DEVICES + 1):
            async with control.post("http://x/approve", json={"key": f"{i:064x}", "name": "n" * linkd.MAX_NAME}) as r:
                self.assertEqual(r.status, 200 if i < linkd.MAX_DEVICES else 400, i)
        async with control.post("http://x/approve", json={"key": key, "name": "n" * (linkd.MAX_NAME + 1)}) as r:
            self.assertEqual(r.status, 400)
        # a full list still takes a new name for a key that is on it
        async with control.post("http://x/approve", json={"key": key, "name": "x\nforged"}) as r:
            self.assertEqual(r.status, 200)
        with self.assertLogs("pebble-link") as logs:
            await self.phone()
            while not any("connected" in x for x in logs.output):
                await asyncio.sleep(0.01)
        self.assertFalse([x for x in logs.output if "\n" in x])

    async def test_documents_and_lock(self):
        control = aiohttp.ClientSession(connector=aiohttp.UnixConnector(str(self.control)))
        self.addAsyncCleanup(control.close)
        for revision, status in ((0, 200), (0, 409), (1, 200)):
            async with control.put("http://x/declared", json={"revision": revision}) as r:
                self.assertEqual(r.status, status)
        self.assertEqual((await self.ctl("private"))[1], {})
        good = Path(self.tmp.name) / "private-in.json"
        good.write_text(json.dumps({"health": {"heightMm": 1}}))
        self.assertEqual((await self.ctl("private", str(good)))[1], {"health": 1})
        self.assertEqual((Path(self.tmp.name) / "private.json").stat().st_mode & 0o777, 0o600)
        async with control.post("http://x/lock?what=first") as held:
            self.assertEqual(held.status, 200)
            async with control.post("http://x/lock") as r:
                self.assertEqual((r.status, await r.text()), (409, "first is running"))
            self.assertEqual((await self.ctl("reapply"))[1], {"skipped": "first is running"})
            held.close()
        async with asyncio.timeout(HANGS):  # or the lock outlives its owner
            while True:
                async with control.post("http://x/lock") as r:
                    if r.status == 200:
                        r.close()
                        break
                await asyncio.sleep(0.1)

    async def test_press_reports_what_the_watch_says(self):
        await self.approve()
        ws = await self.phone()
        for answer, code, text in (("00", 0, ""), ("01", 1, "busy"), ("02", 1, "invalid"), (None, 0, "")):
            ctl = asyncio.create_task(self.ctl("press", "back"))
            msg = await ws.receive_json()
            self.assertEqual(msg["args"]["send"], ["0007f00d00000100500064"])
            replies = [f"0002f00d00{answer}"] if answer else []
            await ws.send_json({"type": "result", "id": msg["id"], "ok": True, "result": {"replies": replies}})
            if code == 0:
                msg = await ws.receive_json()
                await ws.send_json({"type": "result", "id": msg["id"], "ok": True, "result": {"watches": [{"state": "connected", "runningApp": "x"}]}})
            got, out, err = await ctl
            self.assertEqual(got, code, err)
            self.assertIn(text, err)
            if code == 0:
                self.assertEqual((out["confirmed"], "note" in out), (answer == "00", answer is None))
        for bad in (["back", "--hold", "5000"], ["back", "select"], ["back", "--times", "99"]):
            self.assertEqual((await self.ctl("press", *bad))[0], 2)

    async def test_reconnect_repeats_the_call_once_per_app_process(self):
        await self.approve()
        ws = await self.phone()
        ctl = asyncio.create_task(self.ctl("apps"))
        first = await ws.receive_json()
        await ws.close()
        ws = await self.phone()
        self.assertEqual((await ws.receive_json())["id"], first["id"])
        await ws.send_json({"type": "result", "id": first["id"], "ok": True, "result": []})
        self.assertEqual((await ctl)[:2], (0, []))

        ctl = asyncio.create_task(self.ctl("apps"))
        await ws.receive_json()
        await ws.close()
        ws = await self.phone(instance="two")
        code, _, err = await ctl
        self.assertEqual(code, 1)
        self.assertIn("restarted", err)

    async def test_says_at_once_that_the_phone_is_away(self):
        await self.approve()
        waits, call = [], linkd.Server.call

        def spy(server, cmd, args, timeout, wait, answer):
            waits.append((cmd, wait, answer))
            return call(server, cmd, args, timeout, 0.1, 0.1)  # how long it is: not this test's time

        with unittest.mock.patch.object(linkd.Server, "call", spy):
            code, out, err = await self.ctl("status", wait=None)
            self.assertEqual((code, out), (1, {"connected": False, "linkOpen": False, "lastSeen": None, "lastStatus": None}))
            self.assertIn("not connected", err)
            self.assertEqual(waits, [], "answered without asking the phone")
            code, out, err = await self.ctl("apps", wait=None)
            self.assertEqual((code, out, waits), (1, None, [("apps", linkd.REACH_SECONDS, linkd.ANSWER_SECONDS)]))
            self.assertIn("not connected (never seen)", err)

        ws = await self.phone()
        now = {"phone": {"versionCode": 3}, "watches": [{"state": "connected", "battery": 50}]}
        ctl = asyncio.create_task(self.ctl("status"))
        await ws.send_json({"type": "result", "id": (await ws.receive_json())["id"], "ok": True, "result": now})
        self.assertEqual((await ctl)[:2], (0, {"connected": True, **now}))

        # A link that looks open, and nobody there
        with self.assertLogs(level="INFO") as logs:
            probe = unittest.mock.patch.object(linkd, "PROBE_SECONDS", HANGS)  # it would cut the link before we do
            probe.start()
            self.addCleanup(probe.stop)
            with unittest.mock.patch.object(linkd.Server, "call", spy):
                code, out, err = await self.ctl("status", wait=None)
            self.assertEqual((code, out["connected"], out["linkOpen"]), (1, False, True))
            self.assertEqual(err, "status: the phone does not answer\n")
            self.assertEqual(waits[1:], [("status", linkd.REACH_SECONDS, linkd.REACH_SECONDS)])
            await ws.close()
            await self.logged(logs, "disconnected")
        code, out, _ = await self.ctl("status", wait=None)
        self.assertEqual((code, out["connected"]), (1, False))
        self.assertGreaterEqual(out["lastSeenSecondsAgo"], 0)
        self.assertEqual({k: v for k, v in out["lastStatus"].items() if k != "time"}, now)
        self.assertNotIn("watches", out, "a script would take the old state for the present one")

        (Path(self.tmp.name) / "last-status.json").write_text("")  # a power cut
        self.assertIsNone((await self.ctl("status", wait=None))[1]["lastStatus"])

    async def test_last_seen_is_the_last_message(self):
        key = await self.approve()
        ws = await self.phone()
        ctl = asyncio.create_task(self.ctl("status"))
        msg = await ws.receive_json()
        times = lambda: self.ctl("devices")
        with unittest.mock.patch.object(linkd.time, "time", lambda: 5000):
            await ws.send_json({"type": "result", "id": msg["id"], "ok": True, "result": {}})
            await ctl
        self.assertEqual((await times())[1]["approved"][key]["lastSeen"], 5000)
        on_disk = json.loads((Path(self.tmp.name) / "devices.json").read_text())
        self.assertEqual(on_disk[key]["lastSeen"], 5000, "a stop of the service would lose it")
        with self.assertLogs(level="INFO") as logs:
            await ws.close()
            await self.logged(logs, "disconnected")
        self.assertEqual((await times())[1]["approved"][key]["lastSeen"], 5000, "not when the link was given up")

        # Approved again, as for another name, while connected: the link and its next message survive that
        ws = await self.phone()
        ctl = asyncio.create_task(self.ctl("status"))
        msg = await ws.receive_json()
        self.assertEqual((await self.ctl("approve", key, "--name", "new"))[0], 0)
        await ws.send_json({"type": "result", "id": msg["id"], "ok": True, "result": {}})
        self.assertEqual((await ctl)[0], 0)
        self.assertFalse(ws.closed)
        self.assertGreater((await times())[1]["approved"][key]["lastSeen"], 5000)
        self.assertEqual((await self.ctl("revoke", key))[0], 0)
        code, _, err = await self.ctl("status", wait=None)
        self.assertEqual(code, 1)
        self.assertIn("pebblectl approve", err)
        self.assertIsNone((await times())[1]["lastStatus"], "of a phone that is no longer ours")

    async def test_a_slow_phone_is_not_a_failed_command(self):
        """It would carry out what we called failed. Its ack is late here by a whole round: we asked whether it lives."""
        await self.approve()
        ws = await self.phone()
        call = linkd.Server.call
        short = unittest.mock.patch.object(linkd.Server, "call", lambda self, cmd, args, timeout, wait, answer: call(self, cmd, args, timeout, 0.1, answer))
        short.start()
        self.addCleanup(short.stop)
        with unittest.mock.patch.multiple(linkd, ACK_SECONDS=0.1, PROBE_SECONDS=HANGS, ANSWER_SECONDS=HANGS):
            ctl = asyncio.create_task(self.ctl("notify", "a", "b", wait=None))
            msg = await ws.receive_json()
            self.assertEqual(await ws.receive_json(), {"type": "ping"})
            await ws.send_json({"type": "result", "id": msg["id"], "ok": True, "result": {}})
            self.assertEqual((await ctl)[0], 0)
        with unittest.mock.patch.multiple(linkd, ACK_SECONDS=0.1, PROBE_SECONDS=HANGS, ANSWER_SECONDS=0.3):
            _, _, err = await self.ctl("notify", "a", "b", wait=None)
        self.assertIn("does not answer; it may still carry this out", err)

    async def test_time_to_answer_starts_with_every_delivery(self):
        """In simulated steps: the first link was dead, the phone gets the call again after 45 s and acks 20 s later."""
        server = linkd.Server(Path(self.tmp.name) / "s", None)
        server.devices = {"f": {"name": "x"}}
        server.hello = {"instance": "one", "phone": {}}
        now, late = [1000.0], []

        class Link(dict):
            async def send_json(self, msg):
                late.append((now[0], msg["type"]))

        async def step(event, seconds):
            """asyncio.wait_for in simulated time."""
            event.close()
            now[0] += seconds
            if now[0] >= 1045 and len([x for x in late if x[1] == "call"]) == 1:
                await server.resend(server.socket)
            if now[0] >= 1065:
                call, = server.calls.values()
                call.acked.set()
                call.events.put_nowait({"type": "result", "ok": True, "result": {}})
                return call.events.get_nowait() if event.__name__ == "get" else None
            raise TimeoutError

        server.socket = Link()
        loop = unittest.mock.Mock(time=lambda: now[0])
        with unittest.mock.patch.object(server, "check", lambda *_: asyncio.sleep(0)), \
                unittest.mock.patch.object(linkd.asyncio, "get_running_loop", lambda: loop), \
                unittest.mock.patch.object(linkd.asyncio, "wait_for", step):
            events = [e async for e in server.call("notify", {}, 120, 4, 60)]
        self.assertTrue(events[-1]["ok"])
        self.assertGreater(now[0], 1060)

    async def test_waits_for_the_phone(self):
        await self.approve()
        with self.assertLogs(level="INFO") as logs:
            ctl = asyncio.create_task(self.ctl("status"))
            await self.logged(logs, "call status")
        ws = await self.phone()
        msg = await ws.receive_json()
        await ws.send_json({"type": "result", "id": msg["id"], "ok": False, "error": "no watch"})
        code, _, err = await ctl
        self.assertEqual((code, err), (1, "status: no watch\n"))

    async def test_a_client_that_leaves_early_is_one_line(self):
        await self.approve()

        async def leave():
            _, writer = await asyncio.open_unix_connection(str(self.control))
            body = b'{"cmd": "status", "wait": %d}' % HANGS
            writer.write(b"POST /call HTTP/1.1\r\nHost: x\r\nContent-Length: %d\r\n\r\n" % len(body) + body)
            await writer.drain()
            await self.logged(logs, "call status")
            writer.close()
            await writer.wait_closed()

        with self.assertLogs(level="INFO") as logs:
            await leave()
            ws = await self.phone()
            msg = await ws.receive_json()
            await ws.send_json({"type": "result", "id": msg["id"], "ok": True, "result": {}})
            await self.logged(logs, "left")
            await asyncio.sleep(0.1)
        self.assertEqual([r.getMessage() for r in logs.records if r.exc_info or r.levelname != "INFO"], [])
        self.assertEqual(sum("left" in r.getMessage() for r in logs.records), 1)

        # A connection error that is not the client's keeps its traceback
        async def broken(*_):
            raise ConnectionResetError("not the client")
            yield

        with unittest.mock.patch.object(linkd.Server, "call", broken), self.assertLogs(level="ERROR") as logs:
            self.assertEqual((await self.ctl("status"))[0], 1)
        self.assertTrue(logs.records[0].exc_info)

    async def test_adb_report(self):
        await self.approve()
        ws = await self.phone()
        report = {"type": "adb", "addresses": ["10.0.0.1"], "port": 40000, "nonce": "0" * 32}

        await ws.send_json({**report, "extra": "x"})
        self.assertFalse((await ws.receive_json())["ok"])  # nobody listens

        async def service(reader, writer):
            self.assertEqual(json.loads(await reader.readline()), {k: report[k] for k in ("addresses", "port", "nonce")})
            writer.write(b'{"ok": true, "text": "open", "time": 1}\n')
            writer.close()

        async with await asyncio.start_unix_server(service, Path(self.tmp.name) / "a"):
            await ws.send_json(report)
            answer = await ws.receive_json()
        self.assertEqual(answer, {"type": "adb-done", "nonce": "0" * 32, "ok": True, "text": "open"})
        ctl = asyncio.create_task(self.ctl("adb-recovery", "on"))
        msg = await ws.receive_json()
        self.assertEqual((msg["cmd"], msg["args"]), ("adb.recovery", {"enabled": True}))
        await ws.send_json({"type": "result", "id": msg["id"], "ok": True, "result": {"enabled": True}})
        self.assertEqual((await ctl)[1], {"phone": {"enabled": True}, "server": {"ok": True, "text": "open", "time": 1}})


class AdbReportTest(unittest.TestCase):
    nets = [ipaddress.ip_network("10.194.0.0/24"), ipaddress.ip_network("fd00::/64")]

    def check(self, **change):
        report = {"addresses": ["192.168.1.2", "10.194.0.201", "fd00::1"], "port": 40000, "nonce": "a" * 32, **change}
        return adb_recover.parse(json.dumps(report), self.nets)

    def test_only_known_networks(self):
        self.assertEqual(self.check(), (["10.194.0.201", "fd00::1"], 40000, "a" * 32))

    def test_junk(self):
        for change in (
            {"addresses": ["127.0.0.1"]}, {"addresses": ["8.8.8.8"]}, {"addresses": ["10.194.0.201;id"]}, {"addresses": ["fd00::1%-x"]},
            {"addresses": "10.194.0.201"}, {"addresses": [184680649]}, {"addresses": []}, {"addresses": ["10.194.0.201"] * 9},
            {"addresses": ["::ffff:10.194.0.201"]}, {"addresses": ["-s"]}, {"addresses": ["phone.example"]},
            {"port": "40000"}, {"port": 80}, {"port": 70000}, {"port": True}, {"port": 5555}, {"port": 4e4},
            {"nonce": ""}, {"nonce": "a" * 31 + "\n"}, {"nonce": None}, {"nonce": "A" * 32},
        ):
            with self.subTest(change), self.assertRaises(adb_recover.Refused):
                self.check(**change)
        for line in ("", "[]", "null", "{}", "{"):
            with self.subTest(line), self.assertRaises(adb_recover.Refused):
                adb_recover.parse(line, self.nets)

    def test_only_tls_reaches_adb(self):
        """An end that asks for the old signature gets none: adb does not see the question."""
        patient = unittest.mock.patch.object(adb_recover.TlsOnly, "SECONDS", HANGS)
        patient.start()
        self.addCleanup(patient.stop)
        for first, passed in ((b"STLS", True), (b"AUTH", False), (b"CNXN", False)):
            with self.subTest(first), socket.create_server(("127.0.0.1", 0)) as phone:
                phone.settimeout(HANGS)
                link = adb_recover.TlsOnly(*phone.getsockname())
                host, port = link.serial.split(":")
                with socket.create_connection((host, int(port)), HANGS) as adb:
                    hello = b"CNXN" + bytes(8) + b"\5\0\0\0" + bytes(8) + b"hello"
                    adb.sendall(hello)
                    far = phone.accept()[0]
                    with far:
                        self.assertEqual(adb_recover.read(far, 29), hello)
                        far.sendall(first + b"." * 20 + b"rest")
                        if passed:
                            self.assertEqual(adb_recover.read(adb, 28), first + b"." * 20 + b"rest")
                        else:
                            self.assertEqual(adb.recv(1), b"")
                    # One connection only, and nobody else can take the port over.
                    with socket.create_connection((host, int(port)), 1) as second, self.assertRaises(TimeoutError):
                        second.recv(1)
                    with self.assertRaises(OSError):
                        socket.create_server((host, int(port)))

    def test_tries_again_only_a_lost_login(self):
        nonce, yes, no = "a" * 32, "connected to x", "failed to connect to x"
        dump = f"SERVICE x\n    adb nonce: {nonce}\n{adb_recover.WHOLE}\n"
        for name, logins, tries, error in (
            ("offline", [(yes, "error: device offline", ""), (yes, "device", dump)], 2, "did not open"),
            ("lost after the login", [(yes, "device", "error: closed"), (yes, "device", "SERVICE x\nerror: closed"), (yes, "device", dump)], 3, "did not open"),
            ("adb too slow", [("", "", ""), (yes, "device", dump)], 2, "did not open"),
            ("never", [(yes, "device", "")] * adb_recover.LOGINS, adb_recover.LOGINS, "no lasting login"),
            ("another phone", [(yes, "device", dump.replace("a", "b"))], 1, "is not the phone"),
            ("another phone without the app", [(yes, "device", f"{adb_recover.WHOLE}\nNo services match: x")], 1, "is not the phone"),
            ("connection broke", [(no, "error: device not found", ""), (yes, "device", dump)], 2, "did not open"),
            ("key refused", [("", "error: device not found", "")], 1, "does not know this server's adb key"),
        ):
            with self.subTest(name):
                done, asked = [], []

                def adb(*args):
                    if args[0] == "connect":
                        done.append(logins[len(done)])
                        return done[-1][0]
                    if args[0] == "disconnect":
                        return ""
                    asked.append(args[2])
                    if "adb_allowed_connection_time" in args[-1]:
                        asked.append("expiry")
                        return "0\n"
                    return {"get-state": done[-1][1], "shell": done[-1][2]}.get(args[2], "")

                adb.key_refused = lambda: name == "key refused"
                phone = unittest.mock.Mock(tls=True, serial="x")
                with (
                    unittest.mock.patch.object(adb_recover, "reachable", return_value=True),
                    unittest.mock.patch.object(adb_recover, "TlsOnly", return_value=phone),
                    unittest.mock.patch.object(adb_recover, "until", return_value=""),
                    self.assertRaisesRegex(adb_recover.Refused, error),
                ):
                    adb_recover.recover(adb, ["127.0.0.1"], 40000, nonce)
                self.assertEqual(len(done), tries)
                # Nothing is changed on a phone that has not shown the nonce.
                self.assertEqual([x for x in asked if x in ("expiry", "tcpip")], ["expiry", "tcpip"] if error == "did not open" else [])

    def test_tells_a_refused_key_from_a_broken_connection(self):
        start = "12-29 00:01:04.803 1 2 E adb     : tls_connection.cpp:299 [client]: "
        for line, refused in (
            ("Post-handshake SSL_peek failed [SSLV3_ALERT_CERTIFICATE_UNKNOWN]", True),
            ("Handshake failed in SSL_accept/SSL_connect [TLSV1_CERTIFICATE_REQUIRED]", True),
            ("Handshake failed in SSL_accept/SSL_connect [invalid library (0)]", False),
            ("SSL_read failed [bytes_read=0, io_error=SSL_ERROR_SYSCALL: 'Success']", False),
        ):
            with self.subTest(line):
                self.assertEqual(adb_recover.REFUSED.search(start + line) is not None, refused)

    def test_finds_the_one_phone_to_pair(self):
        def offer(where, service="_adb-tls-pairing._tcp", name="adb-A-b"):
            return f"{name}\t{service}\t{where}"

        phone = offer("10.194.0.201:37000")
        others = [offer("10.194.0.201:40000", "_adb-tls-connect._tcp"), offer("8.8.8.8:37000"), offer("10.194.0.9:x"), offer("evil.example:37000"), "junk"]
        for lines, found in (
            ([phone, *others], "10.194.0.201:37000"),
            ([phone, offer("10.194.0.201:37000", name="again")], "10.194.0.201:37000"),
            ([phone, offer("10.194.0.66:37000")], None),
            (others, None),
        ):
            with self.subTest(lines), unittest.mock.patch.object(adb_recover, "until", lambda _, probe: probe()), unittest.mock.patch("time.sleep"):
                def adb(*args):
                    self.assertEqual(args, ("mdns", "services"))
                    return "\n".join(lines)

                if found:
                    self.assertEqual(adb_recover.find(adb, self.nets), found)
                else:
                    self.assertRaises(adb_recover.Refused, adb_recover.find, adb, self.nets)

    def test_a_signal_during_the_start_leaves_nothing(self):
        server = unittest.mock.Mock()
        with (
            tempfile.NamedTemporaryFile() as key,
            unittest.mock.patch.object(adb_recover.subprocess, "Popen", return_value=server),
            unittest.mock.patch.object(adb_recover, "until", side_effect=SystemExit(1)),
        ):
            adb = adb_recover.Adb("adb", key.name)
            self.assertRaises(SystemExit, adb.__enter__)
        server.terminate.assert_called_once()
        self.assertFalse(adb.home.exists())

    def test_pairing_code_stays_off_the_command_line(self):
        calls = []

        def adb(*args, **kw):
            calls.append((args, kw["text"]))
            return "Successfully paired to x [guid=y]"

        adb_recover.pair(adb, "10.194.0.201:37000", "012345")
        self.assertEqual(calls, [(("pair", "10.194.0.201:37000"), "012345\n")])

    def test_puts_the_stls_first(self):
        hello, tls = b"CNXN" + bytes(20), b"\x16\x03\x01\x00\x05hello"
        for sent in (tls, adb_recover.STLS + tls):
            with self.subTest(sent), socket.create_server(("127.0.0.1", 0)) as phone:
                phone.settimeout(HANGS)
                link = adb_recover.TlsOnly(*phone.getsockname())
                host, port = link.serial.split(":")
                with socket.create_connection((host, int(port)), HANGS) as adb:
                    adb.sendall(hello)
                    with phone.accept()[0] as far:
                        far.settimeout(HANGS)
                        self.assertEqual(adb_recover.read(far, 24), hello)
                        far.sendall(adb_recover.STLS)
                        self.assertEqual(adb_recover.read(adb, 24), adb_recover.STLS)
                        adb.sendall(sent)
                        adb.shutdown(socket.SHUT_WR)
                        self.assertEqual(adb_recover.read(far, 99), adb_recover.STLS + tls)


if __name__ == "__main__":
    unittest.main()
