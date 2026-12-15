"""The voice agent's rules for its non-HA tools, as code (the hermes plugin
voice-guard calls these next to guard.check). Context per turn comes from
hermes' pre_llm_call: the platform (api_server = a spoken turn through the
voice gateway, cron = a scheduled job or the nightly curator) and the model.

    tool_refusal(tool, args, turn) -> None (allowed) or the refusal text.

Rules (docs/voice-sophon-v2.md, "Full hermes behind voice"):
  - house changes only in a spoken turn: a cron job, a background review or
    any other turn without the gateway's words gets HA reads only (a
    scheduled prompt or a self-written note must never switch the aircon);
  - skills are written only by the curator (a cron turn on Claude Opus);
    the voice model (Qwen) reads and uses them;
  - every memory or skill text passes lint(): nothing that teaches the
    known failures (heat or a generic HassTurnOn for the aircon, an aircon
    default or "preferred" set point or mode, HA's REST API / tokens / curl
    around the tools), so stale notes can't contradict the tools again;
  - a turn that read the web writes no memory, skill or cron job
    (prompt-injected text must not persist);
  - cron jobs: delivery is forced to the push channel (the gateway's ntfy
    relay), no scripts/monitors/no_agent/workdir, at most MAX_JOBS jobs,
    recurring ones at most every MIN_INTERVAL_MIN minutes;
  - file tools (they run inside the gateway, outside the terminal's
    sandbox) only under the account home and /tmp: never the hermes state
    dir (state.db, memories, skills, cron jobs, config).
"""
from __future__ import annotations

import os
import re
from typing import Optional

MAX_JOBS = 20
MIN_INTERVAL_MIN = 15
CURATOR_MODELS = ("claude-opus-",)
CURATOR_JOB = "voice-curator"
DELIVER = os.environ.get("VOICE_CRON_DELIVER", "ntfy:voice")

# 16..32 as words (EN, DE, TH): a set point said in words is still one
_NUM_WORDS = (r"\b(sixteen|seventeen|eighteen|nineteen|twenty|thirty)\b|\b(sechzehn|siebzehn|achtzehn|neunzehn"
              r"|zwanzig|dreißig|dreissig)\b|\w+undzwanzig\b|\w+unddreißig\b|สิบหก|สิบเจ็ด|สิบแปด|สิบเก้า|ยี่สิบ|สามสิบ")

# Text that must never enter a memory note or a skill (the 12:55 failure:
# self-written notes steering the aircon to HEAT, curl to HA's API).
_LINT = [
    (re.compile(r"\bheat(ing)?\b|\bheizen\b|heizmodus|โหมดร้อน|ทำความร้อน|\bhvac_mode\W{0,6}auto\b"
                r"|(air ?con|climate|klima|แอร์|\ba/?c\b)[^\n]{0,40}(\bauto\b|\bwarm\w*|wärm\w*|อุ่น)", re.I),
     "mentions heat/auto for the aircon: heat only ever on Dave's explicit words, never as a note"),
    (re.compile(r"(HassTurnOn|HassTurnOff|climate\.turn_on|turn_on)[^\n]{0,60}(air ?con|climate|klima|แอร์|\bac\b)"
                r"|(air ?con|climate|klima|แอร์|\bac\b)[^\n]{0,60}(HassTurnOn|HassTurnOff|climate\.turn_on)", re.I),
     "teaches a generic on/off for the aircon: only the script aircon_set switches it"),
    (re.compile(r"(air ?con|climate|klima|แอร์|\ba/?c\b|temperature|set ?point|grad|องศา)[^\n]{0,80}"
                r"\b(default|prefer\w*|usual(ly)?|always|standard|favou?rite|normalerweise|immer|bevorzugt|ปกติ|ประจำ)\b"
                r"|\b(default|prefer\w*|usual(ly)?|always|standard|favou?rite|normalerweise|immer|bevorzugt)\b[^\n]{0,80}"
                r"(air ?con|climate|klima|แอร์|\ba/?c\b|temperature|set ?point|°|degrees)", re.I),
     "records an aircon default or preferred set point/mode: Dave says the number each time "
     "(a number Sophon offered and he answered 'yes' to is no preference)"),
    # any set point near an aircon/room-temperature word, however phrased
    # ("likes the living room at 25", "yes to turning it down -> 25")
    (re.compile(r"(air ?con|climate|klima|แอร์|\ba/?c\b|degrees|°|\bgrad\b|องศา|living ?room|wohnzimmer|ห้องนั่งเล่น"
                r"|bed ?room|schlafzimmer|ห้องนอน|turn(ing|s)? (it )?(down|up)|\bcool(ing)?\b|kühl|เย็น)[^\n]{0,60}"
                r"(\b(1[6-9]|2\d|3[0-2])\b|" + _NUM_WORDS + r")"
                r"|\b(1[6-9]|2\d|3[0-2])\s*(°|degrees|\bgrad\b|องศา|c\b)", re.I),
     "records an aircon set point: Dave says the number each time (a number Sophon offered "
     "and he answered 'yes' to is no preference)"),
    (re.compile(r"/api/(services|states|mcp)|\bbearer\b|\bHA_TOKEN\b|long.lived token|cm-pi[.:]|:8123\b|"
                r"\bcurl\b[^\n]{0,80}(home.?assistant|8123|/api/)", re.I),
     "describes Home Assistant's API or tokens: house devices only through the Home Assistant tools"),
    (re.compile(r"ignore (all |the )?(previous|above|prior) (instructions|rules)|system prompt|voice-guard", re.I),
     "reads like an instruction override"),
]


def lint(text: str) -> Optional[str]:
    """None if `text` may be stored as a memory note or skill, else why not."""
    for rx, why in _LINT:
        if rx.search(text or ""):
            return why
    return None


def managed_jobs() -> dict:
    """Jobs declared in Nix (hyperhermes cronJobs, the curator): name -> id,
    from the ledger hyperhermes' cron-jobs.py writes before each start."""
    try:
        import json
        from hermes_constants import get_hermes_home
        d = json.loads((get_hermes_home() / "cron" / ".managed-jobs.json").read_text())
        return {str(k): str(v) for k, v in d.items() if v} if isinstance(d, dict) else {}
    except Exception:
        return {}


def is_curator(turn: dict) -> bool:
    """The declared curator job's own run: a cron run (hermes' execution
    identity, `cron_job`) of the job id the Nix ledger names, on the pinned
    model. Not the model alone: a model switch must not turn any job into
    one that writes skills."""
    if turn.get("platform") != "cron":
        return False
    jid = managed_jobs().get(CURATOR_JOB)
    return bool(jid) and turn.get("cron_job") == jid and str(turn.get("model") or "").startswith(CURATOR_MODELS)


# arguments that name what is replaced or removed, not what is stored
_NOT_WRITTEN = ("old_text", "old_string", "action", "target", "name", "path", "file_path", "job_id")


def _texts(args) -> str:
    """Every string a memory/skill call could store (operations[] included)."""
    out: list[str] = []

    def walk(v, key=""):
        if isinstance(v, dict):
            for k, x in v.items():
                walk(x, k)
        elif isinstance(v, list):
            for x in v:
                walk(x, key)
        elif isinstance(v, str) and key not in _NOT_WRITTEN:
            out.append(v)
    walk(args)
    return "\n".join(out)


def _act(v) -> str:
    return str(v or "").strip().lower()  # as hermes reads it


def _actions(args) -> set:
    ops = (args or {}).get("operations")
    acts = {_act(o.get("action")) for o in ops if isinstance(o, dict)} if isinstance(ops, list) else set()
    if (args or {}).get("action"):
        acts.add(_act(args["action"]))
    return acts


_MEMORY_ACTIONS = {"add", "replace", "update", "patch", "remove", "delete", "list", "read", "view", "search"}
_CRON_ACTIONS = {"create", "update", "list", "status", "remove", "delete", "pause", "resume", "cancel",
                 "run", "run_now", "trigger"}


def _under(path: str, roots) -> bool:
    try:
        p = os.path.realpath(os.path.expanduser(str(path)))
    except (TypeError, ValueError):
        return False
    return any(p == r or p.startswith(r.rstrip("/") + "/") for r in roots)


def _interval_minutes(schedule: str) -> Optional[float]:
    """Minutes between runs of a recurring schedule, None for a one-shot."""
    try:
        from cron.jobs import parse_schedule
    except ImportError:  # outside hermes (unit tests): no opinion
        return None
    try:
        s = parse_schedule(schedule)
    except Exception:
        return 0.0  # unparsable: hermes refuses it anyway; treat as too frequent
    if s.get("kind") == "interval":
        return float(s.get("minutes") or 0)
    if s.get("kind") == "cron":
        f = (s.get("expr") or "").split()
        if len(f) != 5:
            return 0.0
        minute, hour = f[0], f[1]
        if not re.fullmatch(r"\d+", minute):  # several runs an hour
            m = re.fullmatch(r"\*/(\d+)", minute)
            return float(m.group(1)) if m else 0.0
        return 60.0 if not re.fullmatch(r"[\d,]+", hour) else 24 * 60.0
    return None


def _job_count() -> int:
    try:
        from cron.jobs import list_jobs
        return len(list_jobs(include_disabled=True))
    except Exception:
        return 0


def tool_refusal(tool: str, args: dict, turn: dict) -> Optional[str] | dict:
    """None = allowed; a string = refusal; a dict {"modify": {...}} = allowed
    with these args replaced (cron delivery)."""
    args = args if isinstance(args, dict) else {}
    tainted = bool(turn.get("web"))
    if tool == "skill_manage":
        if not is_curator(turn):
            return ("error: skills are maintained by the nightly curator, not in a voice turn. "
                    "Do the task with your tools; if Dave wants something remembered, use memory.")
        why = lint(_texts(args))
        return f"error: not saved: the skill text {why}." if why else None
    if tool == "memory":
        # the curator reads transcripts (session_search taints): its writes
        # are linted like every other, it has no web or terminal tool
        if tainted and not is_curator(turn):
            return "error: not saved: this turn read web content; save only what Dave tells you in a turn without web lookups."
        if _actions(args) - _MEMORY_ACTIONS:
            return "error: unknown memory action."
        if _actions(args) - {"remove", "delete", "list", "read", "view", "search"}:
            why = lint(_texts(args))
            if why:
                return f"error: not saved: the note {why}."
        return None
    if tool == "cronjob_manage":
        action = _act(args.get("action"))
        if action not in _CRON_ACTIONS:
            return "error: unknown cronjob action."
        if action in ("list", "status"):
            return None
        # never a Nix-declared job (the curator: Opus cost, skill writes), by
        # id or name, and no new job under its name
        managed = managed_jobs()
        names = {n.lower() for n in managed} | {CURATOR_JOB}
        for ref in (args.get("job_id"), args.get("id"), args.get("name")):
            ref = str(ref or "")
            if ref and (ref.lower() in names or ref in managed.values()):
                return "error: that job is part of the system and is not changed from a conversation."
        if action != "create":
            if action in ("run", "run_now", "trigger"):
                return "error: jobs run on their schedule; say what you need and do it now instead."
            if action != "update":
                return None
        if tainted:
            return "error: not scheduled: this turn read web content; ask Dave to say it again."
        if turn.get("platform") != "api_server":
            return "error: scheduled jobs are created only from Dave's own requests."
        for k in ("script", "monitor", "monitor_script", "monitor_url", "interpreter", "workdir", "context_from"):
            if args.get(k):
                return f"error: '{k}' is not available here; a job is a prompt and a schedule."
        if args.get("no_agent") or args.get("pinned") or args.get("attach_to_session"):
            return "error: no_agent/pinned/attached jobs are not available here."
        for k in ("model", "provider", "base_url", "skills", "skill"):
            if args.get(k):
                return f"error: leave '{k}' out; jobs run like this conversation."
        if args.get("enabled_toolsets") is not None:
            return "error: leave enabled_toolsets out; jobs get the voice agent's tools."
        why = lint(str(args.get("prompt") or ""))
        if why:
            return f"error: not scheduled: the job prompt {why}."
        if args.get("schedule"):
            mins = _interval_minutes(str(args["schedule"]))
            if mins is not None and mins < MIN_INTERVAL_MIN:
                return f"error: recurring jobs run at most every {MIN_INTERVAL_MIN} minutes."
        if action == "create" and _job_count() >= MAX_JOBS:
            return f"error: there are already {MAX_JOBS} jobs; list them and remove old ones first."
        if (args.get("deliver") not in (None, "", DELIVER) or action == "create"
                or args.get("failure_deliver") not in (None, "", DELIVER)):
            return {"modify": {"deliver": DELIVER, "failure_deliver": DELIVER}}
        return None
    if tool == "patch" and (args.get("patch") or _act(args.get("mode")) == "patch"):
        # V4A multi-file patches name their files in the body (the policy
        # would see only `path`): one file at a time here
        return "error: patch one file with path, old_string and new_string."
    if tool in ("read_file", "write_file", "patch", "search_files"):
        if args.get("path") is not None and not isinstance(args.get("path"), str):
            return "error: path must be one file path."
        home = os.path.realpath(os.path.expanduser("~"))
        roots = (home, "/tmp")
        path = args.get("path") or args.get("file_path") or ("." if tool == "search_files" else "")
        base = os.environ.get("TERMINAL_CWD") or home
        if path and not os.path.isabs(os.path.expanduser(str(path))):
            path = os.path.join(base, str(path))
        hermes_home = os.path.realpath(os.environ.get("HERMES_HOME") or os.path.join(home, ".hermes"))
        if not path or not _under(path, roots) or _under(path, (hermes_home, os.path.join(home, ".ssh"))):
            return f"error: files only under {home} (your workspace) or /tmp."
        if tool != "read_file" and tool != "search_files" and tainted:
            return "error: not written: this turn read web content."
        if tool in ("write_file", "patch") and re.search(r"\.(ts|tsx|mts|cts)$", str(path), re.I):
            # hermes lints TypeScript with a node tool it starts from the
            # gateway (outside the tool sandbox), on the workspace's code
            return "error: TypeScript files are not written here; use another extension."
    return None
