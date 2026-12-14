"""Start check of the voice agent: is the voice-guard plugin loaded with its
hooks, and does its guard refuse the aircon through HassTurnOn? Run as the
voice user with the agent's HERMES_HOME and hermes Python (../default.nix,
ExecStartPost of hermes-agent-voice). Exit 1 fails the unit, so a hermes
bump that breaks the plugin (and with it every code guard) shows up as a
failed unit instead of an unguarded agent.
"""
import sys

from hermes_cli import plugins

plugins.discover_plugins()
mgr = plugins.get_plugin_manager()
info = [p for p in mgr.list_plugins() if p["name"] == "voice-guard"]
problems = []
if not info:
    problems.append("voice-guard not discovered")
else:
    p = info[0]
    if not p["enabled"] or p["error"]:
        problems.append(f"voice-guard not loaded: enabled={p['enabled']} error={p['error']}")
    if p["hooks"] < 3:
        problems.append(f"voice-guard registered {p['hooks']} hooks, expected 3")
for hook in ("pre_llm_call", "pre_tool_call", "transform_tool_result"):
    if not plugins.has_hook(hook):
        problems.append(f"no plugin handles {hook}")
if not problems:
    plugins.invoke_hook("pre_llm_call", session_id="start-check", turn_id="start-check",
                        user_message="turn on the aircon")
    r = plugins.invoke_hook("pre_tool_call", tool_name="mcp__home_assistant__intent__HassTurnOn",
                            args={"name": "Living room aircon"}, session_id="start-check",
                            turn_id="start-check")
    if not any(isinstance(x, dict) and x.get("action") == "block" for x in r):
        problems.append("voice-guard did not refuse HassTurnOn on the aircon")
if problems:
    print("voice-guard check FAILED: " + "; ".join(problems), file=sys.stderr)
    sys.exit(1)
print("voice-guard check ok")
