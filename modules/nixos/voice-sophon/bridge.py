"""voice-sophon bridge: Sophon-Realtime v2 (ears, mouth, turn-taking) with
ONE tool, ask_hermes, answered by the voice gateway's untrusted path
(the lean hermes `voice` agent: HA tools + the aircon script, web). See ./default.nix.

    client (browser test page, CLI) --ws + token-->
    this bridge (unix socket) --ws over the forward's unix socket-->
    Sophon's Live gateway /v1/realtime (no auth: never exposed);
    ask_hermes -> POST /v1/ask on the gateway's unix socket.
    Voice PE (va_client firmware) --ws /v1/device + token--> device_app
    (a second instance, LAN listener) -> ./device.py -> the same upstream.
    Pebble watch, through its phone app and ../pebble-link --ws /v1/watch-->
    a third instance (unix socket) -> ./watch.py -> ./device.py.

The bridge owns the session's instructions and tools: client events are
allowlisted (audio in, commit/clear, response.create/cancel without
overrides, session.update reduced to audio formats, turn detection and
voice), so a client can't set the prompt or tools or answer a tool call.
Trusted mode and unlocking stay with the HA route (gateway.py): the ask
socket is the untrusted path only.
"""

from __future__ import annotations

import argparse
import asyncio
import hmac
import json
import logging
import os
import socket
import time
from pathlib import Path
from typing import Any, Optional

from aiohttp import ClientSession, ClientTimeout, UnixConnector, WSMsgType, web

log = logging.getLogger("voice-sophon")

INSTRUCTIONS = """\
You are Hermes, the voice of Dave's home, speaking through a speaker in
his house in Chiang Mai. You hear the user directly and your words are
spoken aloud. Always reply in the language the user just spoke: English,
German or Thai only, never Chinese or any other (it may change from one
turn to the next), in one or two short spoken sentences, no lists, no
markdown.

You have one tool, ask_hermes. Answer by yourself ONLY greetings, thanks,
small talk and chit-chat. For EVERYTHING else call ask_hermes first:
anything in the house (aircon, TV, lights, temperatures, sensors, devices),
the weather, news, facts, numbers, dates, times, calculations, people,
places, prices, sports, reminders, lists, or any request to do something.
Pass the user's request as the task, word for word as you heard it, in
their language: never translate, reinterpret or "correct" it (numbers stay
as they were said), never ask the user to confirm a request first: call
ask_hermes at once, it asks back itself when something is unclear.
Then say what ask_hermes returned, in the user's language, briefly, without
adding facts of your own.
Never claim that something was done, set, switched or checked unless
ask_hermes said so in this conversation. Never guess facts.
"""

ASK_TOOL = {
    "type": "function",
    "name": "ask_hermes",
    "description": ("Dave's home assistant (Hermes): controls the house (aircon, TV, lights), reads "
                    "sensors, knows the weather, searches the web, remembers things. Use it for every "
                    "request that is not small talk. Returns the answer to speak."),
    "parameters": {"type": "object", "properties": {"task": {
        "type": "string",
        "description": "The user's request in their own words and language, complete."}},
        "required": ["task"]},
}

# What a client may set in session.update (the rest is the bridge's).
CLIENT_SESSION_KEYS = {"audio", "input_audio_format", "output_audio_format", "turn_detection", "voice",
                       "input_audio_sample_rate", "modalities", "output_modalities"}
# Client events passed on as they are; everything else is dropped.
CLIENT_EVENTS = {"input_audio_buffer.append", "input_audio_buffer.commit", "input_audio_buffer.clear",
                 "response.cancel", "conversation.item.truncate"}


def client_event(ev: dict) -> Optional[dict]:
    """The upstream form of a client event, or None (dropped)."""
    t = ev.get("type")
    if t in CLIENT_EVENTS:
        return ev
    if t == "response.create":  # no per-response instructions/tools
        return {"type": "response.create"}
    return None


def bearer_ok(req: web.Request, token: str) -> bool:
    got = req.headers.get("Authorization", "")
    if got.startswith("Bearer "):
        got = got[7:]
    else:
        # Browsers cannot set headers on a WebSocket: the test page uses
        # the subprotocol "bearer.<token>" (never the URL, which is logged).
        for p in req.headers.get("Sec-WebSocket-Protocol", "").split(","):
            p = p.strip()
            if p.startswith("bearer."):
                got = p[7:]
    return bool(token) and hmac.compare_digest(got.encode(), token.encode())


def read_token(path: str) -> str:
    try:
        return Path(path).read_text().strip()
    except OSError as e:
        log.warning("token file %s: %s", path, e)
        return ""


class Bridge:
    def __init__(self, cfg: dict):
        self.cfg = cfg
        self.upstream = cfg["upstream"]
        self.upstream_socket = cfg.get("upstreamSocket")
        self.ask_socket = cfg["askSocket"]
        # Longer than the gateway's replyTimeout (default.nix: + 5 s): the
        # gateway answers "still working" itself at replyTimeout, so the
        # bridge never gives up on a request that may still be carried out.
        self.timeout = float(cfg.get("askTimeout", 45))
        self.instructions = cfg.get("instructions") or INSTRUCTIONS

    def token(self) -> str:
        return read_token(self.cfg["tokenFile"])

    async def ask(self, task: str, conversation: Optional[str] = None) -> str:
        t0 = time.monotonic()
        try:
            async with ClientSession(connector=UnixConnector(path=self.ask_socket),
                                     timeout=ClientTimeout(total=self.timeout)) as s:
                async with s.post("http://gateway/v1/ask", json={"text": task, **({"conversation": conversation} if conversation else {})}) as r:
                    d = await r.json()
            reply = str(d.get("reply") or "")
            if d.get("language"):
                # Sophon re-voices the result; without this it fell back to
                # English for Thai results.
                reply = f"(Say this to the user in {d['language']}.) {reply}"
        except Exception as e:  # the model must not invent a result
            log.warning("ask_hermes failed: %s", e)
            reply = "Error: the home assistant is not reachable right now. Say so; do not guess."
        log.info("ask_hermes %.0f ms: %r -> %r", (time.monotonic() - t0) * 1000, task[:120], reply[:120])
        return reply

    async def tool_output(self, name: str, args: str, conversation: Optional[str] = None) -> str:
        """The output of one tool call: ask_hermes's reply, or an error."""
        if name != ASK_TOOL["name"]:
            return f"Error: there is no tool {name!r}; the only tool is ask_hermes."
        try:
            task = str((json.loads(args or "{}") or {}).get("task") or "").strip()
        except (ValueError, AttributeError):
            task = str(args or "").strip()
        return await self.ask(task, conversation) if task else "Error: empty task; ask the user to repeat."

    def session_update(self, client: Optional[dict] = None) -> dict:
        s = {k: v for k, v in (client or {}).items() if k in CLIENT_SESSION_KEYS}
        s.update(instructions=self.instructions, tools=[ASK_TOOL], tool_choice="auto")
        return {"type": "session.update", "session": s}

    async def handle(self, req: web.Request) -> web.StreamResponse:
        if not bearer_ok(req, self.token()):
            return web.json_response({"error": "unauthorized"}, status=401)
        proto = [p.strip() for p in req.headers.get("Sec-WebSocket-Protocol", "").split(",") if p.strip().startswith("bearer.")]
        ws = web.WebSocketResponse(max_msg_size=0, protocols=proto[:1], heartbeat=20)
        await ws.prepare(req)
        sid = f"{id(ws):x}"
        conn = UnixConnector(path=self.upstream_socket) if self.upstream_socket else None
        async with ClientSession(connector=conn) as s:
            try:
                up = await s.ws_connect(self.upstream, max_msg_size=0, heartbeat=20)
            except Exception as e:
                log.warning("%s upstream unreachable: %s", sid, e)
                await ws.send_json({"type": "error", "error": {"type": "server_error", "message": "voice engine unreachable"}})
                await ws.close()
                return ws
            await up.send_json(self.session_update())
            log.info("%s session open", sid)
            pending: set[asyncio.Task] = set()

            async def answer(call_id: str, name: str, args: str) -> None:
                # this session's id: the gateway keeps one history window per conversation
                out = await self.tool_output(name, args, sid)
                await ws.send_json({"type": "bridge.ask_hermes.result", "call_id": call_id, "output": out})
                await up.send_json({"type": "conversation.item.create",
                                    "item": {"type": "function_call_output", "call_id": call_id, "output": out}})

            async def client_to_up() -> None:
                async for m in ws:
                    if m.type != WSMsgType.TEXT:
                        continue
                    try:
                        ev = json.loads(m.data)
                    except ValueError:
                        continue
                    if not isinstance(ev, dict):
                        continue
                    if ev.get("type") == "session.update":
                        sess = ev.get("session")
                        await up.send_json(self.session_update(sess if isinstance(sess, dict) else {}))
                        continue
                    out = client_event(ev)
                    if out is not None:
                        await up.send_json(out)

            async def up_to_client() -> None:
                async for m in up:
                    if m.type != WSMsgType.TEXT:
                        continue
                    try:
                        ev = json.loads(m.data)
                    except ValueError:
                        continue
                    if not isinstance(ev, dict):
                        continue
                    if ev.get("type") == "response.function_call_arguments.done":
                        log.info("%s tool call %s %s", sid, ev.get("name"), str(ev.get("arguments"))[:160])
                        task = asyncio.ensure_future(answer(ev.get("call_id"), ev.get("name") or "", ev.get("arguments") or ""))
                        pending.add(task)
                        task.add_done_callback(pending.discard)
                    if not ws.closed:
                        await ws.send_str(m.data)

            tasks = [asyncio.ensure_future(client_to_up()), asyncio.ensure_future(up_to_client())]
            await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for t in tasks + list(pending):
                t.cancel()
            await up.close()
        await ws.close()
        log.info("%s session closed", sid)
        return ws


def app(cfg: dict) -> web.Application:
    b = Bridge(cfg)
    a = web.Application()
    a.router.add_get("/v1/realtime", b.handle)
    page = Path(__file__).with_name("test_page.html")

    async def index(_req):
        return web.FileResponse(page) if page.exists() else web.Response(text="voice-sophon bridge")
    a.router.add_get("/", index)

    async def health(_req):
        return web.json_response({"ok": True})
    a.router.add_get("/health", health)
    return a


def device_app(cfg: dict) -> web.Application:
    """The Voice PE listener (./device.py): va_client's protocol on
    /v1/device, the same forced session as /v1/realtime."""
    import device

    b = Bridge(cfg)
    a = web.Application(client_max_size=4096)
    limits = device.Limits(int(cfg.get("maxConnections", device.MAX_CONNS)))
    if float(cfg.get("speakerGate", device.OPTS["speakerGate"])) >= 0.5:
        device.speaker.load_model()  # at startup, not in the first wake's event loop (~0.2 s)

    def tokens() -> list[str]:
        # tokenFile: the device's own token; legacyTokenFiles: tokens the
        # flashed firmware may still carry (accepted until it is re-flashed)
        return [b.token()] + [t for t in (read_token(f) for f in cfg.get("legacyTokenFiles", [])) if t]

    async def dev(req):
        if not any(bearer_ok(req, t) for t in tokens()):
            log.warning("device %s: bad token", req.remote)
            return web.json_response({"error": "unauthorized"}, status=401)
        return await device.handle(b, req, {k: cfg[k] for k in (*device.OPTS, "tuningFile") if k in cfg}, limits)
    a.router.add_get("/v1/device", dev)
    return a


def listen_socket(host: str, port: int) -> socket.socket:
    """A listening socket on exactly `host` (no wildcard: the device
    listener answers only on its LAN address and loopback). IP_FREEBIND:
    the static secondary address may come up after the service."""
    fam = socket.AF_INET6 if ":" in host else socket.AF_INET
    s = socket.socket(fam, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if fam == socket.AF_INET6:
        s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
    s.setsockopt(socket.SOL_IP, getattr(socket, "IP_FREEBIND", 15), 1)
    s.bind((host, port))
    s.listen(16)
    s.setblocking(False)
    return s


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("config")
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    cfg = json.loads(Path(ap.parse_args().config).read_text())
    if cfg.get("watch"):  # the Pebble watch (./watch.py), a process of its own
        import watch
        # the socket is systemd's (its file mode says who may connect)
        web.run_app(watch.app(Bridge(cfg), cfg), sock=socket.socket(fileno=3), access_log=None, print=None)
    elif cfg.get("device"):
        hosts = cfg["host"] if isinstance(cfg["host"], list) else [cfg["host"]]
        web.run_app(device_app(cfg), sock=[listen_socket(h, int(cfg["port"])) for h in hosts], access_log=None,
                    print=None)
    elif cfg.get("socket"):
        web.run_app(app(cfg), path=cfg["socket"], access_log=None, print=None)
    else:
        web.run_app(app(cfg), host=cfg.get("host", "127.0.0.1"), port=int(cfg.get("port", 8654)), access_log=None,
                    print=None)


if __name__ == "__main__":
    main()
