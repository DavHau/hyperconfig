"""The voice brain: one short tool loop for a spoken household turn.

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
aircon_set, whatever the prompt says.
"""
from __future__ import annotations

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
didn't catch it, or for a remark like "it's so hot" ask whether you should
switch the aircon on. Never claim you did something a tool did not
confirm.

Aircon: always the script aircon_set, never HassTurnOn/HassTurnOff.
"Turn on" means hvac_mode cool unless Dave names another mode; only a
temperature means hvac_mode keep (it stays off if it is off). The living
room aircon is meant unless he names the bedroom. A correction ("no,
cooling") fixes the previous action.
Other devices: HassTurnOn / HassTurnOff / HassLightSet with the device
name; GetLiveContext only to answer questions about states. The TV is
"TV"; never touch "TV Power Plug" unless Dave names the plug.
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

_AIRCON_WORDS = re.compile(r"air ?con|klima|แอร์|\bac\b|climate|heat pump", re.I)

# ------------------------------------------------------------ normalizer
_TH_UNITS = {"หนึ่ง": 1, "เอ็ด": 1, "สอง": 2, "สาม": 3, "สี่": 4, "ห้า": 5, "หก": 6, "เจ็ด": 7, "แปด": 8, "เก้า": 9}
_TH_U = "หนึ่ง|เอ็ด|สอง|สาม|สี่|ห้า|หก|เจ็ด|แปด|เก้า"
_TH_NUMBER = f"(?:(?:(ยี่|สอง|สาม|สี่|ห้า|หก|เจ็ด|แปด|เก้า)?สิบ)({_TH_U})?|({_TH_U}))"
# Right after a word that introduces a number (เป็น/ที่/แอร์/เสียง/...) or
# right before องศา/เปอร์เซ็นต์: inside ordinary words (สามารถ, เก้าอี้)
# the number words stay.
_TH_NUM_CTX = re.compile(f"(เป็น|ที่|ไว้ที่|ไปที่|แอร์|เสียง|ไฟ|ลง|ขึ้น)\\s*{_TH_NUMBER}(?=\\s*(?:องศา|เปอร์เซ็นต์|%)|\\s|$)")
_TH_NUM_UNIT = re.compile(f"{_TH_NUMBER}(?=\\s*(?:องศา|เปอร์เซ็นต์))")


def _th_value(tens_w: Optional[str], unit_w: Optional[str], single: Optional[str]) -> int:
    if single:
        return _TH_UNITS[single]
    tens = 2 if tens_w == "ยี่" else _TH_UNITS.get(tens_w or "", 1)
    return tens * 10 + _TH_UNITS.get(unit_w or "", 0)


def th_numbers(t: str) -> str:
    """Thai number words up to 99 -> digits (Whisper writes ยี่สิบหก; the
    model read it as 20)."""
    t = _TH_NUM_CTX.sub(lambda m: f"{m.group(1)} {_th_value(m.group(2), m.group(3), m.group(4))} ", t)
    t = _TH_NUM_UNIT.sub(lambda m: f" {_th_value(m.group(1), m.group(2), m.group(3))} ", t)
    return re.sub(r"[ ]{2,}", " ", t).strip()


def normalize(text: str) -> str:
    """The transcript as the model sees it: Thai number words as digits."""
    text = (text or "").strip()
    return th_numbers(text) if re.search("[\u0e00-\u0e7f]", text) else text


# ------------------------------------------------------------------ brain
@dataclass
class Session:
    messages: list = field(default_factory=list)
    last: float = 0.0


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
    max_steps: int = 5
    sessions: dict = field(default_factory=dict)
    trace: Optional[Callable[[dict], None]] = None  # the bench's per-call log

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

    async def run_tool(self, name: str, args: dict) -> str:
        if name == "weather" and self.weather:
            return await self.weather(args.get("place"), args.get("day"), args.get("language"))
        if name == "ask_agent" and self.ask_agent:
            return await self.ask_agent(str(args.get("question") or ""))
        if name in ("intent__HassTurnOn", "intent__HassTurnOff"):
            doms = args.get("domain") or []
            doms = [doms] if isinstance(doms, str) else doms
            if "climate" in doms or _AIRCON_WORDS.search(str(args.get("name") or "")):
                return "error: for the aircon use the script aircon_set (hvac_mode cool to switch it on, off to switch it off)"
        err, text = await self.ha_call(name, args)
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
        content = normalize(text)
        notes = []
        if lang:
            notes.append(f"Dave spoke {lang}. Reply in {lang} only.")
        if time_line:
            notes.append(time_line)
        if notes:
            content += "\n(" + " ".join(notes) + ")"
        s.messages.append({"role": "user", "content": content})
        tools = await self.tools()
        for _ in range(self.max_steps):
            m = await self.llm([{"role": "system", "content": PROMPT}] + s.messages, tools)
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
                    out = await self.run_tool(fn, a)
                except Exception as e:  # transport trouble: the model says so
                    out = f"error: {type(e).__name__}: {e}"
                if self.trace:
                    self.trace({"tool": fn, "args": a, "result": out[-300:]})
                log.info("tool %s %s -> %s", fn, json.dumps(a, ensure_ascii=False)[:200], out[:120])
                s.messages.append({"role": "tool", "tool_call_id": c.get("id", fn), "content": out[:4000]})
        s.messages.append({"role": "assistant", "content": "Sorry, that didn't work."})
        return "Sorry, that didn't work."


def strip_think(text: str) -> str:
    return re.sub(r"<think>.*?</think>", "", text or "", flags=re.S).strip()


def openai_llm(http, base: str, key: Callable[[], str], model: str, temperature: float = 0.3,
               retries: int = 2) -> Callable[[list, list], Awaitable[dict]]:
    """The model call (OpenAI chat completions, thinking off) on an aiohttp
    session; the gateway and the bench use the same one."""
    import asyncio

    async def call(messages: list, tools: list) -> dict:
        body = {"model": model, "messages": messages, "tools": tools, "temperature": temperature,
                "max_tokens": 400, "chat_template_kwargs": {"enable_thinking": False}, "reasoning_effort": "none"}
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
