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
import threading
import time

from . import guard

log = logging.getLogger("voice-guard")
TV_BOOT = 20.0  # seconds after a switch-on during which tv_* scripts are retried
HA_SERVER = "home-assistant"
RETRY_BUDGET = 20.0  # seconds one transform_tool_result may spend retrying
_said: dict[str, str] = {}  # turn key -> the turn's words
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


def _pre_llm_call(session_id: str = "", user_message=None, turn_id: str = "", **_kw):
    with _lock:
        k = _key(turn_id, session_id)
        _said[k] = guard.normalize(guard.said_of(user_message))
        _web.pop(k, None)
        _bounded(_said)
    return None


def _is_web(tool_name: str) -> bool:
    return tool_name in guard.WEB_TOOLS or (tool_name.startswith("mcp__") and "search" in tool_name.lower()
                                            and not tool_name.startswith("mcp__home_assistant__"))


def _pre_tool_call(tool_name: str = "", args=None, session_id: str = "", turn_id: str = "", **_kw):
    k = _key(turn_id, session_id)
    with _lock:
        if _is_web(tool_name):  # here, not only after the result: this hook fails closed
            _web[k] = True
            _bounded(_web)
            return None
        said = _said.get(k)
        tainted = k in _web
    if tainted and tool_name.startswith("mcp__home_assistant__") and guard.ha_tool(tool_name) not in guard.HA_READS:
        log.info("voice-guard refused %s after web content", tool_name)
        return {"action": "block", "message": "error: not done: this turn read web content; house devices are "
                                              "changed only in a turn without web lookups. Ask Dave to say it again."}
    refusal = guard.check(tool_name, args or {}, said)
    if refusal:
        log.info("voice-guard refused %s %s", tool_name, str(args)[:160])
        return {"action": "block", "message": refusal}
    return None


def _retry_tv(tool_name: str, args: dict, result: str, session_id: str) -> str:
    with _lock:
        on_at = _tv_on.get(session_id or "")
    if on_at is None or _ctx is None:
        return result
    tool = guard.ha_tool(tool_name)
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


def _transform_tool_result(tool_name: str = "", args=None, result=None, session_id: str = "",
                           turn_id: str = "", **_kw):
    name = guard.ha_tool(tool_name)
    if tool_name.startswith("mcp__home_assistant__") and isinstance(result, str) and "error" in result:
        _keep_ha_open()
    if _is_web(tool_name):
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
    out = _retry_tv(tool_name, args or {}, result, session_id) if "TV not reachable" in result else result
    hinted = guard.tool_hint(tool_name, out)
    return hinted if hinted is not None else (out if out != result else None)


def register(ctx) -> None:
    global _ctx
    _ctx = ctx
    ctx.register_hook("pre_llm_call", _pre_llm_call)
    ctx.register_hook("pre_tool_call", _pre_tool_call)
    ctx.register_hook("transform_tool_result", _transform_tool_result)
