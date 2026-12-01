"""A small fake Zulip server (REST API v1 subset) for the zulip checks.

Used in-process by ./test_hyperhermes.py (``FakeZulip().start()``, a thread
of its own so the plugin's sync tools and its async adapter both reach it)
and as a service by ../zulip (``python3 fake_zulip.py <port>``). aiohttp
only. One realm: users, streams (public, private, archived), the bot's
subscriptions, messages with narrows, an event queue (register/events:
message events, stream-create events when registered for them, expiry),
uploads. Every API request is logged; the bot's messages are kept apart.
As on Zulip 12, a generic bot @-mentioned in a stream it is not in still
gets that one message (its event, and it may fetch it), but no other
message of a private stream it is not in: a narrow on such a stream fails.

Test control (no auth): POST /test/message {sender_id, content, stream?,
topic?, dm?: [ids], mentioned?} adds a message (and its event, when the bot
would receive it); GET /test/state returns bot_messages, requests,
subscriptions, uploads.
"""

from __future__ import annotations

import asyncio
import base64
import json
import sys
import threading
import time

from aiohttp import web

BOT_ID = 48
BOT_EMAIL = "test-bot@zulip.test"
BOT_NAME = "Test Bot"
API_KEY = "test-key"

USERS = [
    {"user_id": 20, "full_name": "Dave Owner", "email": "dave@zulip.test", "is_bot": False},
    {"user_id": 30, "full_name": "Mallory", "email": "mallory@zulip.test", "is_bot": False},
    {"user_id": 40, "full_name": "Carol", "email": "carol@zulip.test", "is_bot": False},
    {"user_id": BOT_ID, "full_name": BOT_NAME, "email": BOT_EMAIL, "is_bot": True},
]
STREAMS = [
    {"stream_id": 1, "name": "general", "invite_only": False, "is_archived": False, "description": "talk"},
    {"stream_id": 2, "name": "dev", "invite_only": False, "is_archived": False, "description": "code"},
    {"stream_id": 3, "name": "secret", "invite_only": True, "is_archived": False, "description": "hush"},
    {"stream_id": 4, "name": "old", "invite_only": False, "is_archived": True, "description": "gone"},
]


def _ok(**data):
    return web.json_response({"result": "success", "msg": "", **data})


def _err(msg, status=400, code="BAD_REQUEST"):
    return web.json_response({"result": "error", "msg": msg, "code": code}, status=status)


class FakeZulip:
    def __init__(self, subscribed=(1,)):
        self.users = {u["user_id"]: dict(u, is_active=True) for u in USERS}
        self.streams = {s["stream_id"]: dict(s) for s in STREAMS}
        self.subs = set(subscribed)
        self.messages: list[dict] = []
        # Ids of the messages the bot received without being subscribed (a mention).
        self.received: set[int] = set()
        self.events: list[dict] = []
        self.requests: list[str] = []
        self.uploads: list[str] = []
        # GET /messages fails ("error": HTTP 500) or stalls ("hang": 1 s) when set.
        self.messages_fault: str | None = None
        # The event_types of each POST /register; the next GET /events fails
        # with BAD_EVENT_QUEUE_ID when queue_expired is set.
        self.registrations: list[list[str]] = []
        self.queue_expired = False
        self.next_id = 1000
        self.next_event = 0
        self.lock = threading.Lock()
        self.port = 0
        self._loop = None
        self._runner = None

    # ---- data ----------------------------------------------------------

    def user(self, spec):
        s = str(spec)
        if s.isdigit():
            return self.users.get(int(s))
        return next((u for u in self.users.values() if u["email"] == s), None)

    def stream(self, spec):
        s = str(spec)
        if s.isdigit():
            return self.streams.get(int(s))
        return next((x for x in self.streams.values() if x["name"] == s), None)

    def add_message(self, sender_id, content, stream=None, topic=None, dm=None, mentioned=False, flags=None):
        """Store a message; queue its event when the bot would receive it."""
        sender = self.users[int(sender_id)]
        with self.lock:
            self.next_id += 1
            msg = {"id": self.next_id, "sender_id": sender["user_id"], "sender_full_name": sender["full_name"],
                   "sender_email": sender["email"], "content": content, "timestamp": int(time.time())}
            if stream is not None:
                st = self.stream(stream)
                msg.update(type="stream", stream_id=st["stream_id"], display_recipient=st["name"], subject=topic or "")
                receives = st["stream_id"] in self.subs
            else:
                ids = sorted({int(i) for i in dm} | {sender["user_id"]})
                msg.update(type="private", subject="", display_recipient=[
                    {"id": i, "email": self.users[i]["email"], "full_name": self.users[i]["full_name"]} for i in ids])
                receives = BOT_ID in ids
            self.messages.append(msg)
            ev_flags = list(flags) if flags is not None else (["mentioned"] if mentioned else [])
            if not receives and "mentioned" in ev_flags:
                receives = True
                self.received.add(msg["id"])
            if receives and sender["user_id"] != BOT_ID:
                self.next_event += 1
                self.events.append({"id": self.next_event, "type": "message", "message": dict(msg), "flags": ev_flags})
        return msg

    def add_stream(self, name, invite_only=False):
        """Create a stream; queue its `stream`/`create` event when the bot registered for those."""
        with self.lock:
            sid = max(self.streams) + 1
            st = {"stream_id": sid, "name": name, "invite_only": invite_only, "is_archived": False,
                  "description": ""}
            self.streams[sid] = st
            if self.registrations and "stream" in self.registrations[-1]:
                self.next_event += 1
                self.events.append({"id": self.next_event, "type": "stream", "op": "create",
                                    "streams": [dict(st)]})
        return st

    def bot_messages(self):
        with self.lock:
            return [m for m in self.messages if m["sender_id"] == BOT_ID]

    def _hidden_stream(self, sid):
        """A private stream the bot is not in: its messages are not the bot's to read."""
        st = self.streams.get(sid)
        return st is not None and st["invite_only"] and sid not in self.subs

    def _visible(self, msg):
        return msg["type"] != "stream" or not self._hidden_stream(msg["stream_id"]) or msg["id"] in self.received

    def _matches(self, msg, narrow):
        for term in narrow:
            op, operand = term.get("operator"), term.get("operand")
            if op in ("channel", "stream"):
                st = self.stream(operand)
                if msg["type"] != "stream" or not st or msg["stream_id"] != st["stream_id"]:
                    return False
            elif op == "topic":
                if msg["type"] != "stream" or msg["subject"].lower() != str(operand).lower():
                    return False
            elif op in ("dm", "pm-with"):
                ids = {self.user(o)["user_id"] for o in (operand if isinstance(operand, list) else str(operand).split(","))}
                if msg["type"] != "private" or {u["id"] for u in msg["display_recipient"]} != ids | {BOT_ID}:
                    return False
            elif op == "sender":
                if msg["sender_id"] != self.user(operand)["user_id"]:
                    return False
            elif op == "search":
                if not all(w.lower() in msg["content"].lower() for w in str(operand).split()):
                    return False
        return True

    # ---- HTTP ----------------------------------------------------------

    @web.middleware
    async def _auth(self, request, handler):
        if request.path.startswith("/test/"):
            return await handler(request)
        self.requests.append(f"{request.method} {request.path}")
        header = request.headers.get("Authorization", "")
        want = "Basic " + base64.b64encode(f"{BOT_EMAIL}:{API_KEY}".encode()).decode()
        if header != want:
            return _err("Invalid API key", 401, "UNAUTHORIZED")
        return await handler(request)

    async def _params(self, request):
        data = dict(request.query)
        if request.method in ("POST", "PATCH") and request.can_read_body:
            if request.content_type.startswith("multipart/"):
                return data
            data.update(await request.post())
        return data

    async def me(self, request):
        u = self.users[BOT_ID]
        return _ok(user_id=BOT_ID, full_name=u["full_name"], email=u["email"], is_bot=True)

    async def subscriptions(self, request):
        if request.method == "POST":
            p = await self._params(request)
            for item in json.loads(p["subscriptions"]):
                st = self.stream(item["name"])
                if st is None or st["invite_only"]:
                    return _err(f"Invalid channel name '{item['name']}'")
                self.subs.add(st["stream_id"])
            return _ok(subscribed={}, already_subscribed={})
        return _ok(subscriptions=[dict(self.streams[i]) for i in sorted(self.subs)])

    async def streams_list(self, request):
        return _ok(streams=[dict(s) for s in self.streams.values()
                            if not s["invite_only"] or s["stream_id"] in self.subs])

    async def stream_get(self, request):
        st = self.streams.get(int(request.match_info["sid"]))
        return _ok(stream=dict(st)) if st else _err("Invalid channel ID")

    async def stream_id(self, request):
        st = self.stream(request.query.get("stream", ""))
        return _ok(stream_id=st["stream_id"]) if st else _err("Invalid channel name")

    async def topics(self, request):
        sid = int(request.match_info["sid"])
        if self._hidden_stream(sid):
            return _err("Invalid channel ID")
        last = {}
        for m in self.messages:
            if m["type"] == "stream" and m["stream_id"] == sid:
                last[m["subject"]] = m["id"]
        return _ok(topics=[{"name": n, "max_id": i} for n, i in last.items()])

    async def users_list(self, request):
        return _ok(members=list(self.users.values()))

    async def user_get(self, request):
        u = self.user(request.match_info["spec"])
        return _ok(user=dict(u)) if u else _err("No such user")

    async def messages_get(self, request):
        if self.messages_fault == "error":
            return _err("Internal server error", 500, "INTERNAL_SERVER_ERROR")
        if self.messages_fault == "hang":
            await asyncio.sleep(1)
        q = request.query
        narrow = json.loads(q.get("narrow", "[]"))
        for term in narrow:
            if term.get("operator") in ("channel", "stream"):
                st = self.stream(term.get("operand"))
                if st and self._hidden_stream(st["stream_id"]):
                    return _err("Invalid narrow operator: unknown channel")
        with self.lock:
            matching = [m for m in self.messages if self._visible(m) and self._matches(m, narrow)]
        anchor_raw = q.get("anchor", "newest")
        anchor = {"newest": 10**12, "first_unread": 10**12, "oldest": 0}.get(anchor_raw)
        anchor = int(anchor_raw) if anchor is None else anchor
        include = q.get("include_anchor", "true") == "true"
        num_before, num_after = int(q.get("num_before", 0)), int(q.get("num_after", 0))
        older = [m for m in matching if m["id"] < anchor]
        newer = [m for m in matching if m["id"] > anchor]
        before = older[-num_before:] if num_before else []
        after = newer[:num_after]
        at = [m for m in matching if m["id"] == anchor and include]
        return _ok(messages=before + at + after, found_oldest=len(before) == len(older),
                   found_newest=len(after) == len(newer), anchor=anchor)

    async def message_get(self, request):
        mid = int(request.match_info["mid"])
        msg = next((m for m in self.messages if m["id"] == mid), None)
        return _ok(message=dict(msg)) if msg else _err("Invalid message(s)")

    async def message_patch(self, request):
        mid = int(request.match_info["mid"])
        msg = next((m for m in self.messages if m["id"] == mid), None)
        if msg is None:
            return _err("Invalid message(s)")
        if msg["sender_id"] != BOT_ID:
            return _err("You don't have permission to edit this message")
        p = await self._params(request)
        if "content" in p:
            msg["content"] = p["content"]
        if "topic" in p:
            msg["subject"] = p["topic"]
        return _ok()

    async def message_delete(self, request):
        mid = int(request.match_info["mid"])
        msg = next((m for m in self.messages if m["id"] == mid), None)
        if msg is None or msg["sender_id"] != BOT_ID:
            return _err("You don't have permission to delete this message")
        self.messages.remove(msg)
        return _ok()

    async def message_post(self, request):
        p = await self._params(request)
        if p.get("type") in ("stream", "channel"):
            st = self.stream(p["to"])
            if st is None:
                return _err("Channel does not exist")
            msg = self.add_message(BOT_ID, p["content"], stream=st["stream_id"], topic=p.get("topic", ""))
        else:
            to = json.loads(p["to"])
            msg = self.add_message(BOT_ID, p["content"], dm=[self.user(t)["user_id"] for t in to])
        return _ok(id=msg["id"])

    async def upload(self, request):
        reader = await request.multipart()
        part = await reader.next()
        name = part.filename or "file"
        await part.read()
        self.uploads.append(name)
        return _ok(uri=f"/user_uploads/2/aa/{len(self.uploads)}/{name}")

    async def register(self, request):
        p = await self._params(request)
        self.registrations.append(json.loads(p.get("event_types", "null")) or [])
        return _ok(queue_id="q1", last_event_id=self.next_event, max_message_length=10000)

    async def events_get(self, request):
        if self.queue_expired:
            self.queue_expired = False
            return _err("Bad event queue ID: q1", 400, "BAD_EVENT_QUEUE_ID")
        last = int(request.query.get("last_event_id", -1))
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            with self.lock:
                pending = [e for e in self.events if e["id"] > last]
            if pending:
                return _ok(events=pending, queue_id="q1")
            await asyncio.sleep(0.1)
        return _ok(events=[{"id": last, "type": "heartbeat"}] if last >= 0 else [], queue_id="q1")

    async def events_delete(self, request):
        return _ok()

    async def test_message(self, request):
        body = await request.json()
        msg = self.add_message(body["sender_id"], body["content"], stream=body.get("stream"),
                               topic=body.get("topic"), dm=body.get("dm"), mentioned=body.get("mentioned", False),
                               flags=body.get("flags"))
        return web.json_response({"id": msg["id"]})

    async def test_state(self, request):
        return web.json_response({"bot_messages": self.bot_messages(), "requests": list(self.requests),
                                  "subscriptions": sorted(self.subs), "uploads": list(self.uploads)})

    def app(self) -> web.Application:
        app = web.Application(middlewares=[self._auth])
        r = app.router
        r.add_get("/api/v1/users/me", self.me)
        r.add_route("*", "/api/v1/users/me/subscriptions", self.subscriptions)
        r.add_get("/api/v1/users/me/{sid:\\d+}/topics", self.topics)
        r.add_get("/api/v1/users", self.users_list)
        r.add_get("/api/v1/users/{spec}", self.user_get)
        r.add_get("/api/v1/streams", self.streams_list)
        r.add_get("/api/v1/streams/{sid:\\d+}", self.stream_get)
        r.add_get("/api/v1/get_stream_id", self.stream_id)
        r.add_get("/api/v1/messages", self.messages_get)
        r.add_post("/api/v1/messages", self.message_post)
        r.add_get("/api/v1/messages/{mid:\\d+}", self.message_get)
        r.add_patch("/api/v1/messages/{mid:\\d+}", self.message_patch)
        r.add_delete("/api/v1/messages/{mid:\\d+}", self.message_delete)
        r.add_post("/api/v1/user_uploads", self.upload)
        r.add_post("/api/v1/register", self.register)
        r.add_get("/api/v1/events", self.events_get)
        r.add_delete("/api/v1/events", self.events_delete)
        r.add_post("/test/message", self.test_message)
        r.add_get("/test/state", self.test_state)
        return app

    # ---- lifecycle -----------------------------------------------------

    def start(self, port: int = 0) -> "FakeZulip":
        """Serve on 127.0.0.1 in a thread of its own; returns once listening."""
        ready = threading.Event()

        def run():
            self._loop = asyncio.new_event_loop()
            self._runner = web.AppRunner(self.app())
            self._loop.run_until_complete(self._runner.setup())
            site = web.TCPSite(self._runner, "127.0.0.1", port)
            self._loop.run_until_complete(site.start())
            self.port = site._server.sockets[0].getsockname()[1]
            ready.set()
            self._loop.run_forever()

        threading.Thread(target=run, daemon=True).start()
        if not ready.wait(10):
            raise RuntimeError("fake Zulip did not start")
        return self

    @property
    def url(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    def stop(self) -> None:
        if self._loop:
            asyncio.run_coroutine_threadsafe(self._runner.cleanup(), self._loop).result(10)
            self._loop.call_soon_threadsafe(self._loop.stop)


if __name__ == "__main__":
    web.run_app(FakeZulip(subscribed=()).app(), host="127.0.0.1", port=int(sys.argv[1]), print=None)
