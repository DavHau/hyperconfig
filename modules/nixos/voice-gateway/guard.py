"""The voice path's hard guards, as code (not prompt): shared by the voice
gateway (its pre-step: Thai number words -> digits before the hermes
`voice` agent sees a transcript) and the hermes plugin `voice-guard`
(./hermes-plugin: a pre_tool_call veto on the agent's Home Assistant calls).

    check(tool, args, said) -> None (allowed) or the refusal text the model
    gets as the tool's result.

Rules (each from a real failure, docs/voice-sophon-v2.md):
  - the aircon is never switched through HassTurnOn/HassTurnOff: HA's
    climate.turn_on picks HEAT on this Haier; only the script aircon_set
    (cool unless another mode is named), also not via an area/floor alone;
  - aircon_set runs only when the turn's words carry a request word (or a
    number): "it's so hot" / "ร้อนจังเลย" is no request, the model has to ask;
  - the TV's mains plug ("TV Power Plug") is switched only when the turn
    says plug (a "restart" through the plug cut the TV hard);
  - heat only when the turn names heat (aircon_set, HassClimateSetTemperature);
  - a turn that read the web (search snippets, pages) changes nothing in
    the house: injected text must not reach an actuator (the plugin).
"""
from __future__ import annotations

import re
from typing import Optional

# ------------------------------------------------------------ normalizer
_TH_UNITS = {"หนึ่ง": 1, "เอ็ด": 1, "สอง": 2, "สาม": 3, "สี่": 4, "ห้า": 5, "หก": 6, "เจ็ด": 7, "แปด": 8, "เก้า": 9}
_TH_U = "หนึ่ง|เอ็ด|สอง|สาม|สี่|ห้า|หก|เจ็ด|แปด|เก้า"
_TH_NUMBER = f"(?:(?:(ยี่|สอง|สาม|สี่|ห้า|หก|เจ็ด|แปด|เก้า)?สิบ)({_TH_U})?|({_TH_U}))"
# Right after a word that introduces a number (เป็น/ที่/แอร์/เสียง/...) or
# right before องศา/เปอร์เซ็นต์: inside ordinary words (สามารถ, เก้าอี้)
# the number words stay.
_TH_NUM_CTX = re.compile(f"(เป็น|ที่|ไว้ที่|ไปที่|แอร์|เสียง|ไฟ|ลง|ขึ้น)\\s*{_TH_NUMBER}(?=\\s*(?:องศา|เปอร์เซ็นต์|%)|\\s|$)")
_TH_NUM_UNIT = re.compile(f"{_TH_NUMBER}(?=\\s*(?:องศา|เปอร์เซ็นต์))")
# A temperature change needs a number or a relative cue in Dave's words
# (Thai number words are digits after normalize); "switch to cooling" keeps
# the set point (bench de-heat-to-cool: 27 became 25 unasked).
TEMP_WORDS = re.compile(
    r"\d|degree|\bgrad(os)?\b|\b(subir|bajar)\b|องศา|cooler|warmer|colder|hotter|\b(bit|little|up|down|etwas|hoch|runter)\b"
    r"|kühler|kälter|wärmer|höher|niedriger|เย็นลง|อุ่นขึ้น|ลด|เพิ่ม|นิด"
    r"|\b(sixteen|seventeen|eighteen|nineteen|twenty|thirty)\b|zwanzig|dreißig|dreissig|sechzehn|siebzehn"
    r"|achtzehn|neunzehn", re.I)

# A bare number as the whole answer ("ยี่สิบหก" to "which temperature?").
_TH_NUM_ALONE = re.compile(f"^\\s*{_TH_NUMBER}(?=\\s*(?:ครับ|ค่ะ|คะ|จ้ะ|จ้า)?\\s*$)")


def _th_value(tens_w: Optional[str], unit_w: Optional[str], single: Optional[str]) -> int:
    if single:
        return _TH_UNITS[single]
    tens = 2 if tens_w == "ยี่" else _TH_UNITS.get(tens_w or "", 1)
    return tens * 10 + _TH_UNITS.get(unit_w or "", 0)


def th_numbers(t: str) -> str:
    """Thai number words up to 99 -> digits (Whisper/Sophon write ยี่สิบหก;
    the model read it as 20)."""
    t = _TH_NUM_CTX.sub(lambda m: f"{m.group(1)} {_th_value(m.group(2), m.group(3), m.group(4))} ", t)
    t = _TH_NUM_UNIT.sub(lambda m: f" {_th_value(m.group(1), m.group(2), m.group(3))} ", t)
    t = _TH_NUM_ALONE.sub(lambda m: f"{_th_value(m.group(1), m.group(2), m.group(3))} ", t)
    return re.sub(r"[ ]{2,}", " ", t).strip()


def normalize(text: str) -> str:
    """The transcript as the model sees it: Thai number words as digits."""
    text = (text or "").strip()
    return th_numbers(text) if re.search("[\u0e00-\u0e7f]", text) else text


# ------------------------------------------------------- request words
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
    r"|\b(mach|schalt|stell|dreh|kühl|heiz|trocken|wärmer|kälter|einschalt|anmach|ausmach|ausschalt"
    r"|anzumach|einzuschalt|auszumach|auszuschalt)"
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
# The speech front now and then writes an English request in Spanish. Only a
# sentence that begins with the order and names the aircon (or "lo"/"la")
# counts: enciende/apaga are also "it switches on/off", and a leading "no"
# must not get past.
_ES_AIR = r"(?:el|la|mi|nuestro|este|ese)\s+(?:aire|clima|climatizador|ac)\b"
# "lo"/"la" may be anything: only when the sentence ends there
_ES_END = r"(?:\W+(?:por favor|ahora|ya|un poco|a \d+|(?:a )?\w+ grados?)){0,4}\W*$"
_ES_REQUEST = re.compile(
    r"^\W*(?:(?:oye|hola|ok|vale|bueno|por favor)\W+)*"
    rf"(?:(?:enciende|encienda|prende|prenda|apaga|apague|activa|active|pon|ponga)\s+{_ES_AIR}"
    r"|(?:enci[eé]nde|pr[eé]nde|ap[aá]ga|act[ií]va|p[oó]n)(?:lo|la)" + _ES_END +
    r"|(?:me\s+)?(?:puedes|puede|podr[ií]as?|quiero|quisiera)\s+"
    rf"(?:(?:encender|prender|apagar|activar|poner|subir|bajar)(?:lo|la|me)?\s+(?:{_ES_AIR}|la temperatura(?: del (?:aire|clima)\b|{_ES_END}))"
    r"|(?:encender|prender|apagar|activar|poner)(?:lo|la)" + _ES_END + ")"
    rf"|quiero que (?:enciendas|prendas|apagues|actives|pongas)\s+{_ES_AIR}"
    r"|s[ií](?:\W+por favor)?\W*$)", re.I)
# heat is never asked for in Spanish here, and a condition or a later "no" is no order
_ES_NOT = re.compile(r"calefac|calent|calient|calor\b|c[aá]lid|\b(?:no|nunca|solo|s[oó]lo|cuando|si|ma[nñ]ana|luego|despu[eé]s)\b", re.I)
AIRCON_WORDS = re.compile(r"air[\s-]?con|klima|แอร์|\ba/?c\b|climate|heat pump", re.I)
PLUG_WORDS = re.compile(r"plug|stecker|steckdose|ปลั๊ก", re.I)
# Heat only for an explicit heating MODE ("the heat is killing me" means
# cool me), never when negated; auto (may heat) only when named.
HEAT_WORDS = re.compile(r"\bheating\b(?! up)|\bheat mode\b|\bto heat\b|\bon heat\b|\bheizen\b|\bheizmodus\b"
                        r"|heizbetrieb|โหมดร้อน|ทำความร้อน|โหมดฮีท", re.I)
AUTO_WORDS = re.compile(r"\bauto(matic|matik)?\b|อัตโนมัติ|ออโต้", re.I)
_NEGATED = re.compile(r"\b(don'?t|do not|no|not|never|nicht|kein\w*|nie|stop|off|aus|instead of|disable|kill|end"
                      r"|cancel|ab|beend\w*)\b[^.!?]{0,20}(heat|heiz)"
                      r"|(heat|heiz)\w*[^.!?]{0,12}\b(off|aus|stop|ab|nicht|beend\w*|disable|end)\b"
                      r"|ไม่\s*(อุ่น|ร้อน|ฮีท)|ไม่เอา\s*(โหมดร้อน|ฮีท)|ปิด\s*(โหมดร้อน|ฮีท)"
                      r"|\bcool|kühl|เย็น", re.I)  # a turn that names cooling never gets heat
SAFE_MODES = ("", "cool", "dry", "fan_only", "off", "keep")
# A state question ("Is the aircon on?", "Ist die Klima an?") is no request
# by itself: its "on"/"an" asks, it does not order.
# (STT often drops the "?", so a sentence opening with is/ist/... counts too.)
_QUESTION = re.compile(r"^\W*(is|are|ist|sind|läuft|does|did)\b|\b(check|tell me|see) (if|whether)\b"
                       r"|\bcan you (check|tell)\b|อยู่ไหม|อยู่หรือเปล่า|หรือยัง", re.I)
_ORDER = re.compile(r"\d|\b(turn|switch|set|put|make|please|bitte)\b"
                    r"|\b(mach|schalt|stell|dreh|kühl|anzumach|einzuschalt|auszumach|auszuschalt)"
                    r"|ปรับ|ตั้ง|หน่อย|ด้วย|ขอ", re.I)
# Tools that change something in the house (refused in a turn that read the web).
# In such a turn every HA tool is refused except these reads (deny by default:
# a newly exposed domain is covered without an edit here).
HA_READS = ("homeassistant__GetLiveContext", "llm__GetDateTime", "script__tv_status")
WEB_TOOLS = ("web_search", "web_extract", "web_crawl", "browser_navigate")


def is_request(said: str) -> bool:
    """Does the turn's (normalized) text ask for a change?"""
    if _QUESTION.search(said) and not _ORDER.search(said):
        return False
    if _ES_REQUEST.search(said) and not _ES_NOT.search(said):
        return True
    return bool(_REQUEST_ANYWHERE.search(said) or _REQUEST_ALONE.search(said))


# The hermes agent names Home Assistant's MCP tools mcp__<server>__<tool>.
_MCP_PREFIX = re.compile(r"^mcp__home_assistant__")


def ha_tool(name: str) -> str:
    """HA's own tool name (intent__HassTurnOn) from the agent's."""
    return _MCP_PREFIX.sub("", name or "")


def check(tool: str, args: dict, said: Optional[str]) -> Optional[str]:
    """None = allowed; else the refusal the model gets as the result.
    `said`: the current turn's words (None = unknown: the word-based
    interlocks fail closed for aircon_set, open for the rest)."""
    name = ha_tool(tool)
    args = args if isinstance(args, dict) else {}
    if name in ("intent__HassTurnOn", "intent__HassTurnOff"):
        doms = args.get("domain") or []
        doms = [doms] if isinstance(doms, str) else list(doms)
        doms = [str(d).strip().lower() for d in doms]
        dev = str(args.get("name") or "")
        if "climate" in doms or (AIRCON_WORDS.search(dev) and "display" not in dev.lower()):
            return "error: for the aircon use the script aircon_set (hvac_mode cool to switch it on, off to switch it off)"
        if not dev and (not doms or "climate" in doms or "script" in doms):
            # an area/floor alone matches the aircon too, and HA's turn_on heats
            return ("error: name the device, or pass domain (light, switch, ...); "
                    "the aircon only via the script aircon_set")
        if said is not None and ((not dev and "switch" in doms) or "plug" in dev.lower()) \
                and not PLUG_WORDS.search(said):
            # all switches of an area include the TV's mains plug
            return ("error: not done. Name the device: \"TV Power Plug\" cuts the TV's power and is "
                    "switched only when Dave says plug. For the TV use the name \"TV\" (restart = off, then on).")
    if name in ("script__aircon_set", "climate__HassClimateSetTemperature") \
            and (said is None or not is_request(said)):
        return ("error: Dave did not ask to change the aircon in this turn. Do not call it; "
                "ask him whether you should (e.g. switch it on).")
    if name == "script__aircon_set":
        t = args.get("temperature")
        if t not in (None, "", "keep") and said is not None and not TEMP_WORDS.search(said):
            return ("error: Dave named no temperature in this turn. Call aircon_set again without "
                    "temperature (it keeps the current set point).")
        mode = args.get("hvac_mode")
        mode = mode.strip().lower() if isinstance(mode, str) else (None if mode is None else "?")
        words = said or ""
        if mode is not None and mode not in SAFE_MODES:
            asked = (HEAT_WORDS.search(words) and not _NEGATED.search(words)) if mode == "heat" \
                else bool(mode == "auto" and AUTO_WORDS.search(words))
            if not asked:
                return ("error: Dave did not ask for that mode. Use hvac_mode cool (or keep, dry, fan_only, off); "
                        "heat or auto only when he names it.")
    return None


# The tv_* scripts (modules/nixos/tv-remote) answer {"error": ...}; what the
# model should do about it, next to the error itself (the voice agent's old
# tv-remote skill; same hints as the brain had).
TV_HINTS = (
    ("TV not reachable", "The TV is probably off or still booting: if it is off, switch on \"TV\" with HassTurnOn "
                         "(unless you just did), then call this once more; if it fails again, tell Dave it is "
                         "still starting."),
    ("does not accept this key", "The TV still needs Dave's one-time approval at the TV: tell him, do not retry."),
    ("no such app", "Tell Dave in one short sentence that it is not installed; do not open another app."),
    ("say which app", "Pass the app's name in Latin letters, e.g. YouTube."),
)


def tool_hint(tool: str, result: str) -> Optional[str]:
    """The result with a one-line hint appended, or None (unchanged)."""
    if not ha_tool(tool).startswith("script__tv_") or not isinstance(result, str):
        return None
    hints = [h for k, h in TV_HINTS if k in result]
    return result + "\n(" + hints[0] + ")" if hints else None


_NOTE = re.compile(r"\n\s*\((?:Dave spoke|Current time)[^\n]*\)\s*$")


def said_of(user_message) -> str:
    """The transcript part of a user message the gateway built
    ('<words>\\n(Dave spoke X. Reply in X only. Current time: ...)')."""
    if isinstance(user_message, list):  # content parts
        user_message = " ".join(p.get("text", "") for p in user_message if isinstance(p, dict))
    t = str(user_message or "")
    while True:
        u = _NOTE.sub("", t)
        if u == t:
            return t.strip()
        t = u
