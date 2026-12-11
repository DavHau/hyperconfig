"""Drive a hermes dashboard's JSON-RPC socket (/api/ws) as the web chat does.

  client.py <base-url> start <SCENARIO> <command> [profile] -> prints the stored session id
  client.py <base-url> stop <stored session id>    -> resume + session.interrupt (a user Stop)
  client.py <base-url> coldresume <stored session id> [profile] -> {"error": <code or null>}
  client.py <base-url> close <stored session id>   -> resume + session.close (the session's agent is closed)
  client.py <base-url> send <stored session id> <SCENARIO> <command> -> resume + prompt.submit in that session
  client.py <base-url> hold <seconds>              -> keeps a chat socket open that long (../core)
  client.py <base-url> pause <1|0>                 -> delegation.pause (waits for the dashboard to serve first)

`start` creates a session, submits "<SCENARIO> <command>" and returns once
the turn has started (message.start); the client then disconnects, as a
closed browser tab does. Auth is the dashboard session token (token() below).
"""

import asyncio
import json
import os
import re
import sys
import time
import urllib.request

import websockets

BASE = sys.argv[1].rstrip("/")


def token() -> str:
    """The dashboard's session token. hermes v1 no longer puts it in the page (html_token=False on the
    "dashboard" surface): the check provisions it as HERMES_DASHBOARD_SESSION_TOKEN (../dashboard-token.nix,
    "file:<path>" or the literal), and the client is given the same variable. The page scrape stays as the
    fallback for a v0.23 dashboard."""
    env = os.environ.get("HERMES_DASHBOARD_SESSION_TOKEN", "")
    if env.startswith("file:"):
        return open(env[len("file:"):], encoding="utf-8").read().strip()
    if env:
        return env
    html = urllib.request.urlopen(BASE + "/", timeout=30).read().decode()
    return re.search(r'__HERMES_SESSION_TOKEN__\s*=\s*"([^"]+)"', html).group(1)


class Rpc:
    def __init__(self, ws):
        self.ws, self.n, self.events = ws, 0, []

    async def call(self, method, params, timeout=120):
        self.n += 1
        rid = f"t{self.n}"
        await self.ws.send(json.dumps({"jsonrpc": "2.0", "id": rid, "method": method, "params": params}))
        while True:
            frame = json.loads(await asyncio.wait_for(self.ws.recv(), timeout))
            if frame.get("id") == rid:
                if "error" in frame:
                    raise SystemExit(f"{method}: {frame['error']}")
                return frame["result"]
            if frame.get("method") == "event":
                self.events.append(frame["params"])

    async def wait_event(self, kind, timeout=120):
        for ev in self.events:
            if ev.get("type") == kind:
                return ev
        while True:
            frame = json.loads(await asyncio.wait_for(self.ws.recv(), timeout))
            if frame.get("method") == "event":
                self.events.append(frame["params"])
                if frame["params"].get("type") == kind:
                    return frame["params"]


def token_when_up(timeout: float = 180.0) -> str:
    """The token once the dashboard serves (polled in 0.2 s steps): `pause` is started while it is still down."""
    deadline = time.monotonic() + timeout
    while True:
        try:
            urllib.request.urlopen(BASE + "/", timeout=30).read()
            return token()
        except Exception:
            if time.monotonic() > deadline:
                raise
            time.sleep(0.2)


async def main():
    url = BASE.replace("http", "ws", 1) + "/api/ws?token=" + token_when_up()
    async with websockets.connect(url, max_size=None) as ws:
        rpc = Rpc(ws)
        cmd = sys.argv[2]
        if cmd == "start":
            scenario, command = sys.argv[3], sys.argv[4]
            profile = {"profile": sys.argv[5]} if len(sys.argv) > 5 else {}
            created = await rpc.call("session.create", {"source": "desktop", **profile})
            sid = created["session_id"]
            await rpc.call("prompt.submit", {"session_id": sid, "text": f"{scenario} {command}"})
            await rpc.wait_event("message.start")
            print(created["stored_session_id"])
        elif cmd == "send":
            resumed = await rpc.call("session.resume", {"session_id": sys.argv[3]})
            await rpc.call("prompt.submit", {"session_id": resumed["session_id"], "text": f"{sys.argv[4]} {sys.argv[5]}"})
            await rpc.wait_event("message.start")
            print(sys.argv[3])
        elif cmd == "coldresume":
            # A plain cold resume (no defer_history): prints its result or error code, never raises.
            params = {"session_id": sys.argv[3], **({"profile": sys.argv[4]} if len(sys.argv) > 4 else {})}
            await ws.send(json.dumps({"jsonrpc": "2.0", "id": "cr", "method": "session.resume", "params": params}))
            while True:
                frame = json.loads(await asyncio.wait_for(ws.recv(), 120))
                if frame.get("id") == "cr":
                    print(json.dumps({"error": (frame.get("error") or {}).get("code")}))
                    break
        elif cmd == "close":
            resumed = await rpc.call("session.resume", {"session_id": sys.argv[3]})
            closed = await rpc.call("session.close", {"session_id": resumed["session_id"]})
            print(json.dumps({"closed": closed.get("closed")}))
        elif cmd == "hold":
            # an open chat socket (a desktop app or browser tab left open) for argv[3] seconds
            await rpc.call("session.create", {"source": "desktop"})
            await asyncio.sleep(float(sys.argv[3]))
            print(json.dumps({"held": sys.argv[3]}))
        elif cmd == "pause":
            # delegation.pause: the operator's spawn gate (holds delegation.auto_resume's starts too)
            got = await rpc.call("delegation.pause", {"paused": sys.argv[3] == "1"})
            print(json.dumps({"paused": got.get("paused")}))
        elif cmd == "stop":
            resumed = await rpc.call("session.resume", {"session_id": sys.argv[3]})
            await rpc.call("session.interrupt", {"session_id": resumed["session_id"]})
            await rpc.wait_event("message.complete", timeout=60)
            print(json.dumps({"stopped": sys.argv[3]}))


asyncio.run(main())
