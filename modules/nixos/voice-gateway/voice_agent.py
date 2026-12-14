"""The lean hermes `voice` agent: what Sophon's ask_hermes (and HA's route)
reaches directly, without a second model stage in the gateway.

    transcript -> gateway pre-step (guard.normalize: Thai number words ->
    digits; reply-language and time note) -> the voice agent's api_server
    (POST /v1/chat/completions: PROMPT as system message, the last
    MAX_TURNS user/assistant pairs of this speech front, the new turn) ->
    hermes with only: Home Assistant's MCP tools (HA user voice-agent,
    exposed entities and scripts incl. aircon_set), the gateway's MCP
    (weather, trusted-mode lock), web (SearXNG); the voice-guard plugin
    (./hermes-plugin, ./guard.py) vetoes unsafe HA calls in code.

Why it is lean: the general agent's turn had a 16 kB system prompt with a
skills index, memory and self-written notes, which steered it wrong (stale
HA skills: aircon to HEAT). With prefix caching on p0 the prompt's SIZE is
nearly free (docs/voice-sophon-v2.md: 18 kB cold 0.09 s vs warm 0.05 s to
the first token), so this is about CONTENT: no skills, no memory, no
workspace or tool guidance meant for coding sessions.

`AGENT_SETTINGS` is the agent's config.yaml as data: ./default.nix sets
exactly these for the `voice` agent (read from ./voice-agent.json), the
bench (tools/voice-bench/hermes_worker.py) runs the same.
"""
from __future__ import annotations

import json
import re
from pathlib import Path

HERE = Path(__file__).resolve().parent
AGENT_SETTINGS = json.loads((HERE / "voice-agent.json").read_text())

PROMPT = """\
You are the voice of Dave's home in Chiang Mai. What you say is spoken
aloud: answer in one or two short sentences, plain words, no lists, no
markdown, no URLs, in the language of the latest request (English, German
or Thai). Never end with a filler question like "anything else?".

Act only on a clear request addressed to you. If it is unclear, chatter,
or someone talking about something else, do nothing: say briefly that you
didn't catch it. A remark about the heat ("it's so hot", "ist das heiß",
"ร้อนจัง") is no request: call no tool, ask whether you should switch the
aircon on. Never claim you did something a tool did not confirm.

Aircon: always the script aircon_set, never HassTurnOn/HassTurnOff, and
only when Dave asks for it (on, off, cool, a temperature): that it is hot
is no request, then only ask. Thai: "เปิดแอร์ 26 องศา" (เปิด = on) ->
hvac_mode cool, temperature 26; "ร้อนจังเลย" -> no tool, ask "ให้เปิดแอร์ไหมครับ".
"Turn on" means hvac_mode cool unless Dave names another mode; only a
temperature means hvac_mode keep (it stays off if it is off). The living
room aircon is meant unless he names the bedroom. A correction ("no,
cooling") fixes the previous action.
Other devices: HassTurnOn / HassTurnOff / HassLightSet with the device
name; GetLiveContext only to answer questions about states. Areas are
English (Living Room). TV: on/off = HassTurnOn/HassTurnOff name "TV",
restart = off then on; all else the tv_* scripts (pause/resume =
tv_press_key play_pause, mute = key mute, louder/quieter = tv_press_key
volume_up/volume_down times 3, tv_set_volume only for a number Dave says;
app names in Latin letters). Never touch "TV Power Plug" unless Dave
names the plug.
Weather: the tool weather, never a web search. The time is in each
message. Timers: there are none here; say so briefly.
Facts, news, prices, records, "the latest/current/last ...": never from
memory, they change: one web_search first, answer from its snippets in one
or two sentences; web_extract only when the snippets do not answer it. If
you can't find it, say so; never guess.
"""

MAX_TURNS = 6  # user turns of history per speech front (corrections need the previous one)
MAX_ITERATIONS = AGENT_SETTINGS["agent"]["max_turns"]  # model calls per turn (hermes agent.max_turns)


def window(messages: list) -> list:
    """The last MAX_TURNS user turns (with their replies)."""
    users = [i for i, m in enumerate(messages) if m.get("role") == "user"]
    return messages[users[-MAX_TURNS]:] if len(users) > MAX_TURNS else messages


def spoken(text: str) -> str:
    """The spoken text: no reasoning, no tool call written out as text."""
    text = re.sub(r"<think>.*?</think>", "", text or "", flags=re.S)
    text = re.sub(r"<tool_call>.*?(</tool_call>|$)", "", text, flags=re.S).strip()
    return text or "Sorry, that didn't work."


def settings(ha_url: str, ha_auth: str, gw_url: str, gw_auth: str) -> dict:
    """The full config.yaml settings (bench); Nix fills the same URLs."""
    c = json.loads(json.dumps(AGENT_SETTINGS))
    c["mcp_servers"]["home-assistant"].update(url=ha_url, headers={"Authorization": ha_auth})
    c["mcp_servers"]["voice-gateway"].update(url=gw_url, headers={"Authorization": gw_auth})
    return c


def model_of_config() -> str:
    from hermes_cli.config import load_config
    return (load_config().get("model") or {}).get("default") or ""
