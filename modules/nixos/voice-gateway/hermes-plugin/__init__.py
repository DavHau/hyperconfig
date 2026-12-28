"""hermes plugin `voice-guard`: the voice agent's hard guards as code.

pre_llm_call remembers each turn's words (keyed by hermes' turn_id, so
overlapping turns of one session never judge each other's calls; the
transcript the voice gateway sent, Thai numbers already digits);
pre_tool_call vetoes a Home Assistant call that guard.check() refuses (the
refusal becomes the tool's result, the model then asks or uses
aircon_set), and every HA actuator in a turn that already read the web
(injected page text must not switch anything);
transform_tool_result retries a tv_* script while the TV boots after this
session switched it on (adb answers "TV not reachable" for ~10-20 s;
ha's MCP through ctx.call_mcp, at most TV_BOOT s after the switch-on,
within ~20 s of the hook's start, inside hermes' 30 s hook bound) and
appends the TV hints. If this plugin fails to load the guards are gone:
../default.nix's ExecStartPost check fails the unit then. The rules live
in guard.py (shared with the gateway, ../guard.py); this file only wires
them into hermes. Installed and enabled by ../default.nix for the `voice`
agent (plugins.entries.voice-guard.mcp_allowlist = [home-assistant]).
"""
from __future__ import annotations

import json
import logging
import re
import threading
import time

from . import guard
from . import policy

log = logging.getLogger("voice-guard")
TV_BOOT = 20.0  # seconds after a switch-on during which tv_* scripts are retried
HA_SERVER = "home-assistant"
RETRY_BUDGET = 20.0  # seconds one transform_tool_result may spend retrying
_said: dict[str, str] = {}  # turn key -> the turn's words
_turn: dict[str, dict] = {}  # turn key -> {platform, model} (policy.tool_refusal's context)
_web: dict[str, bool] = {}  # turn keys that read the web (insertion-ordered, oldest dropped)
_tv_on: dict[str, float] = {}  # session -> monotonic time this session switched the TV on
_lock = threading.Lock()
_ctx = None
# test hooks
sleep = time.sleep
monotonic = time.monotonic


def _bounded(d: dict) -> None:
    if len(d) > 256:  # oldest sessions go
        for k in list(d)[:128]:
            d.pop(k, None)


def _key(turn_id: str, session_id: str) -> str:
    return f"t:{turn_id}" if turn_id else f"s:{session_id or ''}"


def _cron_job_id() -> str:
    """The id of the cron job whose run this turn is ("" outside a cron run):
    hermes binds it in a ContextVar for the whole run."""
    try:
        from cron.execution_identity import current_cron_execution
        ex = current_cron_execution()
        return str(ex.job_id) if ex is not None else ""
    except Exception:  # noqa: BLE001
        return ""


def _pre_llm_call(session_id: str = "", user_message=None, turn_id: str = "", platform: str = "",
                  model: str = "", **_kw):
    with _lock:
        k = _key(turn_id, session_id)
        _said[k] = guard.normalize(guard.said_of(user_message))
        _turn[k] = {"platform": platform or "", "model": model or "", "session_id": session_id or "",
                    "cron_job": _cron_job_id()}
        _web.pop(k, None)
        _bounded(_said)
        _bounded(_turn)
    return None


# Platforms whose turns are Dave's own words: the voice gateway's requests
# (api_server). Not cron (scheduled prompts, the curator), not the ntfy
# adapter (its topic is the push relay), not anything unknown.
SPOKEN_PLATFORMS = ("api_server",)
# Tools whose results are never outside text; anything else (web, terminal
# output, files, session transcripts, skills) may carry injected text.
_CLEAN_TOOLS = ("memory", "todo", "todo_list", "cronjob_manage", "skill_manage", "skill_view", "skills_list",
                "mcp__voice_gateway__weather")  # skills: written only by the linted curator


def _spoken(turn: dict) -> bool:
    """A turn Dave spoke (the voice gateway's api_server request)."""
    return bool(turn) and turn.get("platform") in SPOKEN_PLATFORMS


_PAUSE = re.compile(r"\s*sleep [0-9]{1,3}\s*", re.ASCII)


def _is_web(tool_name: str, args=None) -> bool:
    """Does this tool bring outside text into the turn (taint)? Everything but
    Home Assistant, the few tools that only return our own state, and a shell
    command that only waits: no other argument (hermes adds the notes of a
    new workdir to the result), and see _transform_tool_result."""
    if tool_name == "terminal" and isinstance(args, dict) and set(args) <= {"command", "timeout"} \
            and _PAUSE.fullmatch(str(args.get("command") or "")):
        return False
    return not (tool_name.startswith("mcp__home_assistant__") or tool_name in _CLEAN_TOOLS)


def _printed(result) -> bool:
    """Did a shell command print anything? (A pause prints nothing: what did
    was another `sleep` on the PATH.) Unreadable: yes."""
    try:
        r = json.loads(result) if isinstance(result, str) else result
        return not isinstance(r, dict) or r.get("output") != ""
    except ValueError:
        return True


def _pre_tool_call(tool_name: str = "", args=None, session_id: str = "", turn_id: str = "", **_kw):
    k = _key(turn_id, session_id)
    with _lock:
        said = _said.get(k)
        tainted = k in _web  # outside text read by an EARLIER call of this turn
        turn = dict(_turn.get(k) or {}, web=tainted)
        if _is_web(tool_name, args):  # here, not only after the result: this hook fails closed
            _web[k] = True
            _bounded(_web)
    is_ha = tool_name.startswith("mcp__home_assistant__")
    if is_ha and guard.ha_tool(tool_name) not in guard.HA_READS and not _spoken(turn):
        log.info("voice-guard refused %s outside a spoken turn (%s)", tool_name, turn.get("platform") or "unknown")
        return {"action": "block", "message": "error: not done: house devices are changed only when Dave asks "
                                              "in person; a scheduled job may only report or remind."}
    if not is_ha:
        r = policy.tool_refusal(tool_name, args or {}, turn)
        if isinstance(r, dict):
            return {"action": "modify", "args": r["modify"]}
        if r:
            log.info("voice-guard refused %s: %s", tool_name, r[:120])
            return {"action": "block", "message": r}
        return None
    if tainted and is_ha and guard.ha_tool(tool_name) not in guard.HA_READS:
        log.info("voice-guard refused %s after web content", tool_name)
        return {"action": "block", "message": "error: not done: this turn read web content; house devices are "
                                              "changed only in a turn without web lookups. Ask Dave to say it again."}
    refusal = guard.check(tool_name, args or {}, said)
    if refusal:
        log.info("voice-guard refused %s %s", tool_name, str(args)[:160])
        return {"action": "block", "message": refusal}
    name = guard.ha_tool(tool_name)
    if name in ("script__aircon_set", "climate__HassClimateSetTemperature") and (args or {}).get("temperature") is not None:
        # On the Sophon path the words are Sophon's paraphrase of what Dave
        # said ("yes" to its own offer becomes "set it to 25"): the set point
        # may be Sophon's choice. Logged as such; never a preference
        # (policy.lint keeps it out of memory and skills).
        log.warning("voice-guard: aircon set point %s from the turn's words %r (on the Sophon path the "
                    "speech front's paraphrase; Dave's own words are not visible here)",
                    (args or {}).get("temperature"), (said or "")[:120])
    return None


def _retry_tv(tool_name: str, args: dict, result: str, session_id: str) -> str:
    with _lock:
        on_at = _tv_on.get(session_id or "")
    if on_at is None or _ctx is None:
        return result
    tool = guard.ha_tool(tool_name)
    # tv_play runs up to 55 s, longer than this hook may: wait with
    # tv_status until the TV answers, the model then calls tv_play again.
    first, probe = result, tool == "script__tv_play"
    if probe:
        tool, args = "script__tv_status", {}
    start = monotonic()
    while "TV not reachable" in result and monotonic() - on_at < TV_BOOT \
            and monotonic() - start + 6 < RETRY_BUDGET:
        sleep(1.0)
        try:
            env = _ctx.call_mcp(HA_SERVER, tool, args, timeout=5)
        except Exception as e:  # no grant, HA down: the model gets the last answer
            log.warning("voice-guard: TV retry failed: %s", e)
            return result
        result = json.dumps(env.get("result") if env.get("ok") else {"error": env.get("error")}, ensure_ascii=False)
    if probe:
        return first if "error" in result else \
            '{"error": "nothing started yet: the TV was booting; it is up now, call tv_play once more"}'
    return result


def _keep_ha_open() -> None:
    """hermes pauses an MCP server for 60 s after 3 results with "error" in a
    row, process-wide (tools/mcp/models.py). For HA's answers that is wrong
    here: "TV not reachable", "no exposed entities" come from a reachable HA,
    and a pause would make every voice turn of the next minute fail. So a
    reachable HA's errors never open the breaker; transport failures still
    do. (A hermes bump that renames this only brings the pause back.)"""
    try:
        from tools.mcp import models
        key = models._resolve_server_key(HA_SERVER)
        if models._store.errors_all_application.get(key):
            models._reset_server_error(HA_SERVER)
    except Exception as e:  # noqa: BLE001
        log.debug("voice-guard: breaker reset unavailable: %s", e)


def _names_video(result: str) -> bool:
    """Does this tv_play answer carry a YouTube title? (Its errors may
    mention SmartTube too.) Unreadable: yes, if it could."""
    r = result
    for _ in range(5):  # {"result": ...} layers, as objects or as text
        if isinstance(r, str):
            try:
                r = json.loads(r)
            except ValueError:
                return "SmartTube" in r and "title" in r
        if not isinstance(r, dict):
            return False
        if "title" in r:
            return r.get("app") == "SmartTube"
        r = r.get("result")
    return False


def _transform_tool_result(tool_name: str = "", args=None, result=None, session_id: str = "",
                           turn_id: str = "", **_kw):
    name = guard.ha_tool(tool_name)
    if tool_name.startswith("mcp__home_assistant__") and isinstance(result, str) and "error" in result:
        _keep_ha_open()
    if _is_web(tool_name, args) or (tool_name == "terminal" and _printed(result)):
        with _lock:
            _web[_key(turn_id, session_id)] = True
            _bounded(_web)
        return None
    if not isinstance(result, str):
        return None
    if name == "intent__HassTurnOn" and "switch.tv" in result and "error" not in result[:40].lower():
        with _lock:
            prev = _tv_on.get(session_id or "")
            if prev is None or monotonic() - prev > TV_BOOT:  # a second switch-on does not extend it
                _tv_on[session_id or ""] = monotonic()
            _bounded(_tv_on)
        return None
    if not name.startswith("script__tv_"):
        return None
    if name == "script__tv_play" and _names_video(result):
        # The answer names a YouTube video: its uploader's words, outside
        # text like a web page. (Nuvio's names are IMDb titles, cut short by
        # the helper: "play X and dim the light" keeps working.)
        with _lock:
            _web[_key(turn_id, session_id)] = True
            _bounded(_web)
    out = _retry_tv(tool_name, args or {}, result, session_id) if "TV not reachable" in result else result
    hinted = guard.tool_hint(tool_name, out)
    return hinted if hinted is not None else (out if out != result else None)


def register(ctx) -> None:
    global _ctx
    _ctx = ctx
    ctx.register_hook("pre_llm_call", _pre_llm_call)
    ctx.register_hook("pre_tool_call", _pre_tool_call)
    ctx.register_hook("transform_tool_result", _transform_tool_result)
