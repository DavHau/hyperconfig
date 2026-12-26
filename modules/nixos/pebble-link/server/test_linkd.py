"""The daemon with a fake phone on its phone socket and the real pebblectl on the other."""

import asyncio
import datetime
import json
import sys
import tempfile
import unittest
import urllib.parse
from pathlib import Path

import aiohttp
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID

import pebble_linkd as linkd

HERE = Path(__file__).parent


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
        self.start(d)
        while not self.control.exists():
            await asyncio.sleep(0.01)
        self.http = aiohttp.ClientSession(connector=aiohttp.UnixConnector(str(d / "p")))
        self.cert = certificate()

    def start(self, d):
        class Args:
            state, phone_socket, control_socket = d, d / "p", d / "c"

        self.task = asyncio.create_task(linkd.serve(Args))

    async def asyncTearDown(self):
        await self.http.close()
        self.task.cancel()
        await asyncio.gather(self.task, return_exceptions=True)
        self.tmp.cleanup()

    async def ctl(self, *args):
        p = await asyncio.create_subprocess_exec(
            sys.executable, str(HERE / "pebblectl.py"), *args, env={"PEBBLE_LINK_SOCKET": str(self.control)},
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
        )
        out, err = await p.communicate()
        return p.returncode, (json.loads(out) if out else None), err.decode()

    def headers(self, cert=None):
        return {"X-Client-Cert": self.cert if cert is None else cert}

    async def phone(self, instance="one"):
        ws = await self.http.ws_connect("http://x/v1/link", headers=self.headers())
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
        self.assertEqual((await ws.receive()).type, aiohttp.WSMsgType.CLOSE)
        with self.assertRaises(aiohttp.WSServerHandshakeError):
            await self.phone()

    async def test_strangers_cannot_block_enrolment(self):
        mine = self.cert
        for _ in range(linkd.MAX_PENDING + 5):
            async with self.http.get("http://x/v1/blob/" + "0" * 32, headers=self.headers(certificate())) as r:
                self.assertEqual(r.status, 403)
        _, devices, _ = await self.ctl("devices")
        self.assertEqual(len(devices["pending"]), linkd.MAX_PENDING)
        self.assertEqual((await self.ctl("approve", linkd.fingerprint(mine)))[0], 0)
        await self.phone()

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
        for _ in range(50):
            async with control.post("http://x/lock") as r:
                if r.status == 200:
                    r.close()
                    break
            await asyncio.sleep(0.1)
        else:
            self.fail("the lock outlived its owner")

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

    async def test_waits_for_the_phone(self):
        await self.approve()
        ctl = asyncio.create_task(self.ctl("status"))
        await asyncio.sleep(0.5)
        ws = await self.phone()
        msg = await ws.receive_json()
        await ws.send_json({"type": "result", "id": msg["id"], "ok": False, "error": "no watch"})
        code, _, err = await ctl
        self.assertEqual((code, err), (1, "status: no watch\n"))


if __name__ == "__main__":
    unittest.main()
