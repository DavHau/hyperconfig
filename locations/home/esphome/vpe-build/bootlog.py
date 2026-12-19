"""Device log across a reboot, over the ESPHome API (aioesphomeapi ReconnectLogic).

usage: py.sh bootlog.py [secs] [--press]
  secs     how long to listen (default 90)
  --press  press the device's Restart button once connected
Sees lines from ~10 s after boot (the API up). Address and key: ./vpe.py.
"""

import asyncio
import sys
import time

import aioesphomeapi as a
from aioesphomeapi import ReconnectLogic

import vpe

DUR = float(sys.argv[1]) if len(sys.argv) > 1 and not sys.argv[1].startswith("-") else 90
PRESS = "--press" in sys.argv


async def main():
    c = a.APIClient(vpe.addr(), vpe.PORT, None, noise_psk=vpe.key())
    t0 = time.monotonic()
    pressed = False

    def ts():
        return f"[{time.monotonic()-t0:6.1f}]"

    def on_log(m):
        print(ts(), m.message.decode(errors="replace"), flush=True)

    async def on_connect():
        nonlocal pressed
        print(ts(), "== api connected", flush=True)
        c.subscribe_logs(on_log, log_level=a.LogLevel.LOG_LEVEL_DEBUG, dump_config=False)
        if PRESS and not pressed:
            pressed = True
            ents, _ = await c.list_entities_services()
            b = [e for e in ents if type(e).__name__ == "ButtonInfo" and e.name.lower() == "restart"][0]
            print(ts(), "== pressing the restart button", flush=True)
            c.button_command(b.key)

    async def on_disconnect(expected):
        print(ts(), "== api disconnected", flush=True)

    rl = ReconnectLogic(client=c, on_connect=on_connect, on_disconnect=on_disconnect, zeroconf_instance=None, name="vpe")
    await rl.start()
    await asyncio.sleep(DUR)
    await rl.stop()
    await c.disconnect()


asyncio.run(main())
