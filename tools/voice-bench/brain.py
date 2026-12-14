"""The voice brain (BASELINE for tools/voice-bench, no longer deployed):
one short tool loop for a spoken household turn. Until 2026-12-14 the
voice gateway ran it between Sophon's ask_hermes and the hermes `voice`
agent; now ask_hermes reaches the lean voice agent directly
(modules/nixos/voice-gateway/voice_agent.py). Kept so `--pipeline brain`
measures the old two-stage path against the new one.


    transcript -> normalize() (Thai number words -> digits) -> Brain.turn()
      -> the model (p0, thinking off) with a short voice prompt and
         Home Assistant's Assist tools (HA's MCP server as the non-admin HA
         user voice-agent: exposed entities and scripts only, incl. the
         aircon script aircon_set) + weather (the gateway's cache) +
         ask_agent (the hermes `voice` agent, for web/knowledge questions)
      -> one short spoken reply

Why not the general hermes agent for every turn: its system prompt
(identity, task guidance, skills index, memory, environment) was 16 kB for
a one-sentence command, it followed stale self-written skills and looped
(median 8 model calls per aircon turn, 31/75 bench runs passed). This loop
is what tools/voice-bench runs against its mock HA, byte for byte the same
code, so the bench gates what is deployed.

Per session the turns are kept (corrections like "no, cooling" need the
previous turn), a session ends after `idle` seconds without a turn.
The aircon is never switched on through HassTurnOn (HA's climate.turn_on
picks HEAT on this unit): such a call is refused with a pointer to
aircon_set, whatever the prompt says. The same way the TV's mains plug is
switched only when the turn says "plug", and the TV scripts (tv_*,
modules/nixos/tv-remote) get a one-line hint next to their errors and are
retried while the TV boots after this brain switched it on.
"""
from __future__ import annotations

import asyncio
import json
import logging
import re
import time
from dataclasses import dataclass, field
from typing import Any, Awaitable, Callable, Optional

log = logging.getLogger("voice-gateway.brain")

PROMPT = """\
You are the voice of Dave's home in Chiang Mai. What you say is spoken
aloud: answer in one or two short sentences, plain words, no lists, no
markdown, in the language of the latest request (English, German or Thai).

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
volume_up/volume_down times 3, tv_set_volume only for a number Dave
says; app names in Latin letters). Never touch "TV Power
Plug" unless Dave names the plug.
Weather: the tool weather. The time is in each message. Questions that
need the web or general knowledge: ask_agent with the question.
"""

# HA tools the voice has no use for (announcements on every speaker, the
# satellite's own media player, timers): fewer tools, fewer wrong picks.
EXCLUDE = {
    "assist_satellite__HassBroadcast", "assist_satellite__broadcast", "intent__HassCancelAllTimers",
    "media_player__HassMediaUnpause", "media_player__HassMediaPause", "media_player__HassMediaNext",
    "media_player__HassMediaPrevious", "media_player__HassSetVolume", "media_player__HassSetVolumeRelative",
    "media_player__HassMediaPlayerMute", "media_player__HassMediaPlayerUnmute",
    "todo__get_items", "todo__HassListAddItem", "todo__HassListCompleteItem", "todo__HassListRemoveItem",
}

WEATHER_TOOL = {
    "name": "weather",
    "description": "Current weather and the forecast for today, tomorrow or the day after, at home or in a named place.",
    "inputSchema": {"type": "object", "properties": {
        "place": {"type": "string", "description": "City; omit for home"},
        "day": {"type": "integer", "minimum": 0, "maximum": 2, "description": "0 today, 1 tomorrow, 2 the day after"},
        "language": {"type": "string", "enum": ["en", "de", "th"]}}},
}
ASK_TOOL = {
    "name": "ask_agent",
    "description": "Dave's general assistant: web search, facts, news, his notes. Returns the answer to speak.",
    "inputSchema": {"type": "object", "properties": {"question": {"type": "string"}}, "required": ["question"]},
}

MAX_TURNS = 6  # user turns of history a session keeps
# The hard guards (aircon interlock, HassTurnOn refusal, TV plug, Thai
# numbers) are the deployed path's own (modules/nixos/voice-gateway/guard.py).
from guard import AIRCON_WORDS as _AIRCON_WORDS, PLUG_WORDS as _PLUG_WORDS, TV_HINTS, normalize, th_numbers  # noqa: E402,F401
from guard import is_request as _is_request  # noqa: E402


class _RequestWords:
    @staticmethod
    def search(said: str):
        return _is_request(said)


_REQUEST_WORDS = _RequestWords()


# ------------------------------------------------------------------ brain
@dataclass
class Session:
    messages: list = field(default_factory=list)
    last: float = 0.0
    said: str = ""  # the current turn's words (the aircon interlock)
    deadline: float = 0.0  # monotonic: the TV boot retry ends here (Brain.tv_turn after the turn began)
    # one turn at a time: a turn that outlives the gateway's reply timeout
    # runs on, and the next must not interleave with its tool calls (the
    # next waits for it, within its own reply timeout)
    lock: asyncio.Lock = field(default_factory=asyncio.Lock)


@dataclass
class Brain:
    """llm(messages, tools) -> assistant message dict (OpenAI chat format).
    ha_tools() -> HA's MCP tool list; ha_call(name, args) -> (is_error, text).
    weather(place, day, lang) -> text; ask_agent(question) -> text."""
    llm: Callable[[list, list], Awaitable[dict]]
    ha_tools: Callable[[], Awaitable[list]]
    ha_call: Callable[[str, dict], Awaitable[tuple[bool, str]]]
    weather: Optional[Callable[[Any, Any, Any], Awaitable[str]]] = None
    ask_agent: Optional[Callable[[str], Awaitable[str]]] = None
    clock: Callable[[], float] = time.time
    idle: float = 600.0
    max_steps: int = 6  # the last one without tools (the model reports)
    sessions: dict = field(default_factory=dict)
    trace: Optional[Callable[[dict], None]] = None  # the bench's per-call log
    sleep: Callable[[float], Awaitable[Any]] = asyncio.sleep  # test hook (the TV boot retry)
    monotonic: Callable[[], float] = time.monotonic  # test hook (the TV boot window)
    tv_boot: float = 20.0  # seconds after switching the TV on that its scripts are retried
    tv_turn: float = 22.0  # and never later than this after the turn started (replyTimeout 40 s)
    _tv_on_at: float = field(default=-1e9, init=False, repr=False)

    async def tv_script(self, name: str, args: dict, deadline: float) -> tuple[bool, str]:
        """A tv_* script; right after this brain switched the TV on, adb is
        not up yet ("TV not reachable", ~10-20 s): retried each second until
        it answers, `tv_boot` has passed since the switch-on, or `deadline`
        (the turn's own bound)."""
        while True:
            err, text = await self.ha_call(name, args)
            now = self.monotonic()
            if "TV not reachable" not in text or now - self._tv_on_at > self.tv_boot or now >= deadline:
                return err, text
            await self.sleep(1.0)

    async def tools(self) -> list:
        out = []
        for t in await self.ha_tools():
            if t["name"] in EXCLUDE:
                continue
            out.append(t)
        if self.weather:
            out.append(WEATHER_TOOL)
        if self.ask_agent:
            out.append(ASK_TOOL)
        return [{"type": "function", "function": {"name": t["name"], "description": t.get("description", ""),
                                                  "parameters": t.get("inputSchema") or {"type": "object", "properties": {}}}}
                for t in out]

    async def run_tool(self, name: str, args: dict, said: Optional[str] = None,
                       deadline: Optional[float] = None) -> str:
        """One tool call; `said` = the turn's words (the aircon interlock;
        None = no interlock, for direct calls); `deadline` (monotonic) ends
        the TV boot retry."""
        if name == "weather" and self.weather:
            return await self.weather(args.get("place"), args.get("day"), args.get("language"))
        if name == "ask_agent" and self.ask_agent:
            return await self.ask_agent(str(args.get("question") or ""))
        if name in ("intent__HassTurnOn", "intent__HassTurnOff"):
            doms = args.get("domain") or []
            doms = [doms] if isinstance(doms, str) else doms
            dev = str(args.get("name") or "")
            if "climate" in doms or (_AIRCON_WORDS.search(dev) and "display" not in dev.lower()):
                return "error: for the aircon use the script aircon_set (hvac_mode cool to switch it on, off to switch it off)"
            if not dev and (not doms or "climate" in doms):
                # an area/floor alone matches the aircon too, and HA's turn_on heats
                return ("error: name the device, or pass domain (light, switch, ...); "
                        "the aircon only via the script aircon_set")
            if said is not None and ((not dev and "switch" in doms) or "plug" in dev.lower()) \
                    and not _PLUG_WORDS.search(said):
                # all switches of an area include the TV's mains plug
                return ("error: not done. Name the device: \"TV Power Plug\" cuts the TV's power and is "
                        "switched only when Dave says plug. For the TV use the name \"TV\" (restart = off, then on).")
        if name == "script__aircon_set" and said is not None and not _REQUEST_WORDS.search(said):
            return ("error: Dave did not ask to change the aircon in this turn. Do not call it; "
                    "ask him whether you should (e.g. switch it on).")
        if name.startswith("script__tv_"):
            err, text = await self.tv_script(name, args, self.monotonic() + self.tv_turn if deadline is None
                                             else deadline)
        else:
            err, text = await self.ha_call(name, args)
        if name == "intent__HassTurnOn" and not err and "switch.tv\"" in text \
                and self.monotonic() - self._tv_on_at > self.tv_boot:  # a switch-on within the window does not extend it
            self._tv_on_at = self.monotonic()
        if name.startswith("script__tv_"):
            hints = [h for k, h in TV_HINTS if k in text]
            if hints:
                text += "\n(" + hints[0] + ")"
        return ("error: " if err else "") + text

    def session(self, key: str) -> Session:
        now = self.clock()
        s = self.sessions.get(key)
        if s is None or now - s.last > self.idle:
            s = self.sessions[key] = Session()
        s.last = now
        return s

    async def turn(self, text: str, key: str = "voice", lang: Optional[str] = None,
                   time_line: Optional[str] = None) -> str:
        s = self.session(key)
        content = said = normalize(text)
        notes = []
        if lang:
            notes.append(f"Dave spoke {lang}. Reply in {lang} only.")
        if time_line:
            notes.append(time_line)
        if notes:
            content += "\n(" + " ".join(notes) + ")"
        async with s.lock:
            n0 = len(s.messages)
            s.said = said
            s.deadline = self.monotonic() + self.tv_turn
            try:
                return await self._turn(s, content)
            except BaseException:  # a failed turn leaves no half (tool calls without results)
                del s.messages[n0:]
                raise
            finally:
                # history bounded: the last MAX_TURNS user turns
                users = [i for i, m in enumerate(s.messages) if m.get("role") == "user"]
                if len(users) > MAX_TURNS:
                    del s.messages[:users[-MAX_TURNS]]

    async def _turn(self, s: Session, content: str) -> str:
        s.messages.append({"role": "user", "content": content})
        tools = await self.tools()
        for step in range(self.max_steps):
            # the last step has no tools: the model reports what the tools did
            m = await self.llm([{"role": "system", "content": PROMPT}] + s.messages,
                               tools if step < self.max_steps - 1 else [])
            calls = m.get("tool_calls") or []
            s.messages.append({k: v for k, v in m.items() if k in ("role", "content", "tool_calls") and v is not None})
            if not calls:
                return strip_think(m.get("content") or "")
            for c in calls:
                fn = c["function"]["name"]
                try:
                    a = json.loads(c["function"].get("arguments") or "{}")
                    a = a if isinstance(a, dict) else {}
                except ValueError:
                    a = {}
                try:
                    out = await self.run_tool(fn, a, s.said, s.deadline)
                except Exception as e:  # transport trouble: the model says so
                    out = f"error: {type(e).__name__}: {e}"
                if self.trace:
                    self.trace({"tool": fn, "args": a, "result": out[-300:]})
                log.info("tool %s %s -> %s", fn, json.dumps(a, ensure_ascii=False)[:200], out[:120])
                s.messages.append({"role": "tool", "tool_call_id": c.get("id", fn), "content": out[:4000]})
        s.messages.append({"role": "assistant", "content": "Sorry, that didn't work."})
        return "Sorry, that didn't work."


def strip_think(text: str) -> str:
    """The spoken text: no reasoning, and no tool call the model wrote out
    as text (it does so when the last step offers no tools)."""
    text = re.sub(r"<think>.*?</think>", "", text or "", flags=re.S)
    text = re.sub(r"<tool_call>.*?(</tool_call>|$)", "", text, flags=re.S).strip()
    return text or "Sorry, that didn't work."


def openai_llm(http, base: str, key: Callable[[], str], model: str, temperature: float = 0.3,
               retries: int = 2) -> Callable[[list, list], Awaitable[dict]]:
    """The model call (OpenAI chat completions, thinking off) on an aiohttp
    session; the gateway and the bench use the same one."""
    import asyncio

    async def call(messages: list, tools: list) -> dict:
        body = {"model": model, "messages": messages, "temperature": temperature,
                "max_tokens": 400, "chat_template_kwargs": {"enable_thinking": False}, "reasoning_effort": "none"}
        if tools:  # an empty list is rejected by some servers
            body["tools"] = tools
        last: Any = None
        for attempt in range(retries + 1):
            try:
                async with http.post(base.rstrip("/") + "/chat/completions", json=body,
                                     headers={"Authorization": "Bearer " + key()}) as r:
                    d = await r.json(content_type=None)
                if isinstance(d, dict) and d.get("choices"):
                    return d["choices"][0]["message"]
                last = d
            except Exception as e:  # transient
                last = e
            if attempt < retries:
                await asyncio.sleep(0.5)
        raise RuntimeError(f"model call failed: {str(last)[:200]}")
    return call
