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
# The aircon interlock: aircon_set runs only for an utterance with a request
# word (or a number) in it. "It's so hot" / "ร้อนจังเลย" has none: the model
# gets an error and asks instead. A false refusal costs a question, never a
# wrong switch (the model alone switched on for "ร้อนจังเลย" in ~1 of 15).
_REQUEST_ANYWHERE = re.compile(
    r"\d"
    r"|(?<!come )(?<!hold )(?<!going )\bon\b(?! fire)|\ban[\s.!]*$|^\W*ja\b"
    r"|\b(off|turn|switch|set|put|make|start|stop|cool|cooling|heat|heating|dry|fan|auto|warmer|cooler"
    r"|degrees?|yes|yeah|yep|yup|please|do it|do that|go ahead|ok|okay|sure"
    r"|aus|ein|bitte|gerne?|grad|klar|genau)\b"
    r"|\b(mach|schalt|stell|dreh|kühl|heiz|trocken|wärmer|kälter|einschalt|anmach|ausmach|ausschalt)"
    r"|เปิด|ปิด|ปรับ|ตั้ง|โหมด|องศา|(?<!ไม่)เย็น|(?<!ไม่)ใช่|(?<!ไม่)เอา|(?<!ไม่)ได้|โอเค|หน่อย|ด้วย|ขอ|ลด|เพิ่ม",
    re.I)
# Polite particles and room names count only as the WHOLE answer ("ครับ",
# "No, the bedroom one."): inside a sentence they end most Thai remarks
# ("ร้อนจังเลยครับ") and name rooms in remarks ("the bedroom is so hot").
_SEP = r"[\s,.!?]*"
_REQUEST_ALONE = re.compile(
    rf"^{_SEP}(?:(?:no|nein|ไม่ใช่|the|das|im|in the){_SEP})*"
    r"(?:bedroom|living room|schlafzimmer|wohnzimmer|ห้องนอน|ห้องนั่งเล่น|ครับ|ค่ะ|คะ|จ้ะ|จ้า)"
    rf"(?:{_SEP}(?:one|ครับ|ค่ะ|คะ|จ้ะ|จ้า))*{_SEP}$",
    re.I)


class _RequestWords:
    """`search(said)`: does the turn's (normalized) text ask for a change?"""

    @staticmethod
    def search(said: str):
        return _REQUEST_ANYWHERE.search(said) or _REQUEST_ALONE.search(said)


_REQUEST_WORDS = _RequestWords()
_AIRCON_WORDS = re.compile(r"air ?con|klima|แอร์|\bac\b|climate|heat pump", re.I)

# The TV (modules/nixos/tv-remote). Its mains plug ("TV Power Plug") cuts the
# TV hard and it does not come back by itself: switched only when the turn
# itself says plug (the model once "restarted" a frozen TV through it).
_PLUG_WORDS = re.compile(r"plug|stecker|steckdose|ปลั๊ก", re.I)
# The tv_* scripts answer {"error": ...}; what the model should do about it
# (the voice agent's old tv-remote skill, now next to the error itself).
TV_HINTS = (
    ("TV not reachable", "The TV is probably off: switch on \"TV\" with HassTurnOn (unless you just did), "
                         "then call this once more; if it fails again, tell Dave."),
    ("does not accept this key", "The TV still needs Dave's one-time approval at the TV: tell him, do not retry."),
    ("no such app", "Tell Dave in one short sentence that it is not installed; do not open another app."),
    ("say which app", "Pass the app's name in Latin letters, e.g. YouTube."),
)

# ------------------------------------------------------------ normalizer
_TH_UNITS = {"หนึ่ง": 1, "เอ็ด": 1, "สอง": 2, "สาม": 3, "สี่": 4, "ห้า": 5, "หก": 6, "เจ็ด": 7, "แปด": 8, "เก้า": 9}
_TH_U = "หนึ่ง|เอ็ด|สอง|สาม|สี่|ห้า|หก|เจ็ด|แปด|เก้า"
_TH_NUMBER = f"(?:(?:(ยี่|สอง|สาม|สี่|ห้า|หก|เจ็ด|แปด|เก้า)?สิบ)({_TH_U})?|({_TH_U}))"
# Right after a word that introduces a number (เป็น/ที่/แอร์/เสียง/...) or
# right before องศา/เปอร์เซ็นต์: inside ordinary words (สามารถ, เก้าอี้)
# the number words stay.
_TH_NUM_CTX = re.compile(f"(เป็น|ที่|ไว้ที่|ไปที่|แอร์|เสียง|ไฟ|ลง|ขึ้น)\\s*{_TH_NUMBER}(?=\\s*(?:องศา|เปอร์เซ็นต์|%)|\\s|$)")
_TH_NUM_UNIT = re.compile(f"{_TH_NUMBER}(?=\\s*(?:องศา|เปอร์เซ็นต์))")
# A bare number as the whole answer ("ยี่สิบหก" to "which temperature?").
_TH_NUM_ALONE = re.compile(f"^\\s*{_TH_NUMBER}(?=\\s*(?:ครับ|ค่ะ|คะ|จ้ะ|จ้า)?\\s*$)")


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
    t = _TH_NUM_ALONE.sub(lambda m: f"{_th_value(m.group(1), m.group(2), m.group(3))} ", t)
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
