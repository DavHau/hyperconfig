#!/usr/bin/env python3
"""Install a face on the emulated watch, run its own phone-side JavaScript in node with canned
weather (./pkjs-host.js), set the sample values and take an untouched screenshot.

  pebble-face-shot X.pbw OUT.png [--history] [--offline]     (PEBBLE_EMU_STATE, PEBBLE_EMU_PORT_BASE)

--history  first run the clock through the last hour, one heart rate reading a minute
--offline  after the picture, disconnect the phone and take OUT-offline.png as well
"""
import argparse, json, os, queue, struct, subprocess, sys, threading, time, zipfile, datetime
HERE = os.path.dirname(os.path.abspath(__file__))
BIN = os.path.join(os.path.dirname(HERE), "bin")
from uuid import UUID
from pbl.emulator import connect_watch, protocol_screenshot, write_png
from libpebble2.services.appmessage import AppMessageService, Int32, CString, ByteArray
from libpebble2.services.install import AppInstaller
from libpebble2.protocol.system import TimeMessage, SetUTC

p = argparse.ArgumentParser()
p.add_argument("pbw"); p.add_argument("out")
p.add_argument("--history", action="store_true"); p.add_argument("--offline", action="store_true")
p.add_argument("--store", help="JSON file with the phone script's localStorage from an earlier run")
p.add_argument("--weather", default=HERE + "/sample-weather.json")
p.add_argument("--time", default="2026-12-27T10:08:00+07:00")
p.add_argument("--settle", type=float, default=8)
a = p.parse_args()
PORT = int(os.environ.get("PEBBLE_EMU_PORT_BASE", 12344))
E = BIN + "/pebble-emu"
def emu(*x): subprocess.run([E, *map(str, x)], check=True)
target = int(datetime.datetime.fromisoformat(a.time).timestamp())

z = zipfile.ZipFile(a.pbw)
info = json.loads(z.read("appinfo.json"))
uuid, keys = UUID(info["uuid"]), info["appKeys"]
names = {v: k for k, v in keys.items()}
js = a.out + ".js"
# A face without a phone script gets an empty one.
open(js, "wb").write(z.read("pebble-js-app.js") if "pebble-js-app.js" in z.namelist() else b"")

w = connect_watch(port=PORT + 1)
def clock(t): w.send_packet(TimeMessage(message=SetUTC(unix_time=t, utc_offset=420, tz_name="Asia/Bangkok")))

emu("time-format", 24); emu("battery", 70); emu("bt", "connected")
if a.history:
    # the firmware stores a reading per minute; step its clock just before each minute change
    for i in range(68, 0, -1):
        bpm = 62 + ([0, 1, 3, 2, 5, 9, 14, 18, 15, 9, 6, 4, 2, 1, -1, -2, -3, -2, 0, 1][i % 20] if i > 4 else 0)
        clock(target - i * 60 - 2)
        emu("heart-rate", bpm)
        time.sleep(1); time.sleep(1); time.sleep(0.5)
clock(target)
svc = AppMessageService(w)
inbox, tids = queue.Queue(), {}
svc.register_handler("ack", lambda t, u: inbox.put(("ack", t)))
svc.register_handler("nack", lambda t, u: inbox.put(("nack", t)))
svc.register_handler("appmessage", lambda t, u, d: u == uuid and inbox.put(("payload", d)))
AppInstaller(w, a.pbw).install()
time.sleep(1)
node = subprocess.Popen([os.path.dirname(E) + "/node", HERE + "/pkjs-host.js", js, a.weather, str(target * 1000), *([a.store] if a.store else [])],
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env={**os.environ, "TZ": "Asia/Bangkok"})
threading.Thread(target=lambda: [inbox.put(("send", json.loads(l))) for l in node.stdout], daemon=True).start()
def tell(o): node.stdin.write(json.dumps(o) + "\n"); node.stdin.flush()
def shot(path):
    """The firmware's own framebuffer, as pebblectl screenshot takes it; qemu's dump is dimmed while the light is off."""
    write_png(path, *protocol_screenshot(w, timeout=120))  # inside a VM the emulator is five times slower
def wrap(v):
    if isinstance(v, bool): return Int32(int(v))
    if isinstance(v, (int, float)): return Int32(round(v))
    return CString(v) if isinstance(v, str) else ByteArray(bytes(v))
hr_sent = 0
end = time.time() + a.settle
while time.time() < end:
    if time.time() - hr_sent > 2: emu("heart-rate", 62); hr_sent = time.time()
    try: kind, v = inbox.get(timeout=0.2)
    except queue.Empty: continue
    if kind == "send":
        print("phone -> watch", json.dumps(v["msg"])[:6000])
        tids[svc.send_message(uuid, {keys.get(k, k if isinstance(k, int) else None) or int(k): wrap(x) for k, x in v["msg"].items() if x is not None})] = v["id"]
    elif kind == "payload":
        d = {names.get(k, str(k)): (list(x) if isinstance(x, bytearray) else x) for k, x in v.items()}
        print("watch -> phone", json.dumps(d)[:300]); tell({"payload": d})
    elif v in tids:
        if kind == "nack": print("NACK", tids[v])
        tell({kind: tids.pop(v)})
shot(a.out); print("saved", a.out)
if a.offline:
    emu("bt", "disconnected"); time.sleep(1)
    shot(a.out.replace(".png", "-offline.png")); emu("bt", "connected")
node.kill(); os.unlink(js); sys.stdout.flush(); os._exit(0)
