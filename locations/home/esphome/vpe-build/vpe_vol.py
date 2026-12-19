"""Read/set the Voice PE media_player volume over the ESPHome native API.

usage: py.sh vpe_vol.py get | set <0..1>   (address and key: ./vpe.py)
"""

import asyncio
import sys

import aioesphomeapi as a

import vpe


async def main():
    c = a.APIClient(vpe.addr(), vpe.PORT, None, noise_psk=vpe.key())
    await c.connect(login=True)
    ents, _ = await c.list_entities_services()
    mps = [e for e in ents if isinstance(e, a.MediaPlayerInfo)]
    states = {}
    ev = asyncio.Event()

    def cb(s):
        states[s.key] = s
        if all(m.key in states for m in mps):
            ev.set()

    c.subscribe_states(cb)
    await asyncio.wait_for(ev.wait(), 10)
    for m in mps:
        s = states[m.key]
        print(f"{m.object_id} key={m.key} state={s.state} volume={s.volume:.3f} muted={s.muted}")
    if sys.argv[1] == "set":
        m = [m for m in mps if "external" in m.object_id or len(mps) == 1][0] if mps else None
        m = m or mps[0]
        c.media_player_command(m.key, volume=float(sys.argv[2]))
        await asyncio.sleep(1.0)
        s = states[m.key]
        print(f"after: {m.object_id} volume={s.volume:.3f}")
    await c.disconnect()


if len(sys.argv) < 2 or sys.argv[1] not in ("get", "set") or (sys.argv[1] == "set" and len(sys.argv) != 3):
    sys.exit(__doc__)
asyncio.run(main())
