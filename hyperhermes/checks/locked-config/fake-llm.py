"""An OpenAI-compatible chat endpoint that answers every request with
REPLY and records the Authorization header it got, so the test sees which
key hermes sent. Streams when asked to. A user message with a line
`CALL <tool> <json arguments>` gets that tool call once; the answer after it
is REPLY and the tool's result."""

import json
import re
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1])
RECORD = sys.argv[2]
REPLY = "locked-pong"
MODEL = "fake-model"


def text(message):
    content = message.get("content") or ""
    if isinstance(content, list):
        content = " ".join(p.get("text", "") for p in content if isinstance(p, dict))
    return content


CALL = re.compile(r"^CALL (\S+) (.*)$", re.M)


def decide(messages):
    """(reply, tool call or None)"""
    asked = [i for i, m in enumerate(messages) if m.get("role") == "user" and CALL.search(text(m))]
    if not asked:
        return REPLY, None
    after = messages[asked[-1] + 1:]
    results = [text(m) for m in after if m.get("role") == "tool"]
    if results:
        return f"{REPLY} {results[-1]}", None
    if any(m.get("tool_calls") for m in after):
        return f"{REPLY} no result", None
    name, args = CALL.search(text(messages[asked[-1]])).groups()
    return None, {"id": "call_1", "type": "function", "function": {"name": name, "arguments": args}}


class Handler(BaseHTTPRequestHandler):
    def _json(self, status, obj):
        body = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.rstrip("/").endswith("/models"):
            return self._json(200, {"object": "list", "data": [{"id": MODEL, "object": "model"}]})
        self._json(404, {"error": {"message": "not found"}})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
        if not self.path.endswith("/chat/completions"):
            return self._json(404, {"error": {"message": "not found"}})
        with open(RECORD, "a") as f:
            f.write(self.headers.get("Authorization", "") + "\n")
        created = int(time.time())
        reply, call = decide(body.get("messages") or [])
        message = {"role": "assistant", "content": reply}
        if call:
            message["tool_calls"] = [call]
        finish = "tool_calls" if call else "stop"
        if not body.get("stream"):
            return self._json(200, {
                "id": "chatcmpl-1", "object": "chat.completion", "created": created, "model": MODEL,
                "choices": [{"index": 0, "finish_reason": finish, "message": message}],
                "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2},
            })
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        def chunk(delta, finish=None, usage=None):
            obj = {"id": "chatcmpl-1", "object": "chat.completion.chunk", "created": created, "model": MODEL,
                   "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
            if usage:
                obj["usage"] = usage
            self.wfile.write(f"data: {json.dumps(obj)}\n\n".encode())

        if call:
            message["tool_calls"] = [{**call, "index": 0}]
        chunk(message)
        chunk({}, finish, {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2})
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()


ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
