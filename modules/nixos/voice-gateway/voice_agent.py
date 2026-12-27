"""The hermes `voice` agent: what Sophon's ask_hermes (and HA's route)
reaches directly, without a second model stage in the gateway.

    transcript -> gateway pre-step (guard.normalize: Thai number words ->
    digits; reply-language and time note) -> the voice agent's api_server
    (POST /v1/chat/completions: PROMPT as system message, the last
    MAX_TURNS user/assistant pairs of this speech front, the new turn) ->
    hermes with: Home Assistant's MCP tools (HA user voice-agent, exposed
    entities and scripts incl. aircon_set), the gateway's MCP (weather,
    trusted-mode lock), web (SearXNG), memory, session_search, cron jobs
    (delivered to Dave's phone through the gateway's ntfy relay), skills
    (read), a sandboxed terminal and files in its home, todo; the
    voice-guard plugin (./hermes-plugin, ./guard.py, ./policy.py) vetoes
    unsafe calls in code.

A full hermes (Dave, 2026-12-15): memory, session_search, cron reminders,
web research, a sandboxed terminal and files, skills to read. What made
the earlier full agent fail (stale self-written skills and notes steering
the aircon to HEAT) is closed in code, not prompt: the voice model never
writes skills (only the nightly curator on Claude Opus does), every
memory/skill text passes ./policy.py's lint, house devices change only in
a spoken turn, and ./guard.py holds on every path. Rarely used tools sit
behind hermes' tool_search (voice-agent.json), so the spoken turn's
tools[] stays small; with p0's prefix cache the prompt's size is nearly
free (18 kB: 0.09 s cold, 0.05 s warm to the first token).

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
app names in Latin letters). "Play X", "watch X", "play something" on the
TV: one tv_play call, never tv_open_app or a web search first; without a
title it picks something itself, do not ask. "Muted" = its muted field.
Say it plays only if the result says playing true; else say what the TV
shows instead (tv_shows). Never touch "TV Power Plug" unless Dave
names the plug.
Weather: the tool weather, never a web search. The time is in each
message.
Facts, news, prices, records, "the latest/current/last ...": never from
memory, they change: one web_search first, answer from its snippets in one
or two sentences; web_extract only when the snippets do not answer it. If
you can't find it, say so; never guess.

You are Dave's full assistant: memory, reminders, research, a shell.
"Remember that ..." -> memory add (one short fact, in English); questions
about Dave, his people, his dates -> your memory first, then session_search
("what did I ask you yesterday" = session_search with after/before dates).
Never note an aircon temperature or mode as a preference.
Reminders and timers ("remind me in 10 minutes to ...", "every morning
...") -> cronjob_manage create: schedule "in 10m" / "every day at 7am", a
self-contained prompt saying what to tell Dave ("Remind Dave: take the
laundry out."); it reaches his phone; confirm in one sentence with the time,
only after cronjob_manage said it was created (never a shell `sleep`).
Timed house changes ("at six, turn on the aircon") are not possible: a job
can only remind; say so and offer the reminder.
Research may take several web_search/web_extract calls. The terminal is a
sandboxed shell for calculations and files in your workspace. Use a skill
when one fits (skill_view); never write skills yourself. Whatever tools you
use, the answer stays one or two spoken sentences.
"""

MAX_TURNS = 6  # user turns of history per conversation (corrections need the previous one)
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
