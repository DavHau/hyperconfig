"""Fake Anthropic Messages API (streaming) for afk/omp restart tests.

Script, by the last message:
  - a user message with SUBTASK: a `task` call starting one subagent
    (LongSub) whose task is LONGTOOL;
  - a user message with READPARENT: a `task` call starting one subagent
    (ReadSub) whose task is READSUB;
  - a user message with READSUB: a `read` of $FAKE_READ (missing at first:
    the read fails);
  - in ReadSub's conversation, a tool result without READ-ME-CONTENT (its
    read failed): no answer, ever (a model call in flight when the container
    restarts); with READ-ME-CONTENT (`--restore` replayed the read, the file
    exists now): text SUB-RESTORED;
  - a user message with LONGTOOL[:name]: a js `eval` call that marks
    $HOME/<name or longtool>.started and sleeps 600 s (a long-running tool
    that changes things: it must never run again on its own);
  - a user message with ROOTHANG: no answer, ever, until $FAKE_RELEASE
    exists (the root's model call in flight when the container restarts);
    then (a restore re-running the call) text ROOT-RESTORED;
  - contains "[restart]" in LongSub's conversation (its LONGTOOL task, not
    the parent's SUBTASK; the notice afk's patched `omp --restore` gives a session
    whose cut-off call it did not run again): text SUB-CONTINUED (the revived
    subagent finishes its own transcript; afk's subagents are unstructured,
    without `task.structured` they have no `yield` tool and their final
    message is the result);
  - contains SUB-CONTINUED (the parent receives the revived subagent's
    result as its job's delivery): text PARENT-GOT-SUB;
  - contains "[restart]" (omp-resume's notice): text NOTICE-SEEN;
  - anything else: text idle-ok.
Every request's last message, its earlier prompts ("first") and the answer
are appended to $FAKE_LOG.
"""
import itertools
import json
import os
import re
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG = os.environ.get("FAKE_LOG", "/tmp/fake-llm.log")
READ = os.environ.get("FAKE_READ", "/tmp/readme.txt")
RELEASE = os.environ.get("FAKE_RELEASE", "/tmp/roothang.release")
IDS = itertools.count(1)


def ev(name, data):
    return f"event: {name}\ndata: {json.dumps(data)}\n\n".encode()


def text_of(msg):
    c = msg.get("content")
    if isinstance(c, str):
        return c
    out = []
    for p in c or []:
        if p.get("type") == "text":
            out.append(p.get("text", ""))
        elif p.get("type") == "tool_result":
            out.append(json.dumps(p.get("content")))
    return "\n".join(out)


def is_tool_result(msg):
    c = msg.get("content")
    return isinstance(c, list) and any(isinstance(p, dict) and p.get("type") == "tool_result" for p in c)


def script(msgs):
    """(tool, reply, hang)"""
    last = msgs[-1] if msgs else {}
    text = text_of(last)
    prompts = [text_of(m) for m in msgs if m.get("role") == "user" and not is_tool_result(m)]
    if ("[restart]" in text and any("LONGTOOL in a subagent" in p for p in prompts)
            and not any("SUBTASK" in p for p in prompts)):
        return None, "SUB-CONTINUED", False
    if "SUB-CONTINUED" in text:
        return None, "PARENT-GOT-SUB", False
    if "[restart]" in text:
        return None, "NOTICE-SEEN", False
    if "title-request" in text or "routing hint" in text:
        return None, "t", False
    if is_tool_result(last):
        if any("READSUB" in p for p in prompts):
            return (None, "SUB-RESTORED", False) if "READ-ME-CONTENT" in text else (None, None, True)
        return None, "idle-ok", False
    if "ROOTHANG" in text and not is_tool_result(last):
        return (None, "ROOT-RESTORED", False) if os.path.exists(RELEASE) else (None, None, True)
    if "READSUB" in text:
        return ("read", {"path": READ}), None, False
    if "SUBTASK" in text and "LONGTOOL" not in text:
        return ("task", {"i": "sub", "context": "test", "tasks": [
            {"task": "LONGTOOL in a subagent", "solutionSpace": "none", "isolated": False, "name": "LongSub"}]}), None, False
    if "READPARENT" in text:
        return ("task", {"i": "sub", "context": "test", "tasks": [
            {"task": "READSUB in a subagent", "solutionSpace": "none", "isolated": False, "name": "ReadSub"}]}), None, False
    m = re.search(r"LONGTOOL(?::(\w+))?", text)
    if m:
        name = m.group(1) or "longtool"
        return ("eval", {"language": "js", "title": "long", "timeout": 0, "code":
                         f"await Bun.write(process.env.HOME + '/{name}.started', 'x'); await Bun.sleep(600000);"}), None, False
    return None, "idle-ok", False


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        body = json.dumps({"data": [{"id": "claude-opus-5-5", "type": "model"}], "has_more": False}).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        n = int(self.headers.get("content-length", 0))
        req = json.loads(self.rfile.read(n) or b"{}")
        msgs = req.get("messages", [])
        last = msgs[-1] if msgs else {}
        tool, reply, hang = script(msgs)
        with open(LOG, "a") as f:
            # the conversation's earlier prompts (which session this is), not the last message
            first = " | ".join(text_of(m)[:200] for m in msgs[:-1] if m.get("role") == "user" and not is_tool_result(m))
            f.write(json.dumps({"path": self.path, "role": last.get("role"), "text": text_of(last)[:8000],
                                "first": first[:2000],
                                "tool": tool and tool[0], "reply": reply, "hang": hang}) + "\n")
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.end_headers()
        w = self.wfile.write
        w(ev("message_start", {"type": "message_start", "message": {
            "id": "msg_1", "type": "message", "role": "assistant", "model": req.get("model", "m"),
            "content": [], "stop_reason": None, "stop_sequence": None,
            "usage": {"input_tokens": 1, "output_tokens": 1}}}))
        self.wfile.flush()
        if hang:
            time.sleep(600)
            return
        if tool:
            w(ev("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {
                "type": "tool_use", "id": f"toolu_{next(IDS)}", "name": tool[0], "input": {}}}))
            w(ev("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {
                "type": "input_json_delta", "partial_json": json.dumps(tool[1])}}))
            stop = "tool_use"
        else:
            w(ev("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {
                "type": "text", "text": ""}}))
            w(ev("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {
                "type": "text_delta", "text": reply}}))
            stop = "end_turn"
        w(ev("content_block_stop", {"type": "content_block_stop", "index": 0}))
        w(ev("message_delta", {"type": "message_delta", "delta": {"stop_reason": stop, "stop_sequence": None},
                               "usage": {"output_tokens": 1}}))
        w(ev("message_stop", {"type": "message_stop"}))
        self.wfile.flush()


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 18556), H).serve_forever()
