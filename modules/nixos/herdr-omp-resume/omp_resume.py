"""omp-resume: bring an omp/afk session back in a herdr pane after a restart.

herdr (../herdr-jj.nix, ../herdr-package.nix) restores its workspaces, tabs
and panes with their cwd after its server restarts (a container restart, a
reboot), and for a pane that ran omp it types `omp-resume <session.jsonl>`
into the pane's fresh shell. This picks the harness from the session's path
(afk's profile -> `afk`, another named profile -> `omp --profile=<p>`, else
bare `omp`), reads the session file and:

  - idle when it stopped (its last turn had finished, Dave stopped it with
    Esc, a provider error left it waiting for him, or it was quit on
    purpose): no omp is started. The pane shows `restored session <title>:
    press Enter to resume` and execs `--resume` on Enter (a restore at boot
    starts nothing for the sessions nobody works in: som's memory). Ctrl+C or
    Ctrl+D dismisses it (logged, so the miss check does not count it).
  - busy when it stopped (a model turn or tool calls in flight, background
    jobs or subagents whose result never came; whether omp recorded its exit
    on SIGHUP/SIGTERM or was killed outright): it starts at once, with a
    notice queued after it (./omp-resume-notice.ts) saying it was
    interrupted by a restart, what was running (tool calls with their
    commands, background jobs, subagents and their transcripts), and to
    check the state before doing anything again. How it starts depends on
    what omp would run again on its own:
      - `--restore` (omp's own continuation: it re-runs the interrupted turn,
        re-executing an interrupted tool batch, and revives the interrupted
        subagents, which do the same) only when every tool call it would
        re-execute, the root's and every interrupted subagent's, is strictly
        read-only (READ_ONLY). The subagents are every transcript omp would
        revive, of any age (`interrupted_subagents`): one an earlier restart
        left mid-bash is still revived by a later `--restore`;
      - else `--resume`: nothing re-runs by itself, no subagent is revived;
        the notice lists the subagents as not revived with their pending
        commands, and the model checks the state first.

A non-path session reference (`omp-resume <id>`) execs `omp --resume=<id>`,
as herdr does without the patch.

`omp-resume check` (run as the user, by the host's recurring-tasks exporter
through the guest) counts the misses: a pane herdr still holds an omp session
for while no live process has that session file open or on its command line,
once the herdr server has been up for GRACE seconds; or herdr's saved panes
hold sessions but no herdr server runs while herdr-resume (./default.nix)
failed or never started it. Not misses: sessions whose file or pane cwd is
gone (`unrecoverable`: nothing can bring them back), sessions Dave dismissed
at the Enter prompt, and a server Dave stopped (herdr-resume ended cleanly).
JSON on stdout.

Every decision is appended to ~/.local/state/omp-resume/log.jsonl.
"""
import json
import os
import re
import subprocess
import sys
import time

GRACE = 10 * 60
MAX_LIST = 12
NOTICE_TAG = "[restart]"
# the omp hook delivering the notice (./omp-resume-notice.ts); the store path in the package
NOTICE_HOOK = os.environ.get("OMP_RESUME_HOOK") or os.path.join(os.path.dirname(os.path.abspath(__file__)), "omp-resume-notice.ts")

# omp 18.20's tools that only read: replaying one changes nothing (omp's own
# READ_ONLY_TOOL_NAMES in task/read-only-policy.ts, minus the ones that write
# state: todo, memory_edit, retain, checkpoint, rewind, ask). lsp only with
# its read-only actions (lsp/servers.ts LSP_READONLY_ACTIONS).
READ_ONLY = {"read", "grep", "glob", "find", "ast_grep", "wait", "web_search", "recall", "reflect", "yield"}
LSP_READ_ONLY = {"diagnostics", "definition", "type_definition", "implementation", "references", "hover",
                 "symbols", "status", "capabilities"}


# ---- reading a session -------------------------------------------------------

def read_entries(path):
    """The session's entries we need, in order (cheap prefilter per line)."""
    out = []
    with open(path, "rb") as f:
        for raw in f:
            if b'"type":"message"' not in raw and b'"session_exit"' not in raw and b'"custom_message"' not in raw:
                continue
            try:
                e = json.loads(raw)
            except ValueError:
                continue
            t = e.get("type")
            if t == "message":
                m = e.get("message") or {}
                out.append({"kind": "message", "role": m.get("role"), "stop": m.get("stopReason"),
                            "error": m.get("errorMessage"), "content": m.get("content"),
                            "details": m.get("details"), "tool": m.get("toolName"),
                            "call_id": m.get("toolCallId"), "is_error": m.get("isError") is True})
            elif t == "custom" and e.get("customType") == "session_exit":
                d = e.get("data")
                # omp's readSessionExit: anything else is no exit record to it
                if (isinstance(d, dict) and isinstance(d.get("reason"), str) and isinstance(d.get("recordedAt"), str)
                        and d.get("kind") in ("normal", "signal", "fatal", "process_exit")):
                    out.append({"kind": "exit", "data": d})
            elif t == "custom_message":
                out.append({"kind": "custom", "type": e.get("customType"), "details": e.get("details"),
                            "content": e.get("content")})
    return out


def read_header(path):
    """The session header (first line): title, cwd."""
    try:
        with open(path, "rb") as f:
            h = json.loads(f.readline() or b"{}")
        return h if isinstance(h, dict) else {}
    except (OSError, ValueError):
        return {}


def tool_calls(msg):
    """omp's isToolCallContent (session/exit-diagnostics.ts)."""
    c = msg.get("content")
    return [p for p in c if isinstance(p, dict) and p.get("type") == "toolCall"
            and (isinstance(p.get("name"), str) or isinstance(p.get("id"), str))] if isinstance(c, list) else []


def stopped(msg):
    """An assistant message that ended aborted or with an error: Dave's Esc (during a tool or the model's
    reply) or a provider error waiting for him. A turn that is over, not one in flight."""
    return msg is not None and msg["role"] == "assistant" and msg.get("stop") in ("aborted", "error")


SETTLED = re.compile(r"\b(completed|failed|cancelled|canceled|aborted|killed|already)\b")


def text_of(e):
    c = e.get("content")
    if isinstance(c, str):
        return c
    if isinstance(c, list):
        return "\n".join(p.get("text", "") for p in c if isinstance(p, dict) and isinstance(p.get("text"), str))
    return ""


def lost_jobs(entries):
    """Background jobs (async bash/eval, task subagents) the most recent process started and never
    settled: [(id, type, label)]. Ids restart per process (bg_1, ...), so the set restarts at every
    recorded exit: what was running at the last exit is what that stop lost; with messages after the
    last exit (a later process, killed without a record) it is what that process had running. A job
    counts as settled once a later delivery (async-result) or tool result (wait, poll, cancel, ...)
    names it with a final status."""
    running, at_exit, after_exit = {}, {}, False
    for e in entries:
        if e["kind"] == "exit":
            at_exit, running, after_exit = dict(running), {}, False
            continue
        if e["kind"] == "message" and new_work(e):
            # new work: a later process (the abort tail a signal stop writes after its exit record is not)
            after_exit = True
        details = e.get("details") if isinstance(e.get("details"), dict) else {}
        if e["kind"] == "message" and e["role"] == "toolResult":
            a = details.get("async")
            if isinstance(a, dict) and a.get("state") == "running" and isinstance(a.get("jobId"), str):
                running[a["jobId"]] = (a.get("type") or e.get("tool") or "job", label_of(e))
                continue
        if not running:
            continue
        for j in details.get("jobs") or []:
            if isinstance(j, dict) and j.get("jobId") in running:
                running.pop(j["jobId"])
        if e["kind"] == "custom" or (e["kind"] == "message" and e["role"] == "toolResult"):
            text = text_of(e)
            for jid in [j for j in running if j in text]:
                for m in re.finditer(r"\b" + re.escape(jid) + r"\b", text):
                    if SETTLED.search(text[m.end():m.end() + 200]):
                        running.pop(jid, None)
                        break
    return [(i, t, lbl) for i, (t, lbl) in (running if after_exit else at_exit).items()]


def label_of(e):
    d = e.get("details") or {}
    for key in ("command", "label"):
        if isinstance(d.get(key), str):
            return d[key]
    cells = d.get("cells")
    if isinstance(cells, list) and cells and isinstance(cells[0], dict) and isinstance(cells[0].get("code"), str):
        return cells[0]["code"]
    prog = d.get("progress")
    if isinstance(prog, list) and prog and isinstance(prog[0], dict) and isinstance(prog[0].get("task"), str):
        return prog[0]["task"]
    return ""


def iso_ts(s):
    try:
        from datetime import datetime
        return datetime.fromisoformat(str(s).replace("Z", "+00:00")).timestamp()
    except ValueError:
        return 0.0


INTERRUPTED_TURN_ERROR = "Previous OMP process exited before completing the turn."


def restorable(entries):
    """Will `omp --restore` go on with this transcript's turn? (omp's hasRestorableTurn /
    findUnfinishedTurn with assumeExit, on read_entries' entries).

    Note omp's rule (unlike `assess`) counts an assistant tail cut off with tool calls as unfinished
    even after Dave's Esc; `replay_calls` lists what it would then run again."""
    for e in reversed(entries):
        if e["kind"] == "exit" and e["data"].get("kind") == "normal":
            return False
        if e["kind"] != "message":
            continue
        if e["role"] == "assistant" and e.get("stop") == "aborted" and e.get("error") == INTERRUPTED_TURN_ERROR:
            return True
        break
    msgs = [i for i, e in enumerate(entries) if e["kind"] == "message"]
    exits = [i for i, e in enumerate(entries) if e["kind"] == "exit"]
    if not msgs:
        return False
    tail = entries[msgs[-1]]
    if exits and msgs[-1] < exits[-1]:
        data = entries[exits[-1]]["data"]
        if data.get("kind") == "normal" and not data.get("pendingToolCalls"):
            return False
    if tail["role"] == "assistant" and not tool_calls(tail):
        return False
    if tail["role"] == "toolResult":
        prev = next((entries[i] for i in reversed(msgs[:-1]) if entries[i]["role"] == "assistant"), None)
        if prev is not None and prev.get("stop") in ("error", "aborted"):
            return False
    return True


def replay_calls(entries):
    """The tool calls `omp --restore` would execute again for this transcript, [{name, args}]: the
    interrupted calls (`interrupted_calls`) of a restorable turn (omp records them as errors, then its
    retry strips an all-error batch and re-runs it, turn-recovery.ts toolReplayStart). Conservative:
    a batch with only some calls failed counts whole (omp would not replay it, the model decides)."""
    return interrupted_calls(entries) if restorable(entries) else []


def interrupted_calls(entries):
    """The last tool batch's calls without a successful result, plus what the last exit record names
    as pending, [{name, args}]; empty when the last turn ended with a reply or at a prompt."""
    out, seen = [], set()

    def add(name, args, cid):
        key = cid or (name, json.dumps(args, sort_keys=True, default=str))
        if key not in seen:
            seen.add(key)
            out.append({"name": str(name or "?"), "args": args if isinstance(args, dict) else {}})

    exits = [i for i, e in enumerate(entries) if e["kind"] == "exit"]
    # the last exit record speaks for the last process only when nothing it did not write follows it
    if exits and not any(e["kind"] == "message" and new_work(e) for e in entries[exits[-1]:]):
        for p in entries[exits[-1]]["data"].get("pendingToolCalls") or []:
            if isinstance(p, dict):
                add(p.get("toolName"), p.get("args"), p.get("toolCallId"))
    ok = set()
    for e in reversed([e for e in entries if e["kind"] == "message"]):
        if e["role"] == "toolResult":
            if not e.get("is_error") and e.get("call_id"):
                ok.add(e["call_id"])
            continue
        if e["role"] == "assistant" and not tool_calls(e) and e.get("stop") in ("aborted", "error"):
            continue  # the abort record a stop or the restore writes after the batch
        if e["role"] == "assistant":
            for c in tool_calls(e):
                if c.get("id") not in ok:
                    add(c.get("name"), c.get("arguments"), c.get("id"))
        break  # a user prompt (only a model call to redo) or the batch's own assistant: done
    return out


# a read of a PDF "member" (`doc.pdf:p2-img0.png`): omp renders the page in a headless Chromium
# (tools/read-pdf.ts PDF_IMAGE_MEMBER_RE), not a plain file read
PDF_MEMBER = re.compile(r"\.pdf:", re.IGNORECASE)


def arg_strings(v):
    """Every string in a tool call's arguments, at any depth (dict values, list items)."""
    if isinstance(v, str):
        yield v
    elif isinstance(v, dict):
        for x in v.values():
            yield from arg_strings(x)
    elif isinstance(v, (list, tuple)):
        for x in v:
            yield from arg_strings(x)


def read_only(call):
    name, args = call.get("name"), call.get("args") or {}
    if name == "lsp":
        return str(args.get("action", "")).lower() in LSP_READ_ONLY
    if name not in READ_ONLY:
        return False
    # a URL or an internal/MCP scheme anywhere (read's `path`, grep/glob/ast_grep's `paths`, ...): its
    # handler decides what a read does; a PDF member read drives a browser
    return not any("://" in a or PDF_MEMBER.search(a) for a in arg_strings(args))


def describe_call(call):
    a = call.get("args") or {}
    for key in ("command", "code", "path", "pattern", "task"):
        if isinstance(a.get(key), str) and a[key].strip():
            return f"{call['name']} `{re.sub(r'\s+', ' ', a[key]).strip()[:160]}`"
    tasks = a.get("tasks")
    if isinstance(tasks, list) and tasks and isinstance(tasks[0], dict) and isinstance(tasks[0].get("task"), str):
        return f"{call['name']} `{re.sub(r'\s+', ' ', tasks[0]['task']).strip()[:160]}`"
    return call["name"]


def sub_transcripts(session_dir):
    """Every subagent transcript `omp --restore` may revive, at any depth under the session dir (a
    superset of omp's collectSubSessions, task/restore.ts): *.jsonl, not a backup (`.bak`), not an
    advisor's (`__advisor*`), not killed (a `<name>.jsonl.tombstone` beside it). [(name, path)]"""
    out = []
    if not os.path.isdir(session_dir):
        return out
    for root, dirs, files in os.walk(session_dir):
        dirs.sort()
        names = set(files)
        for name in sorted(files):
            if (not name.endswith(".jsonl") or ".bak" in name or name == "__advisor.jsonl"
                    or name.startswith("__advisor.") or name + ".tombstone" in names):
                continue
            out.append((name[:-len(".jsonl")], os.path.join(root, name)))
    return out


def interrupted_subagents(session_dir, since):
    """The subagents that matter for a restart: [(name, path, restorable by `--restore`, its
    interrupted tool calls, written since `since`)].

    Every transcript omp would revive (`restorable`, omp's hasRestorableTurn: an unfinished turn and
    no tombstone, whatever its age; a plain `--resume` never closes it, so one a restart left mid-bash
    long ago is revived by the next `--restore` too, and so is one whose normal exit was followed by
    new messages), plus, for the notice, those written since `since` (by the process that stopped)
    whose last process did not end them normally."""
    out = []
    for name, p in sub_transcripts(session_dir):
        try:
            recent = os.path.getmtime(p) >= since
            entries = read_entries(p)
        except OSError:
            continue
        if not any(e["kind"] == "message" for e in entries):
            continue
        revivable = restorable(entries)
        if not revivable:
            if not recent:
                continue
            last = next((e for e in reversed(entries) if e["kind"] != "custom"), None)
            if last is not None and last["kind"] == "exit" and last["data"].get("kind") == "normal":
                continue
        out.append((name, p, revivable, interrupted_calls(entries), recent))
    return out


def new_work(m):
    """A message only a running process writes (the abort tail a signal stop appends after its exit
    record is not one)."""
    return m["role"] == "user" or (m["role"] == "assistant" and m.get("stop") not in ("aborted", "error"))


def in_flight(m):
    """The last message before a stop leaves a turn in flight: a prompt the model never answered, tool
    results it never saw, tool calls without results. An assistant reply that ended (normally, by
    Dave's Esc, by a provider error) is a finished turn; the record a restart's recovery writes
    (INTERRUPTED_TURN_ERROR) is not: that turn was cut off by an earlier restart and never went on."""
    if m["role"] in ("user", "toolResult"):
        return True
    if m["role"] != "assistant":
        return False
    if m.get("stop") == "aborted" and m.get("error") == INTERRUPTED_TURN_ERROR:
        return True
    if stopped(m):
        return False
    return bool(tool_calls(m))


def assess(path):
    """{'mode': 'idle'|'busy', 'reasons': [...], 'jobs': [...], 'subagents': [...], 'pending': [tool calls
    the stop interrupted], 'replay': [tool calls `--restore` would run again for the root]}."""
    idle = {"mode": "idle", "reasons": [], "jobs": [], "subagents": [], "pending": [], "replay": []}
    entries = read_entries(path)
    msgs = [i for i, e in enumerate(entries) if e["kind"] == "message"]
    exits = [i for i, e in enumerate(entries) if e["kind"] == "exit"]
    if not msgs:
        return idle
    last_exit = exits[-1] if exits else -1
    jobs = lost_jobs(entries)
    session_dir = path[:-len(".jsonl")] if path.endswith(".jsonl") else path
    recorded = bool(exits) and not any(new_work(entries[i]) for i in msgs if i > last_exit)
    if recorded and entries[last_exit]["data"].get("kind") == "normal":
        # quit on purpose (/exit, Ctrl+D): nothing to go on with
        return idle
    # the last process started after the exit before its own (or, unrecorded, after the last one)
    starts = exits[:-1] if recorded else exits
    since = iso_ts(entries[starts[-1]]["data"].get("recordedAt")) if starts else 0.0
    reasons, interrupted = [], []
    if not recorded:
        # the last process left no exit record: killed outright (SIGKILL, OOM, a crash)
        if in_flight(entries[msgs[-1]]):
            reasons.append("it was killed mid-turn")
            interrupted = interrupted_calls(entries)
    else:
        data = entries[last_exit]["data"]
        pending = [p for p in data.get("pendingToolCalls") or [] if isinstance(p, dict)]
        if pending:
            reasons.append("tool calls running when it stopped (now aborted): " + ", ".join(
                str(p.get("toolName") or "?") for p in pending[:MAX_LIST]))
            interrupted = [{"name": str(p.get("toolName") or "?"),
                            "args": p.get("args") if isinstance(p.get("args"), dict) else {}} for p in pending]
        prior = [entries[i] for i in msgs if i < last_exit]
        if not pending and prior and in_flight(prior[-1]):
            reasons.append("a model turn was in flight when it stopped (now aborted)")
    if jobs:
        reasons.append(f"{len(jobs)} background job(s) or subagent(s) never delivered their result")
    if not reasons:
        # a finished or stopped turn (an Esc, a provider error) with nothing in the background: whatever
        # subagent transcripts say, nothing was running for this session any more
        return idle
    subagents = interrupted_subagents(session_dir, since)
    recent = [x for x in subagents if x[4]]
    if recent and not jobs:
        reasons.append(f"{len(recent)} subagent(s) stopped mid-task")
    return {"mode": "busy", "reasons": reasons, "jobs": jobs, "subagents": subagents,
            "pending": interrupted, "replay": replay_calls(entries)}


def plan(state):
    """'restore' when every tool call the restart interrupted (the root's, what `--restore` would replay
    for it, every interrupted subagent's, revivable or not: our mirror of omp's rules must not be what
    stands between Dave and a replayed `rm`) and every tool call of a subagent `--restore` would revive
    (of any age: `interrupted_subagents`) is read-only, else 'resume'."""
    calls = state["pending"] + state["replay"] + [c for sub in state["subagents"] for c in sub[3]]
    return "restore" if all(read_only(c) for c in calls) else "resume"


def notice(state, path, action):
    if action == "restore":
        head = ("and has just been resumed with `--restore`: omp may have continued the interrupted turn "
                "(re-running only read-only tool calls) and revived the interrupted subagents it could.")
    else:
        head = ("and has just been resumed WITHOUT continuing: the interrupted tool calls were not run "
                "again and no subagent was revived, because some of them change things.")
    lines = [f"{NOTICE_TAG} This session was interrupted by a restart (its container or machine restarted) "
             f"while it was working, {head} What was running then:"]
    for r in state["reasons"]:
        lines.append(f"- {r}")
    for c in state["pending"][:MAX_LIST]:
        lines.append(f"- interrupted tool call: {describe_call(c)}")
    for i, t, lbl in state["jobs"][:MAX_LIST]:
        lbl = re.sub(r"\s+", " ", lbl).strip()[:160]
        lines.append(f"- background {t} job `{i}`" + (f": {lbl}" if lbl else "") + " (lost: not running any more)")
    if len(state["jobs"]) > MAX_LIST:
        lines.append(f"- ... and {len(state['jobs']) - MAX_LIST} more background jobs")
    for i, p, revived, calls, recent in state["subagents"][:MAX_LIST]:
        earlier = "" if recent else "left unfinished by an earlier stop, not this one; "
        if action == "restore" and revived:
            how = earlier + "the restore revives it: check it runs"
        else:
            how = earlier + "not revived: re-run it if still needed"
            if calls:
                how += "; it was running " + ", ".join(describe_call(c) for c in calls[:4])
        lines.append(f"- subagent `{i}` ({how}), transcript: {p}")
    lines.append("Background bash/eval jobs never survive a restart; an interrupted command may have "
                 "finished, half-finished or not run. First check the current state (files, VCS status, "
                 "processes, what the interrupted work had already done). Do not run a command that "
                 "changes things (writes, pushes, deploys, deletes) again unless you verified it did not "
                 "complete and it is still wanted; when unsure, ask Dave. Then continue where it left off.")
    return "\n".join(lines)


# ---- choosing the harness ----------------------------------------------------

def harness(path):
    m = re.search(r"/\.omp/profiles/([^/]+)/agent/sessions/", path)
    if m and m.group(1) == "afk":
        return ["afk"]
    if m:
        return ["omp", f"--profile={m.group(1)}"]
    return ["omp"]


def log_path():
    return os.path.join(os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state"), "omp-resume",
                        "log.jsonl")


def log(record):
    p = log_path()
    try:
        os.makedirs(os.path.dirname(p), exist_ok=True)
        if os.path.exists(p) and os.path.getsize(p) > 1 << 20:
            os.replace(p, p + ".1")
        with open(p, "a") as f:
            f.write(json.dumps({"at": time.time(), **record}) + "\n")
    except OSError:
        pass


def wait_for_enter(label, stdin=None):
    """An idle session: start nothing until Dave asks (memory: a restore brings back every session at
    once). True on Enter, False when dismissed (Ctrl+C, Ctrl+D)."""
    print(f"omp-resume: restored session {label}\n  press Enter to resume it (Ctrl+C: leave it closed)",
          flush=True)
    try:
        return (stdin or sys.stdin).readline() != ""
    except KeyboardInterrupt:
        return False


def resume(path):
    path = os.path.abspath(os.path.expanduser(path))
    cmd = harness(path)
    if not os.path.isfile(path):
        log({"session": path, "mode": "missing"})
        print(f"omp-resume: session file {path} is gone; start a new one with `{cmd[0]}`.", file=sys.stderr)
        return 1
    try:
        state = assess(path)
    except Exception as e:  # an unreadable file still resumes, idle
        state = {"mode": "idle", "reasons": [f"unreadable: {e!r}"], "jobs": [], "subagents": [], "pending": [],
                 "replay": []}
    action = "prompt" if state["mode"] == "idle" else plan(state)
    log({"session": path, "mode": state["mode"], "action": action, "reasons": state["reasons"],
         "jobs": [j[0] for j in state["jobs"]], "subagents": [s[0] for s in state["subagents"]],
         "pending": [c["name"] for c in state["pending"]], "replay": [c["name"] for c in state["replay"]]})
    if action == "prompt":
        h = read_header(path)
        label = " in ".join(x for x in (h.get("title"), h.get("cwd")) if isinstance(x, str) and x) or path
        if not wait_for_enter(label):
            log({"session": path, "mode": "dismissed"})
            return 0
        argv = cmd + [f"--resume={path}"]
    elif action == "restore":
        # omp's own continuation first (the interrupted turn, the subagents it can revive), then the
        # notice as a follow-up through the hook (--restore takes no prompt)
        argv = cmd + ["--restore", path]
    else:
        argv = cmd + [f"--resume={path}"]
    if action != "prompt" and os.path.isfile(NOTICE_HOOK):
        os.environ["OMP_RESUME_NOTICE"] = notice(state, path, action)
        argv[len(cmd):len(cmd)] = [f"--hook={NOTICE_HOOK}"]
    os.execvp(argv[0], argv)


# ---- miss check --------------------------------------------------------------

def proc_age(pid, uptime):
    """Seconds since process `pid` (of this pid namespace) started."""
    with open(f"/proc/{pid}/stat", "rb") as f:
        start = int(f.read().rsplit(b")", 1)[1].split()[19]) / os.sysconf("SC_CLK_TCK")
    return uptime - start


def herdr_server():
    """(pid, seconds up) of this user's herdr server (the one for this HOME), or None."""
    uid = os.getuid()
    home = os.path.expanduser("~").encode()
    try:
        with open("/proc/uptime") as f:
            uptime = float(f.read().split()[0])
    except OSError:
        return None
    best = None
    for p in os.listdir("/proc"):
        if not p.isdigit():
            continue
        try:
            if os.stat(f"/proc/{p}").st_uid != uid:
                continue
            with open(f"/proc/{p}/cmdline", "rb") as f:
                argv = f.read().split(b"\0")
            if len(argv) < 2 or not argv[0].endswith(b"herdr") or argv[1] != b"server":
                continue
            with open(f"/proc/{p}/environ", "rb") as f:
                if b"HOME=" + home not in f.read().split(b"\0"):
                    continue
            up = proc_age(p, uptime)
            if best is None or up > best[1]:
                best = (int(p), up)
        except (OSError, ValueError, IndexError):
            continue
    return best


def open_sessions():
    """Session files a process of this user runs: open (omp holds its session file open once it has
    written to it) or named on its command line (an idle resumed session has written nothing yet;
    omp-resume waiting for Enter)."""
    uid, out = os.getuid(), set()
    for p in os.listdir("/proc"):
        if not p.isdigit():
            continue
        try:
            if os.stat(f"/proc/{p}").st_uid != uid:
                continue
            with open(f"/proc/{p}/cmdline", "rb") as f:
                for arg in f.read().split(b"\0"):
                    arg = arg.decode(errors="replace")
                    if arg.endswith(".jsonl"):
                        out.add(arg.split("=", 1)[-1])
            for fd in os.listdir(f"/proc/{p}/fd"):
                try:
                    t = os.readlink(f"/proc/{p}/fd/{fd}")
                except OSError:
                    continue
                if t.endswith(".jsonl"):
                    out.add(t)
        except OSError:
            continue
    return out


def saved_sessions(config):
    """{session path: pane cwd} of herdr's saved omp panes, None without a saved session."""
    try:
        with open(config) as f:
            snap = json.load(f)
    except (OSError, ValueError):
        return None
    out = {}
    for ws in snap.get("workspaces") or []:
        for tab in ws.get("tabs") or []:
            for pane in (tab.get("panes") or {}).values():
                s = pane.get("agent_session") or {}
                if s.get("agent") == "omp" and s.get("kind") == "path" and isinstance(s.get("value"), str):
                    out[s["value"]] = pane.get("cwd") if isinstance(pane.get("cwd"), str) else None
    return out


def dismissed_since(since):
    """Sessions Dave dismissed at the Enter prompt since `since` (unix time)."""
    out = set()
    for p in (log_path() + ".1", log_path()):
        try:
            with open(p) as f:
                for line in f:
                    try:
                        r = json.loads(line)
                    except ValueError:
                        continue
                    if r.get("mode") == "dismissed" and r.get("at", 0) >= since and isinstance(r.get("session"), str):
                        out.add(r["session"])
        except OSError:
            continue
    return out


def resume_unit_state():
    """herdr-resume's state in the user's manager: {'ActiveState', 'Result', 'ExecMainStartTimestampMonotonic'},
    None when it cannot be read (no user manager: not a boot user)."""
    env = dict(os.environ)
    env.setdefault("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
    try:
        p = subprocess.run(["systemctl", "--user", "show", "herdr-resume.service", "-p", "ActiveState",
                            "-p", "Result", "-p", "ExecMainStartTimestampMonotonic", "-p", "LoadState"],
                           capture_output=True, text=True, timeout=10, env=env)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if p.returncode != 0:
        return None
    d = dict(line.split("=", 1) for line in p.stdout.splitlines() if "=" in line)
    return None if d.get("LoadState") != "loaded" else d


def server_stopped_on_purpose(unit):
    """No herdr server, and herdr-resume ran and ended cleanly: Dave (or a clean shutdown of the server)
    stopped it, nothing failed. A failed unit, or one that never started, is a miss."""
    if unit is None:
        return False
    started = unit.get("ExecMainStartTimestampMonotonic", "0") not in ("", "0")
    return started and unit.get("Result") == "success" and unit.get("ActiveState") in ("inactive", "active")


def check(config, grace=GRACE, unit_state=resume_unit_state):
    sessions = saved_sessions(config)
    if sessions is None:
        return {"ok": True, "missed": 0, "sessions": 0, "unrecoverable": 0, "server": False}
    # gone for good: the session file or the pane's directory no longer exists (herdr shows the
    # directory error itself); nothing can bring them back, so they are not misses
    gone = sorted(s for s, cwd in sessions.items() if not os.path.isfile(s) or (cwd and not os.path.isdir(cwd)))
    alive = sorted(s for s in sessions if s not in gone)
    base = {"ok": True, "sessions": len(sessions), "unrecoverable": len(gone)}
    server = herdr_server()
    try:
        with open("/proc/uptime") as f:
            # the system's (a container's: its PID 1's) age; /proc/uptime is the host's there
            system_up = proc_age(1, float(f.read().split()[0]))
    except (OSError, ValueError, IndexError):
        system_up = 0.0
    if server is None:
        # nothing restored them: a miss once the system has been up long enough to have started it,
        # unless herdr-resume ran and ended cleanly (the server was stopped on purpose)
        if system_up <= grace or server_stopped_on_purpose(unit_state()):
            return {**base, "missed": 0, "server": False}
        return {**base, "missed": len(alive), "server": False, "which": alive[:20]}
    if server[1] < grace:
        return {**base, "missed": 0, "server": True}
    live = open_sessions() | dismissed_since(time.time() - server[1])
    missed = [s for s in alive if s not in live]
    return {**base, "missed": len(missed), "server": True, "which": missed[:20]}


def main(argv):
    if len(argv) >= 2 and argv[1] == "check":
        grace = int(argv[3]) if len(argv) == 4 and argv[2] == "--grace" else GRACE
        base = os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config")
        print(json.dumps(check(os.path.join(base, "herdr", "session.json"), grace)))
        return 0
    if len(argv) == 2 and argv[1] and not argv[1].startswith("-"):
        ref = argv[1]
        if "/" not in ref and not ref.endswith(".jsonl"):
            # a session id (herdr's `Id` reference): omp finds it itself, as without the patch
            os.execvp("omp", ["omp", f"--resume={ref}"])
        return resume(ref)
    print("usage: omp-resume <session.jsonl | id> | omp-resume check [--grace <s>]", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
