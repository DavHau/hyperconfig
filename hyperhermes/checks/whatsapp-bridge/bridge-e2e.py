# The packaged WhatsApp bridge end to end, offline: with a stale bridge
# mirrored into HERMES_HOME (as v0.23 left one), the resolver picks the
# package's bridge; node starts it on a session dir with an existing
# (fake) session layout, and the adapter's own token proof + /health
# answer, as the gateway's connect does. Baileys cannot reach WhatsApp in
# the sandbox, so the status stays "disconnected"; the HTTP server is what
# "did not start in 15s" was about.
import asyncio
import os
import subprocess
import sys
import time
from pathlib import Path

import aiohttp

node, home = sys.argv[1], Path(sys.argv[2])
install_root = Path(os.environ["HERMES_INSTALL_ROOT"])
os.environ["HERMES_HOME"] = str(home)

mirror = home / "scripts" / "whatsapp-bridge"
(mirror / "node_modules").mkdir(parents=True)
(mirror / "bridge.js").write_text("// v0.23 bridge without /auth-proof\n")

from gateway.platforms.whatsapp_common import locate_whatsapp_bridge_dir, resolve_whatsapp_bridge_dir
from plugins.platforms.whatsapp.adapter import _authenticated_bridge_health

bridge_dir = resolve_whatsapp_bridge_dir()
assert bridge_dir == install_root / "scripts" / "whatsapp-bridge", bridge_dir
assert locate_whatsapp_bridge_dir() == bridge_dir
assert mirror.joinpath("bridge.js").read_text().startswith("// v0.23"), "mirror rewritten"
print("resolved:", bridge_dir)

session = home / "whatsapp" / "session"
session.mkdir(parents=True)
for name in ("pre-key-1.json", "device-list-1.json", "app-state-sync-version-regular.json"):
    (session / name).write_text("{}")
token = "t" * 43
proc = subprocess.Popen(
    [node, str(bridge_dir / "bridge.js"), "--port", "39123", "--session", str(session), "--mode", "self-chat"],
    env={**os.environ, "HERMES_WHATSAPP_BRIDGE_TOKEN": token, "HOME": str(home)},
    stdout=open(home / "bridge.log", "w"), stderr=subprocess.STDOUT)


async def probe():
    async with aiohttp.ClientSession() as s:
        return await _authenticated_bridge_health(
            s, "http://127.0.0.1:39123", token, aiohttp.ClientTimeout(total=2))


try:
    deadline = time.monotonic() + 30
    while True:
        assert proc.poll() is None, (home / "bridge.log").read_text()
        try:
            ok, data = asyncio.run(probe())
            break
        except aiohttp.ClientError:
            assert time.monotonic() < deadline, (home / "bridge.log").read_text()
            time.sleep(0.5)
    assert ok and data and "status" in data, (ok, data)
    print("health:", data)
finally:
    proc.terminate()
    proc.wait(10)
print((home / "bridge.log").read_text()[:400])
