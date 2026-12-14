#!/usr/bin/env python3
"""Fake OpenAI-compatible LLM for the hermes v1 smoke test.

Last user message triggers (first matching wins):
  DELEGATE-SLOW  -> delegate_task(background) whose child goal contains CHILD-SLOW
  CHILD-SLOW     -> (child) answers only after $SMOKE/release exists (poll 1 s), then "child done"
  TURN-SLOW      -> answers only after $SMOKE/release-turn exists (start noted in $SMOKE/started.log)
  TOOL-LOOP      -> runs a 2 s terminal tool per step (each step noted in $SMOKE/ticks) until
                    $SMOKE/release-turn exists, then "turn done" ("RESUMED-TURN: loop done" when
                    the history holds a restart recovery note)
  BG-JOB         -> terminal(background): sleep 150; echo BGOUT-42
  PUSH <dir>     -> terminal: git push in <dir> (push to main of a local bare repo)
  anything else  -> "pong: <text>"
After a tool result arrives the model answers "ok after tool: <first 300 chars of result>".
Requests without tools (titles, aux) get "title".
Every request is logged (one JSON line) to $SMOKE/llm.log.
"""
import json, os, sys, time, uuid
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

SMOKE = os.environ.get("SMOKE", ".")
LOG = os.path.join(SMOKE, "llm.log")


def text_of(m):
    c = m.get("content")
    if isinstance(c, list):
        return " ".join(p.get("text", "") for p in c if isinstance(p, dict))
    return c or ""


def decide(body):
    msgs = body.get("messages") or []
    tools = body.get("tools") or []
    last = msgs[-1] if msgs else {}
    users = [text_of(m) for m in msgs if m.get("role") == "user"]
    u = users[-1] if users else ""
    allu = " ".join(users)
    if not tools:
        return {"content": "title"}
    if "TOOL-LOOP" in allu and last.get("role") == "tool" or "TOOL-LOOP" in u or ("TOOL-LOOP" in allu and "interrupted" in u):
        # a turn that keeps running tools until $SMOKE/release-turn exists; each tool appends a tick
        if os.path.exists(os.path.join(SMOKE, "release-turn")):
            return {"content": "RESUMED-TURN: loop done" if "interrupted" in allu else "turn done"}
        with open(os.path.join(SMOKE, "ticks"), "a") as f:  # the agent's user cannot write here
            f.write("tick\n")
        return {"tool": ("terminal", {"command": "sleep 2; echo ok"})}
    if last.get("role") == "tool":
        return {"content": "ok after tool: " + text_of(last)[:300]}
    if "BGOUT-42" in u:
        return {"content": "saw BGOUT-42"}
    if "BG-JOB" in u and "terminal" in {t.get("function", {}).get("name") for t in tools}:
        return {"tool": ("terminal", {"command": "sleep 150; echo BGOUT-42", "background": True,
                                      "notify_on_complete": True})}
    if "hello again" in u:
        return {"content": "pong: hello again" + (" (with resume note)" if "interrupted" in u else "")}
    if "previous turn was interrupted" in u or "interrupted by a gateway restart" in u:
        return {"content": "RESUMED-TURN: continued after restart"}
    if "TURN-SLOW" in u:
        # Requests are logged when answered: mark the start now.
        with open(os.path.join(SMOKE, "started.log"), "a") as f:
            f.write("TURN-SLOW\n")
        rel = os.path.join(SMOKE, "release-turn")
        for _ in range(900):
            if os.path.exists(rel):
                break
            time.sleep(1)
        return {"content": "turn done"}
    if "CHILD-SLOW" in allu and "DELEGATE-SLOW" not in u:
        rel = os.path.join(SMOKE, "release")
        for _ in range(900):
            if os.path.exists(rel):
                break
            time.sleep(1)
        return {"content": "child done"}
    names = {t.get("function", {}).get("name") for t in tools}
    if "DELEGATE-SLOW" in u and "delegate_task" in names:
        return {"tool": ("delegate_task", {"goal": "CHILD-SLOW: wait for release, then say child done", "background": True})}
    import re
    m = re.search(r"PUSH (/\S+)", u)
    if m and "terminal" in names:
        d = m.group(1)
        return {"tool": ("terminal", {"command": f"cd {d} && git push origin HEAD:main 2>&1; echo rc=$?"})}
    return {"content": "pong: " + u[:200]}


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        b = json.dumps({"object": "list", "data": [{"id": "fake-model", "object": "model", "owned_by": "smoke"}]}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(n) or b"{}")
        d = decide(body)
        with open(LOG, "a") as f:
            f.write(json.dumps({"t": time.time(), "path": self.path, "n_msgs": len(body.get("messages") or []),
                                "tools": len(body.get("tools") or []), "decision": d,
                                "last_user": ([text_of(m) for m in (body.get("messages") or []) if m.get("role") == "user"] or [""])[-1][:80]}) + "\n")
        cid = "chatcmpl-" + uuid.uuid4().hex[:12]
        if "tool" in d:
            name, args = d["tool"]
            msg = {"role": "assistant", "content": None, "tool_calls": [{"id": "call_" + uuid.uuid4().hex[:8], "type": "function", "function": {"name": name, "arguments": json.dumps(args)}}]}
            fr = "tool_calls"
        else:
            msg = {"role": "assistant", "content": d["content"]}
            fr = "stop"
        usage = {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15}
        if body.get("stream"):
            self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
            delta = dict(msg)
            if "tool_calls" in delta:
                delta["tool_calls"] = [dict(delta["tool_calls"][0], index=0)]
            for ch in ({"index": 0, "delta": delta, "finish_reason": None}, {"index": 0, "delta": {}, "finish_reason": fr}):
                ev = {"id": cid, "object": "chat.completion.chunk", "created": int(time.time()), "model": "fake-model", "choices": [ch]}
                self.wfile.write(b"data: " + json.dumps(ev).encode() + b"\n\n")
            ev = {"id": cid, "object": "chat.completion.chunk", "created": int(time.time()), "model": "fake-model", "choices": [], "usage": usage}
            self.wfile.write(b"data: " + json.dumps(ev).encode() + b"\n\n")
            self.wfile.write(b"data: [DONE]\n\n"); self.wfile.flush()
        else:
            b = json.dumps({"id": cid, "object": "chat.completion", "created": int(time.time()), "model": "fake-model",
                            "choices": [{"index": 0, "message": msg, "finish_reason": fr}], "usage": usage}).encode()
            self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
