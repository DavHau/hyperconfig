#!/usr/bin/env python3
"""What the phone does, for tests without one, over the emulated watch's protocol port.

  pebble-phone health-on          turn health tracking and heart rate on (off on a factory-new watch)
  pebble-phone version            running and recovery firmware
  pebble-phone launch UUID
  pebble-phone set-pref KEY HEX   write a watch setting; prints the watch's answer (1 = accepted)
  pebble-phone install X.pbw      install an app or face and start it (no phone-side JavaScript)

Uses upstream's own test harness (tests/integration) and pbl CLI. The port takes one client:
disconnect the companion app first.
"""
import argparse, os, struct, sys, time

from pbl.emulator import connect_watch

SETTINGS_DB = 0x0C

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument("cmd", choices=["health-on", "version", "launch", "install", "set-pref"])
p.add_argument("arg", nargs="?")
p.add_argument("value", nargs="?")
p.add_argument("--port-base", type=int, default=int(os.environ.get("PEBBLE_EMU_PORT_BASE", 12344)))
a = p.parse_args()
w = connect_watch(port=a.port_base + 1)


def blobdb_insert(db, key, value):
    from libpebble2.protocol.blobdb import BlobCommand, BlobResponse, InsertCommand
    token = int(time.time()) & 0xFFFF
    q = w.get_endpoint_queue(BlobResponse)
    w.send_packet(BlobCommand(token=token, database=db, content=InsertCommand(key=key, value=value)))
    r = q.get(timeout=5)
    q.close()
    print(key.rstrip(b"\0").decode(), "->", r.response)


if a.cmd == "health-on":
    # ActivitySettings: height mm, weight dag, tracking, insights, sleep insights, age, gender
    blobdb_insert(7, b"activityPreferences\0", struct.pack("<hh???bb", 1800, 7500, True, True, True, 35, 2))
elif a.cmd == "set-pref":
    # BlobDBIdSettings in PebbleOS' pebble/include/pebble/services/blob_db/api.h
    blobdb_insert(SETTINGS_DB, a.arg.encode() + b"\0", bytes.fromhex(a.value))
elif a.cmd == "version":
    v = w.watch_info
    for n in ("running", "recovery"):
        f = getattr(v, n)
        print(n, f.version_tag, "recovery" if f.is_recovery else "normal", hex(f.hardware_platform))
elif a.cmd == "install":
    from libpebble2.services.install import AppInstaller
    t = time.time()
    AppInstaller(w, a.arg).install()
    print(f"install succeeded in {time.time() - t:.1f} s")
    time.sleep(0.5)
elif a.cmd == "launch":
    import uuid
    from libpebble2.protocol.apps import AppRunState, AppRunStateStart
    w.send_packet(AppRunState(data=AppRunStateStart(uuid=uuid.UUID(a.arg))))
    time.sleep(0.5)
sys.stdout.flush()
os._exit(0)
