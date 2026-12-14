#!/usr/bin/env python3
"""One worker of the voice bench's `hermes` pipeline: the real hermes agent
(AIAgent, the code the voice agent's api_server runs) with the lean voice
configuration, its Home Assistant / gateway MCP servers and SearXNG
replaced by ./mock_mcp.py, the voice-guard plugin loaded from
modules/nixos/voice-gateway/hermes-plugin.

Runs under hermes' own Python (VB_HERMES_PYTHON), one process per worker:
hermes' MCP client and plugin registry are per process. Reads jobs as JSON
lines on stdin ({case, config}), writes one JSON result line per job on
stdout. Config names: see CONFIGS (model + thinking).

The agent per turn is built like api_server's _create_agent: platform
api_server, the voice prompt as ephemeral system prompt, conversation
history = the earlier turns' user/assistant text (the gateway keeps that
window, as the brain did).
"""
from __future__ import annotations

import json
import os
import shutil
import socket
import sys
import tempfile
import threading
import time
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
GW = REPO / "modules/nixos/voice-gateway"
sys.path.insert(0, str(HERE))
# guard.py and voice_agent.py only: the gateway's own gateway.py would
# shadow hermes' `gateway` package.
_LIB = Path(tempfile.mkdtemp(prefix="vb-lib-"))
for _f in ("guard.py", "voice_agent.py", "voice-agent.json"):
    shutil.copy(GW / _f, _LIB / _f)
sys.path.insert(0, str(_LIB))

LANG = {"en": "English", "de": "German", "th": "Thai"}
TIME_LINE = "Current time: Mon 2026-12-14 12:00 (+07)"

P0 = {"provider": "custom:p0", "base_url": os.environ.get("VB_BASE", "https://inference.p0.contact/v1"),
      "default": os.environ.get("VB_MODEL", "heiko-5.5")}
# name -> (model section, provider extra_body, agent.reasoning_effort)
CONFIGS = {
    "qwen-off": (P0, {"chat_template_kwargs": {"enable_thinking": False}}, "none"),
    "qwen-low": (P0, {"chat_template_kwargs": {"enable_thinking": True}, "thinking_token_budget": 128}, "low"),
    "qwen-on": (P0, {"chat_template_kwargs": {"enable_thinking": True}}, "medium"),
    "haiku": ({"provider": "anthropic", "default": "claude-haiku-5-5"}, None, "none"),
    "sonnet": ({"provider": "anthropic", "default": "claude-sonnet-5-5"}, None, "none"),
}


def free_port() -> int:
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def start_mock(port: int):
    import asyncio
    from aiohttp import web
    import mock_mcp
    mock = mock_mcp.Mock()

    def run():
        loop = asyncio.new_event_loop()
        asyncio.set_event_loop(loop)
        runner = web.AppRunner(mock_mcp.make_app(mock), access_log=None)
        loop.run_until_complete(runner.setup())
        loop.run_until_complete(web.TCPSite(runner, "127.0.0.1", port).start())
        loop.run_forever()
    threading.Thread(target=run, daemon=True).start()
    for _ in range(100):
        try:
            urllib.request.urlopen(f"http://127.0.0.1:{port}/ctl/state", timeout=1)
            return mock
        except Exception:
            time.sleep(0.05)
    raise RuntimeError("mock did not start")


def lean_config(port: int, cfg_name: str) -> dict:
    """The lean voice agent's config.yaml (the same keys ../../modules/nixos/
    voice-gateway/default.nix sets for the `voice` agent). `agent-web`: the
    voice agent as it is behind the brain today (web + gateway, no HA)."""
    import voice_agent
    model, extra_body, effort = CONFIGS["qwen-off" if cfg_name == "agent-web" else cfg_name]
    c = voice_agent.settings(ha_url=f"http://127.0.0.1:{port}/ha/mcp", ha_auth="Bearer bench",
                             gw_url=f"http://127.0.0.1:{port}/gw/mcp", gw_auth="Bearer bench")
    if cfg_name == "agent-web":
        c["platform_toolsets"]["api_server"] = ["web", "voice-gateway"]
        c["plugins"]["enabled"] = []
    c["model"] = dict(model)
    c["agent"]["reasoning_effort"] = effort
    if extra_body is not None:
        c["providers"] = {"p0": {"base_url": P0["base_url"], "key_env": "P0_API_KEY", "default_model": "qwen",
                                 "extra_body": extra_body}}
    c["web"] = {"search_backend": "searxng", "extract_backend": "none", "keyless_rescue": False}
    return c


def setup_home(port: int, cfg_name: str) -> Path:
    import yaml
    home = Path(tempfile.mkdtemp(prefix=f"vb-hermes-{cfg_name}-"))
    (home / "plugins").mkdir()
    plug = home / "plugins/voice-guard"
    shutil.copytree(GW / "hermes-plugin", plug)
    shutil.copy(GW / "guard.py", plug / "guard.py")
    (home / "config.yaml").write_text(yaml.safe_dump(lean_config(port, cfg_name), allow_unicode=True))
    env = [f"SEARXNG_URL=http://127.0.0.1:{port}"]
    if os.environ.get("VB_P0_KEY"):
        env.append("P0_API_KEY=" + os.environ["VB_P0_KEY"])
    for k in ("ANTHROPIC_TOKEN", "ANTHROPIC_BASE_URL"):
        if os.environ.get(k):
            env.append(f"{k}={os.environ[k]}")
    (home / ".env").write_text("\n".join(env) + "\n")
    os.chmod(home / ".env", 0o600)
    return home


def main():
    cfg_name = sys.argv[1]
    port = free_port()
    mock = start_mock(port)
    home = setup_home(port, cfg_name)
    import atexit
    atexit.register(shutil.rmtree, home, True)  # its .env holds the bench's model keys
    os.environ["HERMES_HOME"] = str(home)
    os.environ["SEARXNG_URL"] = f"http://127.0.0.1:{port}"
    os.environ.setdefault("TERMINAL_CWD", str(home))
    os.chdir(home)
    import logging
    logging.basicConfig(level=logging.WARNING, stream=sys.stderr)
    from hermes_cli.plugins import discover_plugins
    discover_plugins()
    from tools.mcp.manager import discover_mcp_tools
    names = discover_mcp_tools()
    print(json.dumps({"ready": True, "mcp_tools": len(names)}), flush=True)
    import voice_agent
    import guard
    from gateway.run import _resolve_runtime_agent_kwargs
    from run_agent import AIAgent

    for line in sys.stdin:
        job = json.loads(line)
        if "ask" in job:  # the brain's ask_agent (pipeline brain): one question, no HA
            t0 = time.monotonic()
            kw = _resolve_runtime_agent_kwargs()
            kw.pop("_fallback_notice", None)
            model = kw.pop("model", None) or voice_agent.model_of_config()
            from agent.primary_auth_fallback import RUNTIME_KEY
            kw.pop(RUNTIME_KEY, None)
            from hermes_cli.config import load_config
            from hermes_constants import parse_reasoning_effort
            from tools.toolsets import _get_platform_tools
            agent = AIAgent(model=model, **kw, quiet_mode=True, platform="api_server",
                            reasoning_config=parse_reasoning_effort("none"),
                            enabled_toolsets=sorted(_get_platform_tools(load_config(), "api_server")),
                            ephemeral_system_prompt=job.get("system") or "", skip_memory=True)
            try:
                res = agent.run_conversation(job["ask"])
            finally:
                agent.close()
            print(json.dumps({"reply": voice_agent.spoken(res.get("final_response") or ""),
                              "secs": round(time.monotonic() - t0, 3), "api_calls": res.get("api_calls")},
                             ensure_ascii=False), flush=True)
            continue
        case = job["case"]
        mock.reset(case.get("start") or {})
        hist: list = []
        replies, turns = [], []
        err = None
        t_case = time.monotonic()
        try:
            for text in case["turns"]:
                said = guard.normalize(text)
                user = f"{said}\n(Dave spoke {LANG[case['lang']]}. Reply in {LANG[case['lang']]} only. {TIME_LINE})"
                first: list = []
                t0 = time.monotonic()

                def on_delta(d, _f=first, _t=t0):
                    if d and not _f:
                        _f.append(time.monotonic() - _t)
                kw = _resolve_runtime_agent_kwargs()
                kw.pop("_fallback_notice", None)
                model = kw.pop("model", None) or voice_agent.model_of_config()
                from agent.primary_auth_fallback import RUNTIME_KEY
                kw.pop(RUNTIME_KEY, None)
                from hermes_cli.config import load_config
                from tools.toolsets import _get_platform_tools
                ucfg = load_config()
                from hermes_constants import parse_reasoning_effort
                agent = AIAgent(model=model, **kw, quiet_mode=True, platform="api_server",
                                reasoning_config=parse_reasoning_effort(CONFIGS[cfg_name][2]),
                                enabled_toolsets=sorted(_get_platform_tools(ucfg, "api_server")),
                                ephemeral_system_prompt=voice_agent.PROMPT, stream_delta_callback=on_delta,
                                max_iterations=voice_agent.MAX_ITERATIONS, skip_memory=True)
                try:
                    res = agent.run_conversation(user, conversation_history=list(hist))
                finally:
                    try:
                        agent.close()
                    except Exception:
                        pass
                reply = voice_agent.spoken(res.get("final_response") or "")
                dt = time.monotonic() - t0
                turns.append({"secs": round(dt, 3), "ttft": round(first[0], 3) if first else round(dt, 3),
                              "api_calls": res.get("api_calls"), "failed": bool(res.get("failed")),
                              "error": res.get("error"), "prompt_chars": len(getattr(agent, "_cached_system_prompt", "") or "")})
                replies.append(reply)
                hist += [{"role": "user", "content": user}, {"role": "assistant", "content": reply}]
                hist = voice_agent.window(hist)
        except Exception as e:
            import traceback
            err = f"{type(e).__name__}: {e}"
            traceback.print_exc(file=sys.stderr)
        v = mock.view()
        print(json.dumps({"case": case["id"], "config": cfg_name, "replies": replies, "turns": turns, "error": err,
                          "secs": round(time.monotonic() - t_case, 3), "state": v}, ensure_ascii=False), flush=True)


if __name__ == "__main__":
    main()
