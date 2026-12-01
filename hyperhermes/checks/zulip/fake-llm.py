"""An OpenAI-compatible chat endpoint scripting the turns of ../zulip.

The scenario is the word ending in -TEST in the NEW message of the turn (the
text after hermes' "[New message]" marker, so a context block's words never
count):
  TOOL-TEST   calls zulip_list_streams first, then answers DONE-TOOL-TEST
  ALLOW-TEST  calls zulip_allowlist add 40, then answers ALLOWED-TEST
  any other   answers REPLY-<scenario>

Every tool-bearing request is appended to RECORD as one JSON line: the
scenario, the step, the last user message, the offered tool names and the
last tool result (the Zulip tools may be offered only through hermes'
tool_search/tool_call, yet a direct call of one runs it).
"""

import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1])
RECORD = sys.argv[2]
MODEL = "fake-model"
CALLS = {
    "TOOL-TEST": ("zulip_list_streams", {}),
    "ALLOW-TEST": ("zulip_allowlist", {"action": "add", "user": "40"}),
}


def text_of(content):
    if isinstance(content, list):
        return " ".join(p.get("text", "") for p in content if isinstance(p, dict))
    return content or ""


def plan(messages, offered):
    users = [text_of(m.get("content")) for m in messages if m.get("role") == "user"]
    last_user = users[-1] if users else ""
    new = last_user.rsplit("[New message]", 1)[-1]
    scenario = next((w.strip(".,:;!?") for w in new.split() if w.strip(".,:;!?").endswith("-TEST")), "NONE")
    last = messages[-1] if messages else {}
    if last.get("role") == "tool":
        if scenario == "ALLOW-TEST":
            return f"ALLOWED-TEST {text_of(last.get('content'))[:300]}", None, scenario, "after-tool", last_user
        return f"DONE-{scenario}", None, scenario, "after-tool", last_user
    if scenario in CALLS:
        name, args = CALLS[scenario]
        # Plugin tools sit behind hermes' tool-search bridge (tools/tool_search.py).
        if name not in offered and "tool_call" in offered:
            name, args = "tool_call", {"calls": [{"name": name, "arguments": args}]}
        call = {"id": f"call_{int(time.time() * 1000)}", "type": "function",
                "function": {"name": name, "arguments": json.dumps(args)}}
        return "", call, scenario, "tool-call", last_user
    return f"REPLY-{scenario}", None, scenario, "answer", last_user


class Handler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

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
        messages = body.get("messages") or []
        tools = body.get("tools") or []
        names = [t.get("function", {}).get("name") for t in tools]
        text, call, scenario, step, last_user = plan(messages, names)
        if tools:
            last = messages[-1] if messages else {}
            result = text_of(last.get("content")) if last.get("role") == "tool" else None
            # The bridge's catalog listing names the deferred tools.
            listed = [n for n in ("zulip_list_streams", "zulip_allowlist") if n in json.dumps(tools)]
            with open(RECORD, "a") as f:
                f.write(json.dumps({"scenario": scenario, "step": step, "user": last_user, "tools": names,
                                    "listed": listed, "tool_result": result, "at": time.time()}) + "\n")
        else:
            text, call = "title", None
        created = int(time.time())
        finish = "tool_calls" if call else "stop"
        usage = {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}
        if not body.get("stream"):
            message = {"role": "assistant", "content": text or None}
            if call:
                message["tool_calls"] = [call]
            return self._json(200, {
                "id": "chatcmpl-1", "object": "chat.completion", "created": created, "model": MODEL,
                "choices": [{"index": 0, "finish_reason": finish, "message": message}], "usage": usage})
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        def chunk(delta, finish_reason=None, with_usage=False):
            obj = {"id": "chatcmpl-1", "object": "chat.completion.chunk", "created": created, "model": MODEL,
                   "choices": [{"index": 0, "delta": delta, "finish_reason": finish_reason}]}
            if with_usage:
                obj["usage"] = usage
            self.wfile.write(f"data: {json.dumps(obj)}\n\n".encode())

        if call:
            chunk({"role": "assistant", "tool_calls": [{"index": 0, **call}]})
        else:
            chunk({"role": "assistant", "content": text})
        chunk({}, finish, with_usage=True)
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()


ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
