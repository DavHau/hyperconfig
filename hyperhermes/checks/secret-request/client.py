"""The owner's chat on an agent's dashboard, over its JSON-RPC socket (/api/ws) as the web chat and
the desktop apps use it (the masked `secret` request is what they render as the masked field).

  client.py <origin> <email> <password> ask <answer|cancel|ignore|none> <prompt words...>
      a new session submits the prompt; when the masked `secret` request arrives it answers with
      $SECRET_VALUE (answer), an empty value (the Cancel button) or not at all (ignore: the prompt
      times out); none: no request expected. Prints the stored session id, the request's params
      and the tool results the chat showed
  client.py <origin> <email> <password> send <session id> <text>
      resume the session, submit <text>, wait for the turn; prints the tool results

Signs in as the desktop apps do (RFC 8252: /auth/native/*, a PKCE pair, the one-time code redeemed
for a bearer token), then opens /api/ws?token=<access token>.
"""

import asyncio
import base64
import hashlib
import html
import json
import os
import re
import secrets
import sys
import urllib.parse

import requests
import websockets

origin, email, password, cmd, *rest = sys.argv[1:]
origin = origin.rstrip("/")


def sign_in() -> str:
    s = requests.Session()
    verifier = secrets.token_urlsafe(48)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    loopback = "http://127.0.0.1:9/callback"
    start = s.get(f"{origin}/auth/native/authorize", allow_redirects=False, params={
        "provider": "self-hosted", "code_challenge": challenge, "code_challenge_method": "S256",
        "redirect_uri": loopback, "state": "x"})
    assert start.status_code == 302, (start.status_code, start.text[:300])
    r = s.get(start.headers["location"])
    form = re.search(r'<form[^>]*action="([^"]*)"', r.text)
    assert form, r.text[:300]
    r = s.post(urllib.parse.urljoin(r.url, html.unescape(form.group(1))),
               data={"login": email, "password": password}, allow_redirects=False)
    while r.is_redirect and not r.headers["location"].startswith(loopback):
        r = s.get(urllib.parse.urljoin(r.url, r.headers["location"]), allow_redirects=False)
    code = urllib.parse.parse_qs(urllib.parse.urlsplit(r.headers["location"]).query)["code"][0]
    tokens = requests.post(f"{origin}/auth/native/token", json={"code": code, "code_verifier": verifier})
    assert tokens.status_code == 200, (tokens.status_code, tokens.text)
    return tokens.json()["access_token"]


class Rpc:
    def __init__(self, ws):
        self.ws, self.n, self.events, self.requests = ws, 0, [], []

    async def _frame(self, timeout):
        frame = json.loads(await asyncio.wait_for(self.ws.recv(), timeout))
        if frame.get("method") == "event":
            self.events.append(frame["params"])
        elif "method" in frame and "id" in frame:  # a server→client request
            self.requests.append(frame)
        return frame

    async def call(self, method, params, timeout=120):
        self.n += 1
        rid = f"t{self.n}"
        await self.ws.send(json.dumps({"jsonrpc": "2.0", "id": rid, "method": method, "params": params}))
        while True:
            frame = await self._frame(timeout)
            if frame.get("id") == rid and "method" not in frame:
                if "error" in frame:
                    raise SystemExit(f"{method}: {frame['error']}")
                return frame["result"]

    async def until(self, pred, timeout=420):
        loop = asyncio.get_running_loop()
        deadline = loop.time() + timeout
        while True:
            for item in list(self.requests) + list(self.events):
                if pred(item):
                    return item
            await self._frame(max(1, deadline - loop.time()))

    def tool_results(self):
        return [ev.get("payload") for ev in self.events if ev.get("type") == "tool.complete"]


async def main():
    cache = os.environ.get("TOKEN_CACHE")
    token = open(cache).read().strip() if cache and os.path.exists(cache) else ""
    if not token:
        token = sign_in()
        if cache:
            with open(os.open(cache, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
                f.write(token)
    url = origin.replace("http", "ws", 1) + "/api/ws?token=" + urllib.parse.quote(token)
    async with websockets.connect(url, max_size=None) as ws:
        rpc = Rpc(ws)
        await rpc.call("client.capabilities", {"server_requests": True})
        done = lambda e: e.get("type") == "message.complete"  # noqa: E731
        if cmd == "ask":
            mode, *words = rest
            created = await rpc.call("session.create", {"source": "desktop"})
            await rpc.call("prompt.submit", {"session_id": created["session_id"], "text": " ".join(words)})
            req = None
            if mode != "none":
                req = await rpc.until(lambda f: f.get("method") == "secret")
                if mode in ("answer", "cancel"):
                    value = os.environ["SECRET_VALUE"] if mode == "answer" else ""
                    await ws.send(json.dumps({"jsonrpc": "2.0", "id": req["id"], "result": {"value": value}}))
            await rpc.until(done)
            print(json.dumps({"session": created["stored_session_id"], "request": req and req["params"],
                              "results": rpc.tool_results()}))
        elif cmd == "send":
            sid, text = rest
            resumed = await rpc.call("session.resume", {"session_id": sid})
            await rpc.call("prompt.submit", {"session_id": resumed["session_id"], "text": text})
            await rpc.until(done)
            print(json.dumps({"session": sid, "results": rpc.tool_results()}))


asyncio.run(main())
