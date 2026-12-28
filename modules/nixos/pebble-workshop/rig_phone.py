"""The phone app's part for tests without Android: joins a pebble-link daemon to an emulated watch.

  rig_phone.py PHONE_SOCKET     (PEBBLE_EMU_PORT_BASE: the emulated watch)

Speaks the app's side of the link (../pebble-link/server/pebble_linkd.py) and libpebble2 to the firmware. It covers
what `pebblectl plan`, `apply`, `face`, `status` and `screenshot` ask. The real app is tested by ../pebble-link/e2e.
"""

import asyncio
import datetime
import hashlib
import io
import json
import os
import sys
import tempfile
import urllib.parse
import uuid
import zipfile

import aiohttp
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID
from libpebble2.protocol.apps import AppRunState, AppRunStateStart
from libpebble2.services.install import AppInstaller
from pbl.emulator import connect_watch, protocol_screenshot, write_png

TICTOC = "8f3c8686-31a1-4f5f-91f5-01600c9bdc59"  # the firmware's own face


def certificate():
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "rig")])
    now = datetime.datetime.now(datetime.UTC)
    c = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key()).serial_number(1)
         .not_valid_before(now).not_valid_after(now + datetime.timedelta(days=9)).sign(key, hashes.SHA256()))
    return urllib.parse.quote(c.public_bytes(serialization.Encoding.PEM).decode())


class Phone:
    def __init__(self, http):
        self.http = http
        self.w = connect_watch(port=int(os.environ["PEBBLE_EMU_PORT_BASE"]) + 1)
        self.apps = {TICTOC: {"name": "TicToc", "type": "watchface", "developer": "", "sha256": None}}
        self.permissions, self.files = {}, {}
        self.running = self.face = TICTOC
        self.since = int(datetime.datetime.now().timestamp())
        self.w.register_endpoint(AppRunState, self.moved)

    def moved(self, packet):
        if isinstance(packet.data, AppRunStateStart):
            self.running = str(packet.data.uuid)

    async def run(self, cmd, a):
        return await getattr(self, "do_" + cmd.replace(".", "_"))(**a)

    async def do_status(self):
        v = self.w.watch_info
        return {
            "phone": {"version": "rig", "versionCode": 0, "missing": []},
            "watches": [{"id": "rig", "name": "rig", "state": "connected", "serial": v.serial, "lastConnected": self.since, "battery": 80,
                         "firmware": v.running.version_tag, "board": "qemu_emery", "recoveryFirmware": "rig", "runningApp": self.running}],
            "activeFace": {"uuid": self.face, "name": self.apps[self.face]["name"]},
        }

    async def do_apps(self):
        return [{"uuid": u, "active": u == self.face, **x} for u, x in self.apps.items()]

    async def do_app_install(self, blob, **permissions):
        async with self.http.get(f"http://rig/v1/blob/{blob['id']}") as r:
            r.raise_for_status()
            data = await r.read()
        info = json.loads(zipfile.ZipFile(io.BytesIO(data)).read("appinfo.json"))
        with tempfile.NamedTemporaryFile(suffix=".pbw") as f:
            f.write(data)
            f.flush()
            await asyncio.to_thread(lambda: AppInstaller(self.w, f.name).install())
        u = info["uuid"]
        self.apps[u] = {"name": info["longName"], "type": "watchface" if info["watchapp"]["watchface"] else "watchapp",
                        "developer": info.get("companyName", ""), "sha256": hashlib.sha256(data).hexdigest()}
        self.files[u] = data
        self.permissions[u] = {"network": False, "location": False, **permissions}
        self.running = u
        return {"uuid": u, "running": True}

    async def do_app_permissions(self, uuid, **a):
        self.permissions[uuid].update(a)
        return self.permissions[uuid]

    async def do_app_start(self, uuid):
        self.w.send_packet(AppRunState(data=AppRunStateStart(uuid=_uuid(uuid))))
        self.running = uuid
        await asyncio.sleep(0.5)
        return {}

    async def do_face_set(self, uuid):
        await self.do_app_start(uuid)
        self.face = uuid
        return {"name": self.apps[uuid]["name"]}

    async def do_settings_get(self):
        return []

    async def do_protocol(self, send, seconds):
        """Only the marks of declared.py: stored, as a watch that was never reset has them."""
        return {"replies": ["0003b1db" + s[10:14] + ("08" if s[16:24] == "01000000" else "01") for s in send if s[4:8] == "b1db"]}

    async def do_screenshot(self):
        with tempfile.NamedTemporaryFile(suffix=".png") as f:
            await asyncio.to_thread(lambda: write_png(f.name, *protocol_screenshot(self.w)))
            async with self.http.post("http://rig/v1/blob", data=open(f.name, "rb").read()) as r:
                return {"blob": await r.json()}


_uuid = uuid.UUID


async def main():
    headers = {"X-Client-Cert": certificate()}
    async with aiohttp.ClientSession(connector=aiohttp.UnixConnector(sys.argv[1]), headers=headers) as http:
        phone = Phone(http)
        while True:
            try:
                ws = await http.ws_connect("http://rig/v1/link")
            except aiohttp.WSServerHandshakeError:
                await asyncio.sleep(0.5)  # not approved yet
                continue
            await ws.send_json({"type": "hello", "protocol": 1, "instance": "rig", "phone": {"version": "rig", "versionCode": 0}})
            print("connected", flush=True)
            async for msg in ws:
                m = json.loads(msg.data)
                if m["type"] == "ping":
                    await ws.send_json({"type": "pong"})
                if m["type"] != "call":
                    continue
                await ws.send_json({"type": "ack", "id": m["id"]})
                try:
                    answer = {"ok": True, "result": await phone.run(m["cmd"], m["args"])}
                except Exception as e:
                    answer = {"ok": False, "error": f"{type(e).__name__}: {e}"}
                await ws.send_json({"type": "result", "id": m["id"], **answer})


asyncio.run(main())
