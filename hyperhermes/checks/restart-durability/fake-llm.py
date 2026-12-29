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
import json, os, re, sys, time, uuid
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

SMOKE = os.environ.get("SMOKE", ".")
LOG = os.path.join(SMOKE, "llm.log")


def text_of(m):
    c = m.get("content")
    if isinstance(c, list):
        return " ".join(p.get("text", "") for p in c if isinstance(p, dict))
    return c or ""


def queued_worker(users, results):
    """WORKER-6: makes the queued command again only when Hermes' note names it as never started."""
    effects = "/var/lib/hermes-v2-effects"
    second = ("terminal", {"command": f"echo second-6 >> {effects}/second-6; echo SECOND-6-OK"})
    if not results:
        return {"tools": [("terminal", {"command": (
            f"echo side-6 >> {effects}/side-6; while [ ! -e {SMOKE}/release-fg ]; do sleep 0.5; done; echo FG-6-DONE"),
            "timeout": 500}), second]}
    if "SECOND-6-OK" in results:
        return {"content": "WORKER-6 FINISHED after both"}
    if "FG-6-DONE" not in results:
        handed = re.search(r"(proc_[0-9a-f]{12})", results)
        if handed:
            return {"tool": ("process_manage", {"action": "wait", "session_id": handed.group(1), "timeout": 600})}
    if "never started" in users and "terminal: echo second-6" in users:
        return {"tool": second}
    return {"content": "WORKER-6 FINISHED without the second command"}


def decide(body):
    msgs = body.get("messages") or []
    tools = body.get("tools") or []
    last = msgs[-1] if msgs else {}
    users = [text_of(m) for m in msgs if m.get("role") == "user"]
    u = users[-1] if users else ""
    allu = " ".join(users)
    if not tools:
        return {"content": "title"}
    names = {t.get("function", {}).get("name") for t in tools}
    # restart-durability-v2 (subtests g-i): DELEGATE-TWO spawns two background children; each child (WORKER-<n>)
    # works multi-turn: step 1 a long foreground command (writes its side effect once, waits for
    # $SMOKE/release-fg, prints FG-<n>-DONE), step 2 a short command, then "WORKER-<n> FINISHED". A child whose
    # transcript holds the restart recovery note answers from its handed-over process (process_manage wait).
    if "DELEGATE-TWO" in u and "delegate_task" in names and last.get("role") != "tool":
        return {"tool": ("delegate_task", {"tasks": [
            {"goal": "WORKER-1: run the long command, then the check, then report"},
            {"goal": "WORKER-2: run the long command, then the check, then report"}], "background": True})}
    # DELEGATE-ERR-<n> (subtest j): WORKER-4 ends as an error through the shutdown, WORKER-5 through its own (both raised
    # by shutdown-error.py inside the gateway; WORKER-5 never gets as far as a request). Two calls: a shared unit's
    # notice would carry the texts of both.
    for n, goal in (("4", "WORKER-4: run the long command, then the check, then report"), ("5", "WORKER-5: fail at once")):
        if f"DELEGATE-ERR-{n}" in u and "delegate_task" in names and last.get("role") != "tool":
            return {"tool": ("delegate_task", {"goal": goal, "background": True})}
    # DELEGATE-QUEUE (subtest k): WORKER-6 asks for two commands in one reply, the second waits behind the first.
    if "DELEGATE-QUEUE" in u and "delegate_task" in names and last.get("role") != "tool":
        return {"tool": ("delegate_task", {"goal": "WORKER-6: run the long command and the one after it, then report",
                                           "background": True})}
    # CONTINUE-BY-HAND <subagent id> (subtest i): the parent continues a finished child with a new long command.
    # That child's messages before the new brief belong to its first run and are left out.
    by_hand = re.search(r"CONTINUE-BY-HAND (\S+)", u)
    if by_hand and "delegate_task" in names and last.get("role") != "tool":
        return {"tool": ("delegate_task", {"action": "continue", "subagent_id": by_hand.group(1), "background": True,
                                           "message": "WORKER-3: run the long command, then the check, then report"})}
    if "DELEGATE-TWO" not in allu:
        brief = next((i for i in range(len(msgs) - 1, -1, -1)
                      if msgs[i].get("role") == "user" and "WORKER-3: run" in text_of(msgs[i])), None)
        if brief is not None:
            msgs = msgs[brief:]
            allu = " ".join(text_of(m) for m in msgs if m.get("role") == "user")
    w = re.search(r"WORKER-(\d)", allu)
    if w and "DELEGATE-TWO" not in allu:
        n = w.group(1)
        tool_texts = [text_of(m) for m in msgs if m.get("role") == "tool"]
        joined = "\n".join(tool_texts)
        if n == "6":
            return queued_worker(allu, joined)
        if f"CHECK-{n}-OK" in joined:
            return {"content": f"WORKER-{n} FINISHED after FG-{n}-DONE"}
        if f"FG-{n}-DONE" in joined:
            return {"tool": ("terminal", {"command": f"echo CHECK-{n}-OK"})}
        handed = re.search(r"(proc_[0-9a-f]{12})", joined)
        prev_call = next((m.get("tool_calls") for m in reversed(msgs) if m.get("role") == "assistant" and m.get("tool_calls")), None)
        prev_name = (prev_call or [{}])[0].get("function", {}).get("name") if prev_call else None
        if handed and (prev_name == "process_manage" or "KILLED by the restart" in joined) and last.get("role") == "tool" \
                or "Command terminated by signal 15" in text_of(last) and last.get("role") == "tool":
            # the command died with the container (its kill recorded, or the hand-over says so): check what it
            # did, finish the rest without repeating the side effect
            return {"tool": ("terminal", {"command": (
                f"grep -qx side-{n} /var/lib/hermes-v2-effects/side-{n} || echo side-{n} >> /var/lib/hermes-v2-effects/side-{n}; "
                f"while [ ! -e {SMOKE}/release-fg ]; do sleep 0.5; done; echo FG-{n}-DONE rerun"), "timeout": 500})}
        if handed and last.get("role") in ("tool", "user"):
            return {"tool": ("process_manage", {"action": "wait", "session_id": handed.group(1), "timeout": 600})}
        if last.get("role") == "tool":
            return {"content": f"WORKER-{n} confused: {text_of(last)[:200]}"}
        # Requests are logged when answered: mark the long call's dispatch now.
        with open(os.path.join(SMOKE, "started.log"), "a") as f:
            f.write(f"FG-{n}\n")
        return {"tool": ("terminal", {"command": (
            f"echo side-{n} >> /var/lib/hermes-v2-effects/side-{n}; echo FG-{n}-START; "
            f"while [ ! -e {SMOKE}/release-fg ]; do sleep 0.5; done; echo FG-{n}-DONE"), "timeout": 500})}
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
    if "KERNEL-CELL" in u and "execute_code" in {t.get("function", {}).get("name") for t in tools}:
        return {"tool": ("execute_code", {"code": (
            "import os, subprocess\n"
            "subprocess.Popen(['sleep', '777'], start_new_session=True)\n"
            "print('KERNEL-IN', open('/proc/self/cgroup').read().strip().rsplit('/', 1)[-1],\n"
            "      'bus', 'DBUS_SESSION_BUS_ADDRESS' in os.environ)")})}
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
    if "[ASYNC DELEGATION" in u:  # a result for the parent: it names the child's goal
        return {"content": "pong: " + u[:200]}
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
        # the tail of each request, apart from llm.log (whose lines the test counts)
        with open(os.path.join(SMOKE, "requests.log"), "a") as f:
            f.write(json.dumps([(m.get("role"), text_of(m)[:200]) for m in (body.get("messages") or [])[-4:]]) + "\n")
        cid = "chatcmpl-" + uuid.uuid4().hex[:12]
        calls = d.get("tools") or ([d["tool"]] if "tool" in d else [])
        if calls:
            msg = {"role": "assistant", "content": None, "tool_calls": [
                {"id": "call_" + uuid.uuid4().hex[:8], "type": "function",
                 "function": {"name": name, "arguments": json.dumps(args)}} for name, args in calls]}
            fr = "tool_calls"
        else:
            msg = {"role": "assistant", "content": d["content"]}
            fr = "stop"
        usage = {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15}
        if body.get("stream"):
            self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
            delta = dict(msg)
            if "tool_calls" in delta:
                delta["tool_calls"] = [dict(c, index=i) for i, c in enumerate(delta["tool_calls"])]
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
