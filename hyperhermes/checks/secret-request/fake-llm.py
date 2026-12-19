"""A scripted OpenAI-compatible model for ../secret-request: the last user message names the step.

  "ASK <name> <host|-> [exec] [link]"   secret_request; then DONE-ASK
  "WAIT <request id>"                   secret_request action=wait; then DONE-WAIT
  "HTTP <url> <secret name>"            secret_http with a Bearer {{secret:name}} header; then DONE-HTTP
  "EXEC <secret name> <command>"        secret_exec env TOKEN=<name>; then DONE-EXEC
  "TOOL <tool name> <json args>"        any tool; then DONE-TOOL
  "RUN <command>"                       terminal(command); then DONE-RUN

Every request body is appended to RECORD whole (one JSON line), so the test can search everything
the model was ever sent for the secret's value.
"""
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1])
RECORD = sys.argv[2]
MODEL = "fake-model"


def text_of(content):
    if isinstance(content, list):
        return " ".join(p.get("text", "") for p in content if isinstance(p, dict))
    return content or ""


def plan(messages):
    last = messages[-1] if messages else {}
    user = next((text_of(m.get("content")) for m in reversed(messages) if m.get("role") == "user"), "")
    words = user.split()
    step = next((w for w in words if w in ("ASK", "WAIT", "RUN", "HTTP", "EXEC", "TOOL")), None)
    if step is None:
        return "nothing to do", None
    if last.get("role") == "tool":
        return f"DONE-{step}", None
    rest = user.split(step, 1)[1].strip()
    if step == "ASK":
        # ASK <name> <host|-> [exec] [link]
        name, host, *mode = rest.split()
        args = {"name": name, "description": f"The {name} for the demo service (Settings > API)",
                "hosts": [] if host == "-" else [host]}
        if "exec" in mode:
            args["exec"] = True
        if "link" in mode:
            args["via"] = "link"
        return "", ("secret_request", args)
    if step == "WAIT":
        return "", ("secret_request", {"action": "wait", "request_id": rest, "timeout_seconds": 5})
    if step == "HTTP":
        # HTTP <url> <secret name>
        url, name = rest.split()
        return "", ("secret_http", {"url": url, "headers": {"Authorization": "Bearer {{secret:%s}}" % name}})
    if step == "EXEC":
        # EXEC <secret name> <command...>
        name, command = rest.split(" ", 1)
        return "", ("secret_exec", {"env": {"TOKEN": name}, "command": command})
    if step == "TOOL":
        # TOOL <name> <json args>
        name, args = rest.split(" ", 1)
        return "", (name, json.loads(args))
    return "", ("terminal", {"command": rest, "timeout": 60})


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
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}"
        with open(RECORD, "ab") as f:
            f.write(raw.replace(b"\n", b" ") + b"\n")
        body = json.loads(raw)
        if not self.path.endswith("/chat/completions"):
            return self._json(404, {"error": {"message": "not found"}})
        text, call = plan(body.get("messages") or [])
        names = {t.get("function", {}).get("name") for t in body.get("tools") or []}
        system = text_of((body.get("messages") or [{}])[0].get("content"))
        if not names and "security reviewer" in system:  # hermes' smart approval of execute_code
            text, call = "APPROVE", None
        elif call and not names:  # an auxiliary call (a title): no tool calls there
            text, call = "title", None
        elif call and call[0] not in names and "tool_call" in names:
            # a plugin tool sits behind hermes' tool_search bridge: called through tool_call, as a
            # model that read the bridge's catalog does
            call = ("tool_call", {"calls": [{"name": call[0], "arguments": call[1]}]})
        tool_call = None
        if call:
            tool_call = {"id": f"call_{int(time.time() * 1000)}", "type": "function",
                         "function": {"name": call[0], "arguments": json.dumps(call[1])}}
        created = int(time.time())
        finish = "tool_calls" if tool_call else "stop"
        usage = {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}
        if not body.get("stream"):
            message = {"role": "assistant", "content": text or None}
            if tool_call:
                message["tool_calls"] = [tool_call]
            return self._json(200, {"id": "chatcmpl-1", "object": "chat.completion", "created": created,
                                    "model": MODEL, "usage": usage,
                                    "choices": [{"index": 0, "finish_reason": finish, "message": message}]})
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        def chunk(delta, finish_reason=None, with_usage=False):
            obj = {"id": "chatcmpl-1", "object": "chat.completion.chunk", "created": created, "model": MODEL,
                   "choices": [{"index": 0, "delta": delta, "finish_reason": finish_reason}]}
            if with_usage:
                obj["usage"] = usage
            self.wfile.write(f"data: {json.dumps(obj)}\n\n".encode())

        chunk({"role": "assistant", "tool_calls": [{"index": 0, **tool_call}]} if tool_call
              else {"role": "assistant", "content": text})
        chunk({}, finish, with_usage=True)
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()


ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
