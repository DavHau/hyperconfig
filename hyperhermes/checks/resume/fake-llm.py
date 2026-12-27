"""An OpenAI-compatible chat endpoint that scripts the turns of ../resume:
the last user message names the scenario, the last message tells the
step. Every request is appended to RECORD (one JSON line: scenario,
step), so the test can count the model calls of each turn.

  "[System note: Your previous turn was interrupted mid-run ..." (the
  auto-continue note, which embeds the original prompt): answer RESUMED-<scenario>.
  "<SCENARIO> <shell command>": call the terminal tool with the command,
  then, once its result is back, answer DONE-<scenario>.
  "SLOWDRAIN-TEST <shell command>": the same, but the answer to the
  command's result takes SLOW_ANSWER_S.
  "DELEG<x>-TEST <child goal> ||| <child goal> ...": call delegate_task
  with one task per goal (a child's goal is itself "<SCENARIO> <command>"),
  then answer DONE-DELEG<x>-TEST.
  A child continued by delegation.auto_resume after a restart gets, in its
  own conversation, the resume message ("Your run was stopped by ...") as
  its next user turn: it runs its original command again (taken from its
  first user turn), recorded as step "resume-tool-call" under its own
  scenario: only its own conversation's history holds that first turn.
  With delegation.resume_in_place (hyperhermes' default) there is no such
  message: the child's transcript ends in the result of the command the
  restart handed over (still running, as a background process), maybe
  followed by one row of news (a steer, the restart note). It waits for
  that process (process_manage), recorded as step "wait-handed-over", and
  answers DONE-<scenario> once it has its result.
  "BG-TEST <command>": start the command as a background terminal job
  (notify_on_complete), then answer DONE-BG-TEST. A background process
  notice (an "[IMPORTANT: Background process" message, one or a batch) is
  answered NOTICE-SEEN and recorded under scenario BG-NOTICE, one step per
  process in it: "exited". (Used by ../core.)
  "[ASYNC DELEGATION ..." (a subagent result delivered to the parent):
  answer GOT-RESULT, recorded under scenario DELEGATION-RESULT.
  "STEER-TEST <task number> <text>": call delegate_task(action='steer') with
  <text> for the subagent that ran that task of the session's FIRST
  dispatch (its subagent_ids), then answer DONE-STEER-TEST.
  A child request whose messages carry a "STEERMARK-<n>" also records
  scenario STEER-SEEN, step "resume-<n>" (in the resume message or beside
  the restart note: a steer stored while the child waited) or "live-<n>"
  (delivered to the running child after a tool result).
"""

import json
import re
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1])
RECORD = sys.argv[2]
MODEL = "fake-model"
NOTE = "previous turn was interrupted mid-run"
SLOW_ANSWER_S = 15
# agent/subagents/auto_resume.py resume_message
RESUME = "Your run was stopped by"
# agent/subagents/resumable.py restart_note, and the effect fence's sentence (continuation.py): news to a child
# resumed in place, no turn of their own.
RESTART_NOTE = "[System note on the restart:"
NEWS = (RESTART_NOTE, "[System note: These calls may already")
# terminal_backends/process_registry_restart.py HANDOVER_NOTE and handover_result_text
HANDED_OVER = ("It was NOT killed: it keeps running", "it was not killed and still runs")


def text_of(content):
    if isinstance(content, list):
        return " ".join(p.get("text", "") for p in content if isinstance(p, dict))
    return content or ""


def plan(messages):
    """(reply text, tool call or None, scenario, step)."""
    # A steer reaches a running child as a user row after its tool result: plan as if it were not there.
    # So does the news row of a child resumed in place.
    while (messages and messages[-1].get("role") == "user"
           and any(mark in text_of(messages[-1].get("content")) for mark in ("STEERMARK-", *NEWS))
           and "STEER-TEST" not in text_of(messages[-1].get("content"))
           and RESUME not in text_of(messages[-1].get("content"))):
        messages = messages[:-1]
    last = messages[-1] if messages else {}
    last_text = text_of(last.get("content"))
    if "[ASYNC DELEGATION" in last_text and last.get("role") == "user":
        return "GOT-RESULT", None, "DELEGATION-RESULT", "result"
    if "[IMPORTANT: Background process" in last_text and last.get("role") == "user":
        return "NOTICE-SEEN", None, "BG-NOTICE", "+".join("exited" for _ in last_text.split("[IMPORTANT: Background process ")[1:])
    # The newest user turn without the auto-resume message that names a scenario (a continued child's: its
    # original task; a transcript repair may have merged the two into one row, then the part before it).
    user = next((t for t in (text_of(m.get("content")).split(RESUME)[0] for m in reversed(messages)
                             if m.get("role") == "user") if "-TEST" in t and RESTART_NOTE not in t), "")
    words = [w for w in user.replace("\n", " ").split(" ") if w]
    scenario = next((w for w in words if w.endswith("-TEST")), "NONE")
    if NOTE in user and last.get("role") == "user":
        return f"RESUMED-{scenario}", None, scenario, "resume"
    call_id = f"call_{int(time.time() * 1000)}"
    if last.get("role") == "tool":
        handed = re.search(r"proc_[0-9a-f]{12}", last_text) if any(h in last_text for h in HANDED_OVER) else None
        if handed:
            args = {"action": "wait", "session_id": handed.group(0), "timeout": 170}
            call = {"id": call_id, "type": "function",
                    "function": {"name": "process_manage", "arguments": json.dumps(args)}}
            return "", call, scenario, "wait-handed-over"
        return f"DONE-{scenario}", None, scenario, "after-tool"
    command = user.split(scenario, 1)[1].strip() if scenario in user else "true"
    if scenario == "STEER-TEST":
        number, text = command.split(" ", 1)
        first = next(text_of(m.get("content")) for m in messages
                     if m.get("role") == "tool" and '"subagent_ids"' in text_of(m.get("content")))
        ids = json.loads("[" + re.search(r'"subagent_ids":\s*\[([^\]]*)\]', first).group(1) + "]")
        args = {"action": "steer", "subagent_id": ids[int(number) - 1], "message": text}
        call = {"id": call_id, "type": "function",
                "function": {"name": "delegate_task", "arguments": json.dumps(args)}}
        return "", call, scenario, "tool-call"
    if scenario.startswith("DELEG"):
        tasks = [{"goal": g.strip(), "context": "scripted child"} for g in command.split("|||")]
        call = {"id": call_id, "type": "function",
                "function": {"name": "delegate_task", "arguments": json.dumps({"tasks": tasks})}}
        return "", call, scenario, "tool-call"
    if scenario == "BG-TEST":
        args = {"command": command, "background": True, "notify_on_complete": True}
        call = {"id": call_id, "type": "function", "function": {"name": "terminal", "arguments": json.dumps(args)}}
        return "", call, scenario, "tool-call"
    call = {"id": call_id, "type": "function",
            "function": {"name": "terminal", "arguments": json.dumps({"command": command, "timeout": 170})}}
    if last.get("role") == "user" and RESUME in last_text:
        # Recorded under its own scenario only when its history holds its first task: its own conversation.
        return "", call, scenario, "resume-tool-call"
    return "", call, scenario, "tool-call"


def steer_marks(messages, scenario):
    """STEERMARK-<n> a child's request carries: ("resume", n) in its resume message, ("live", n) elsewhere."""
    if not scenario.startswith("CHILD"):
        return []
    found = []
    for m in messages:
        if m.get("role") == "system":
            continue
        text = text_of(m.get("content"))
        where = "resume" if RESUME in text or RESTART_NOTE in text else "live"
        found += [(where, n) for n in re.findall(r"STEERMARK-(\d+)", text)]
    return sorted(set(found))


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
        text, call, scenario, step = plan(body.get("messages") or [])
        # Auxiliary calls (title generation and the like) carry no tools: keep them out of the record.
        if body.get("tools"):
            with open(RECORD, "a") as f:
                for one in (step.split("+") if scenario == "BG-NOTICE" else [step]):
                    f.write(json.dumps({"scenario": scenario, "step": one, "at": time.time()}) + "\n")
                for where, n in steer_marks(body.get("messages") or [], scenario):
                    f.write(json.dumps({"scenario": "STEER-SEEN", "step": f"{where}-{n}", "at": time.time()}) + "\n")
        elif call is not None:
            text, call = "title", None
        if (scenario, step) == ("SLOWDRAIN-TEST", "after-tool") and body.get("tools"):
            time.sleep(SLOW_ANSWER_S)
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
