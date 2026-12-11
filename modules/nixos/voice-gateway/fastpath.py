"""Fast path of the voice gateway: the most common household commands
(aircon, TV, lights, a few reads) and the weather, answered without an
LLM round trip, in the speaker's language (English, German, Thai).

    text -> match() -> Intent | None      (pure: regexes, no I/O)
    Intent -> FastPath.run() -> reply     (HA's MCP server, the weather cache)

Rights: every action goes through Home Assistant's MCP server with the
token of the non-admin HA user voice-agent, the same tools and exposed
entities the voice agent has (./cm-pi.nix); reads of the few configured
entities use the same token. Nothing here can do what the agent can't.

A turn that matches nothing, or whose call fails before anything
happened, goes to the agent as before (FastPath.run returns None).
Deliberately small: a misheard or ambiguous command must fall through to
the agent rather than act. The aircon is never switched on as a side
effect of a temperature change (HA's set temperature keeps the mode).
"""

from __future__ import annotations

import asyncio
import json
import logging
import re
import time
import urllib.parse
from dataclasses import dataclass, field
from typing import Any, Awaitable, Callable, Optional

log = logging.getLogger("voice-gateway.fastpath")

# ---------------------------------------------------------------- language
_THAI = re.compile("[\u0e00-\u0e7f]")


_DE_WORDS = {"lauter", "leiser", "wetter", "fernseher", "klimaanlage", "klima", "stumm", "licht", "lampe",
             "öffne", "starte", "schalte", "mach", "regnen", "regnet", "morgen", "heute", "draußen", "pausiere", "weiter"}


def lang_of(text: str, guess: Callable[[str], str]) -> str:
    if _THAI.search(text):
        return "th"
    if guess(text) == "German":
        return "de"
    words = set(re.findall(r"[a-zäöüß]+", (text or "").lower()))
    return "de" if words & _DE_WORDS and not words & {"the", "is", "what", "turn", "set", "to"} else "en"


# ----------------------------------------------------------------- intents
@dataclass
class Intent:
    kind: str
    lang: str
    args: dict = field(default_factory=dict)


NUM_WORDS = {
    "zwanzig": 20, "einundzwanzig": 21, "zweiundzwanzig": 22, "dreiundzwanzig": 23,
    "vierundzwanzig": 24, "fünfundzwanzig": 25, "sechsundzwanzig": 26,
    "siebenundzwanzig": 27, "achtundzwanzig": 28, "neunundzwanzig": 29, "dreißig": 30,
    "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19, "twenty": 20,
    "twenty one": 21, "twenty two": 22, "twenty three": 23, "twenty four": 24,
    "twenty five": 25, "twenty six": 26, "twenty seven": 27, "twenty eight": 28,
    "twenty nine": 29, "thirty": 30,
}
_NUM = r"(\d{1,3}(?:[.,]\d)?|" + "|".join(sorted((re.escape(k) for k in NUM_WORDS), key=len, reverse=True)) + r")"


def _num(s: str) -> Optional[float]:
    s = s.strip().lower().replace("-", " ")
    if s in NUM_WORDS:
        return float(NUM_WORDS[s])
    try:
        return float(s.replace(",", "."))
    except ValueError:
        return None


_TH_UNITS = {"หนึ่ง": 1, "เอ็ด": 1, "สอง": 2, "สาม": 3, "สี่": 4, "ห้า": 5, "หก": 6, "เจ็ด": 7, "แปด": 8, "เก้า": 9}
_TH_U = "หนึ่ง|เอ็ด|สอง|สาม|สี่|ห้า|หก|เจ็ด|แปด|เก้า"
_TH_NUMBER = f"(?:(?:(ยี่|สอง|สาม|สี่|ห้า|หก|เจ็ด|แปด|เก้า)?สิบ)({_TH_U})?|({_TH_U}))"
# Only right after เป็น/ที่/แอร์/เสียง and before องศา, a space or the end:
# inside ordinary words (สามารถ, เก้าอี้) the number words stay.
_TH_NUM_CTX = re.compile(f"(เป็น|ที่|ไว้ที่|ไปที่|แอร์|เสียง)\\s*{_TH_NUMBER}(?=\\s*องศา|\\s|$)")


def th_numbers(t: str) -> str:
    """Thai number words up to 99 -> digits (Whisper writes ยี่สิบหก)."""
    def rep(m: re.Match) -> str:
        if m.group(4):
            return f"{m.group(1)} {_TH_UNITS[m.group(4)]}"
        tens = 2 if m.group(2) == "ยี่" else _TH_UNITS.get(m.group(2) or "", 1)
        return f"{m.group(1)} {tens * 10 + _TH_UNITS.get(m.group(3) or '', 0)}"
    return _TH_NUM_CTX.sub(rep, t)


def _clean(text: str) -> str:
    t = (text or "").lower().replace("’", "'")
    if _THAI.search(t):
        t = th_numbers(t)
    t = re.sub(r"\b(please|bitte|hey|ok|okay|nabu|jarvis|diggi)\b", " ", t)
    t = re.sub(r"(ครับ|ค่ะ|คะ|นะ|หน่อย|ด้วย|จ้ะ|จ้า)", "", t)
    t = re.sub(r"[!?.。,;:]+", " ", t)
    return " ".join(t.replace("°c", " degrees").replace("°", " degrees").split())


AC = r"(?:\b(?:air ?con(?:ditioner|ditioning)?|air ?can|ac|a c|klima|klimaanlage|klimagerät|air conditioning)\b)"
TH_AC = r"(?:แอร์|เครื่องปรับอากาศ)"
COMPARE = re.compile(r"\b(?:than|als|compare|vergleich\w*|versus|vs|and then|und dann|both|beide)\b|กว่า|เทียบ|และ.*(?:ปรับ|เปิด|ปิด)")
OTHER_ROOM = re.compile(r"bed ?room|schlafzimmer|ห้องนอน|guest|gäste")
TV = r"(?:tv|telly|television|fernseher|fernsehen|glotze)"
TH_TV = r"(?:ทีวี|โทรทัศน์)"

# "turn up/down the aircon/TV" means temperature or volume: not on/off.
_EN_ON = r"(?:turn|switch) on"
_EN_OFF = r"(?:turn|switch|shut) off"


def match(text: str, lang: str, apps: tuple[str, ...] = ()) -> Optional[Intent]:
    """apps: the TV's spoken app names (hyper.tvRemote.apps); only those
    open on the fast path."""
    t = _clean(re.sub(r"\([^)]*\)", " ", text or ""))  # a front's own glosses
    if not t or len(t) > 120:
        return None
    if COMPARE.search(t):
        return None  # comparisons and combinations need the agent
    if OTHER_ROOM.search(t):
        return None  # only the living room's devices are on the fast path

    # ---- aircon: set temperature (EN/DE/TH)
    m = (re.fullmatch(rf"(?:can you |could you )?(?:set|put|change|turn) (?:the )?(?:living room )?{AC}(?: in the living room)?(?: temperature)? (?:to|at) {_NUM}(?: degrees?(?: celsius)?)?", t)
         or re.fullmatch(rf"(?:living room )?{AC}(?: temperature)? (?:to )?{_NUM}(?: degrees?)?", t)
         or re.fullmatch(rf"(?:stell|stelle|setz|setze|mach|mache) (?:die |das )?(?:wohnzimmer ?)?{AC}(?: im wohnzimmer)? auf {_NUM}(?: grad)?(?: celsius)?(?: ein| ein)?", t)
         or re.fullmatch(rf"{AC}(?: im wohnzimmer)? auf {_NUM}(?: grad)?", t))
    if m:
        v = _num(m.group(1))
        return Intent("ac_temp", lang, {"temperature": v}) if v is not None else None
    m = re.fullmatch(rf"(?:ช่วย)?(?:ปรับ|ตั้ง|เปลี่ยน)(?:อุณหภูมิ)?{TH_AC}(?:ห้องนั่งเล่น)?\s*(?:เป็น|ที่|ไว้ที่|ให้เป็น|ไปที่)\s*(\d{{2}})\s*(?:องศา)?(?:ให้)?", t.replace(" ", "").replace("องศา", " องศา").replace("เป็น", "เป็น ").strip()) \
        or re.fullmatch(rf"(?:ช่วย)?(?:ปรับ|ตั้ง|เปลี่ยน)(?:อุณหภูมิ)?{TH_AC}(?:ห้องนั่งเล่น)?(?:เป็น|ที่|ไว้ที่|ให้เป็น|ไปที่)(\d{{2}})(?:องศา)?(?:ให้)?", t.replace(" ", ""))
    if m:
        return Intent("ac_temp", lang, {"temperature": float(m.group(1))})

    # ---- aircon: warmer / cooler by one degree
    m = (re.fullmatch(rf"(?:make|set|turn) (?:the )?(?:living room )?{AC} (?:one degree |a degree |a bit |a little )?(warmer|cooler|colder|higher|lower)", t)
         or re.fullmatch(rf"(?:mach|stell|stelle) (?:die )?{AC} (?:ein grad |ein bisschen |etwas )?(wärmer|kühler|kälter|höher|niedriger)", t)
         or re.fullmatch(rf"(?:ปรับ)?{TH_AC}(?:ให้)?(อุ่นขึ้น|เย็นขึ้น|เย็นลง)(?:หน่อย)?", t.replace(" ", "")))
    if m:
        up = m.group(1) in ("warmer", "higher", "wärmer", "höher", "อุ่นขึ้น")
        return Intent("ac_step", lang, {"delta": 1 if up else -1})

    # ---- on / off (aircon, TV, lights by name)
    for dev, en, th in (("ac", AC, TH_AC), ("tv", TV, TH_TV)):
        if (re.fullmatch(rf"{_EN_ON} (?:the )?(?:living room )?{en}(?: in the living room)?", t)
                or re.fullmatch(rf"(?:the )?{en} on", t)
                or re.fullmatch(rf"(?:schalte?|mach|mache) (?:die |den |das )?{en}(?: im wohnzimmer)? (?:an|ein)", t)
                or re.fullmatch(rf"{en} (?:an|ein)", t)
                or re.fullmatch(rf"เปิด{th}(?:ห้องนั่งเล่น)?(?:ให้)?", t.replace(" ", ""))):
            return Intent(f"{dev}_on", lang)
        if (re.fullmatch(rf"{_EN_OFF} (?:the )?(?:living room )?{en}(?: in the living room)?", t)
                or re.fullmatch(rf"(?:the )?{en} off", t)
                or re.fullmatch(rf"(?:schalte?|mach|mache) (?:die |den |das )?{en}(?: im wohnzimmer)? aus", t)
                or re.fullmatch(rf"{en} aus", t)
                or re.fullmatch(rf"ปิด{th}(?:ห้องนั่งเล่น)?(?:ให้)?", t.replace(" ", ""))):
            return Intent(f"{dev}_off", lang)

    # ---- lights / switches by name (HA resolves the name; unknown -> agent)
    m = (re.fullmatch(rf"{_EN_ON} (?:the )?(.{{2,40}}? light|.{{2,40}}? lamp|lights?|lamps?)", t)
         or re.fullmatch(rf"{_EN_OFF} (?:the )?(.{{2,40}}? light|.{{2,40}}? lamp|lights?|lamps?)", t))
    if m:
        on = t.startswith(("turn on", "switch on"))
        return Intent("light_on" if on else "light_off", lang, {"name": m.group(1)})
    m = re.fullmatch(r"(?:schalte?|mach|mache) (?:das |die |den )?(.{2,40}?(?:licht|lampe|leuchte)) (an|ein|aus)", t)
    if m:
        return Intent("light_off" if m.group(2) == "aus" else "light_on", lang, {"name": m.group(1)})

    # ---- TV: volume, mute, pause, apps, inputs
    m = (re.fullmatch(rf"(?:set )?(?:the )?{TV} volume (?:to )?{_NUM}(?: percent)?", t)
         or re.fullmatch(rf"set (?:the )?volume (?:of the {TV} |on the {TV} )?to {_NUM}(?: percent)?", t)
         or re.fullmatch(rf"(?:stell|stelle|mach|mache) (?:die )?(?:{TV} ?)?lautstärke (?:des fernsehers |vom fernseher )?auf {_NUM}(?: prozent)?", t)
         or re.fullmatch(rf"(?:{TV} ?)?lautstärke(?: des fernsehers)? auf {_NUM}(?: prozent)?", t))
    if m:
        v = _num(m.group(1))
        return Intent("tv_volume", lang, {"volume": v}) if v is not None and 0 <= v <= 100 else None
    m = re.fullmatch(rf"(?:ช่วย)?(?:ปรับ|ตั้ง)?เสียง{TH_TV}(?:เป็น|ที่)(\d{{1,3}})(?:ให้)?|(?:ช่วย)?(?:ปรับ|ตั้ง)เสียง(?:เป็น|ที่)(\d{{1,3}})(?:ให้)?", t.replace(" ", ""))
    if m and int(m.group(1) or m.group(2)) <= 100:
        return Intent("tv_volume", lang, {"volume": float(m.group(1) or m.group(2))})
    if re.fullmatch(rf"(?:turn (?:the )?(?:{TV} )?(?:volume )?up|(?:make (?:the )?{TV} )?louder|{TV} louder|(?:mach )?(?:den )?fernseher lauter)", t) or re.fullmatch(rf"(?:เพิ่มเสียง|เสียงดังขึ้น){TH_TV}?", t.replace(" ", "")):
        return Intent("tv_key", lang, {"key": "volume_up", "times": 3, "say": "louder"})
    if re.fullmatch(rf"(?:turn (?:the )?(?:{TV} )?(?:volume )?down|(?:make (?:the )?{TV} )?quieter|{TV} quieter|(?:mach )?(?:den )?fernseher leiser)", t) or re.fullmatch(rf"(?:ลดเสียง|เสียงเบาลง){TH_TV}?", t.replace(" ", "")):
        return Intent("tv_key", lang, {"key": "volume_down", "times": 3, "say": "quieter"})
    if re.fullmatch(rf"(?:mute|unmute) the {TV}|{TV} (?:stumm|ton aus)(?: schalten)?|(?:schalte? )?(?:den )?fernseher stumm|ปิดเสียง{TH_TV}", t):
        return Intent("tv_key", lang, {"key": "mute", "times": 1, "say": "mute"})
    if re.fullmatch(rf"(?:pause|resume) (?:the {TV}|the movie|the video|the show)|(?:play|unpause) the (?:{TV}|movie|video|show)|(?:pausiere|pausier|stoppe?) (?:den film|das video|den fernseher|die serie)|(?:film|video|serie) (?:pausieren|weiter(?:spielen)?)|(?:หยุด|เล่นต่อ)(?:หนัง|วิดีโอ|ทีวี)(?:ชั่วคราว)?", t):
        return Intent("tv_key", lang, {"key": "play_pause", "times": 1, "say": "play_pause"})
    m = (re.fullmatch(rf"(?:open|start|launch|put on) ([a-z][a-z0-9 +]{{1,24}}?)(?: on the {TV}| on {TV})?", t)
         or re.fullmatch(rf"(?:öffne|starte|mach) ([a-z][a-z0-9 +]{{1,24}}?)(?: auf dem fernseher)?(?: an| auf)?", t)
         or re.fullmatch(rf"(?:เปิด) ?([a-z][a-z0-9 +]{{1,24}})(?: ?(?:บน|ที่)?{TH_TV})?", t))
    if m:
        name = re.sub(r"^(?:the|die|das|den) ", "", m.group(1).strip())
        known = {a.lower(): a for a in apps}
        if name in known:
            return Intent("tv_app", lang, {"app": known[name]})
    m = (re.fullmatch(rf"(?:switch|change|set|put)(?: the {TV})? (?:input |source )?to hdmi ?([1-4]|one|two|three|four)", t)
         or re.fullmatch(rf"(?:schalte?|wechsle?|stell) (?:den fernseher |den eingang |die quelle )?auf hdmi ?([1-4]|eins|zwei|drei|vier)", t)
         or re.fullmatch(rf"hdmi ?([1-4])", t)
         or re.fullmatch(rf"(?:เปลี่ยน|สลับ)?(?:ไป)?(?:ช่อง|อินพุต)?\s*hdmi ?([1-4])", t))
    if m:
        n = {"one": 1, "two": 2, "three": 3, "four": 4, "eins": 1, "zwei": 2, "drei": 3, "vier": 4}.get(m.group(1)) or int(m.group(1))
        return Intent("tv_input", lang, {"input": f"hdmi{n}"})

    # ---- reads
    if re.fullmatch(rf"(?:what(?:'s| is)|how) (?:the )?(?:living room )?{AC}(?: in the living room)? (?:set to|at|doing|temperature)|what(?:'s| is) the {AC} (?:set to|temperature)|is the {AC} (?:on|off|running)|(?:auf )?was ist die {AC} (?:eingestellt|gestellt)|ist die {AC} an|läuft die {AC}|wie ist die {AC} eingestellt", t) \
            or re.search(rf"{TH_AC}.*(?:กี่องศา|เปิดอยู่ไหม|ตั้งไว้)", t):
        return Intent("read_ac", lang)
    if re.fullmatch(r"(?:what(?:'s| is) the |how (?:warm|hot|cold) is it )?(?:temperature )?(?:in(?:side)?(?: the)? living room|inside|in here|indoors)(?: temperature)?|what(?:'s| is) the (?:living room |indoor |inside |room )temperature|how (?:warm|hot|cold) is (?:it )?(?:in )?(?:the )?(?:living room|inside|in here)|wie (?:warm|kalt|heiß) ist es (?:im wohnzimmer|drinnen|hier drin(?:nen)?)|wie viel grad (?:hat es |sind es )?(?:im wohnzimmer|drinnen)|(?:wie ist die )?(?:temperatur|raumtemperatur) im wohnzimmer", t) \
            or re.search(r"(?:ห้องนั่งเล่น|ในบ้าน|ในห้อง).*(?:อุณหภูมิ|กี่องศา|ร้อนไหม)|อุณหภูมิ(?:ห้องนั่งเล่น|ในบ้าน|ในห้อง)", t):
        return Intent("read_indoor", lang)
    if re.fullmatch(rf"is the {TV} on|ist der fernseher an|läuft der fernseher", t) or re.search(rf"{TH_TV}เปิดอยู่(?:ไหม|หรือเปล่า)", t.replace(" ", "")):
        return Intent("read_tv", lang)

    # ---- weather
    w = weather_intent(t, lang)
    if w:
        return w
    return None


_DAY_EN = {"today": 0, "tonight": 0, "now": 0, "tomorrow": 1, "the day after tomorrow": 2}
_DAY_DE = {"heute": 0, "jetzt": 0, "gerade": 0, "morgen": 1, "übermorgen": 2}


def weather_intent(t: str, lang: str) -> Optional[Intent]:
    if lang == "th" or _THAI.search(t):
        if not re.search(r"อากาศ|ฝน|ร้อนไหม|หนาวไหม|พยากรณ์", t):
            return None
        if re.search(r"ห้อง|ในบ้าน|แอร์", t):
            return None
        if re.search(r"วันจันทร์|วันอังคาร|วันพุธ|วันพฤหัส|วันศุกร์|วันเสาร์|วันอาทิตย์|สุดสัปดาห์|อาทิตย์หน้า|สัปดาห์|เดือน|ตอนเย็น|ตอนเช้า|ตอนบ่าย|คืนนี้", t):
            return None
        if re.search(r"ไม่|ทำไม", t):
            return None
        day = 2 if "มะรืน" in t else 1 if "พรุ่งนี้" in t else 0
        m = re.search(r"(?:ที่|ใน)\s*([\u0e00-\u0e7fa-z ]{2,30}?)\s*(?:วันนี้|พรุ่งนี้|มะรืนนี้|อากาศ|ฝน|จะ|เป็นอย่างไร|เป็นยังไง|ยังไง|อย่างไร|ไหม|$)", t)
        place = m.group(1).strip() if m else None
        if place and place in ("บ้าน", "นี่", "นี้", "ที่นี่"):
            place = None
        return Intent("weather", lang, {"day": day, "place": place})
    words = r"weather|forecast|rain(?:ing)?|wetter|regnen|regnet|wettervorhersage|temperature outside|how (?:hot|warm|cold) is it outside|wie (?:warm|kalt|heiß) ist es draußen"
    if not re.search(rf"\b(?:{words})\b", t):
        return None
    if len(t.split()) > 10:
        return None
    # A day or time we have no answer for: the agent.
    if re.search(r"\b(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|weekend|week|month|noon|evening|afternoon|morning|tonight|"
                 r"montag|dienstag|mittwoch|donnerstag|freitag|samstag|sonntag|wochenende|woche|monat|mittag|abend|nachmittag|früh|vormittag|heute morgen|morgen früh|nacht)\b", t):
        return None
    if not re.fullmatch(r"(?:what(?:'s| is)|how(?:'s| is)|wie (?:ist|wird)|will it|is it going to|wird es|gibt es|regnet es|does it|any|what about|und|and|tell me|sag mir)\b.*", t) \
            and not re.fullmatch(rf"(?:the )?(?:{words})(?: \w+){{0,4}}", t):
        return None
    day = 0
    for k, v in {**_DAY_EN, **_DAY_DE}.items():
        if re.search(rf"\b{k}\b", t):
            day = max(day, v)
    m = re.search(r"\b(?:in) ([a-zäöüß][a-zäöüß .'-]{1,30}?)(?: (?:today|tomorrow|now|right now|heute|morgen|übermorgen|jetzt|gerade))?$", t)
    place = re.sub(r"^(?:the|der|die|dem) ", "", m.group(1).strip()) if m else None
    if place in ("here", "hier", "area", "gegend", "chiang mai", "nähe"):
        place = None
    if place and re.search(r"kitchen|house|home|room|garden|küche|haus|zimmer|garten|wohnzimmer|living", place):
        return None  # a room is no place to geocode
    return Intent("weather", lang, {"day": day, "place": place})


# ----------------------------------------------------------------- replies
T = {
    "ac_temp": {"en": "Aircon set to {v} degrees.", "de": "Klimaanlage auf {v} Grad gestellt.", "th": "ตั้งแอร์ไว้ที่ {v} องศาแล้วครับ"},
    "ac_temp_off": {"en": "Aircon set to {v} degrees; it is switched off right now.",
                    "de": "Klimaanlage auf {v} Grad gestellt; sie ist gerade aus.",
                    "th": "ตั้งแอร์ไว้ที่ {v} องศาแล้วครับ แต่ตอนนี้แอร์ปิดอยู่"},
    "ac_range": {"en": "The aircon goes from {lo} to {hi} degrees.", "de": "Die Klimaanlage geht von {lo} bis {hi} Grad.",
                 "th": "แอร์ตั้งได้ตั้งแต่ {lo} ถึง {hi} องศาครับ"},
    "ac_on": {"en": "Aircon is on.", "de": "Klimaanlage ist an.", "th": "เปิดแอร์แล้วครับ"},
    "ac_off": {"en": "Aircon is off.", "de": "Klimaanlage ist aus.", "th": "ปิดแอร์แล้วครับ"},
    "tv_on": {"en": "TV is on.", "de": "Fernseher ist an.", "th": "เปิดทีวีแล้วครับ"},
    "tv_off": {"en": "TV is off.", "de": "Fernseher ist aus.", "th": "ปิดทีวีแล้วครับ"},
    "tv_volume": {"en": "TV volume {v}.", "de": "Fernseher-Lautstärke {v}.", "th": "ตั้งเสียงทีวีเป็น {v} แล้วครับ"},
    "louder": {"en": "Louder.", "de": "Lauter.", "th": "เพิ่มเสียงแล้วครับ"},
    "quieter": {"en": "Quieter.", "de": "Leiser.", "th": "ลดเสียงแล้วครับ"},
    "mute": {"en": "Done.", "de": "Erledigt.", "th": "เรียบร้อยครับ"},
    "play_pause": {"en": "Done.", "de": "Erledigt.", "th": "เรียบร้อยครับ"},
    "tv_app": {"en": "Opening {v}.", "de": "Ich öffne {v}.", "th": "กำลังเปิด {v} ครับ"},
    "tv_input": {"en": "Switched to {v}.", "de": "Auf {v} umgeschaltet.", "th": "เปลี่ยนเป็น {v} แล้วครับ"},
    "light_on": {"en": "{v} is on.", "de": "{v} ist an.", "th": "เปิด {v} แล้วครับ"},
    "light_off": {"en": "{v} is off.", "de": "{v} ist aus.", "th": "ปิด {v} แล้วครับ"},
    "tv_error": {"en": "The TV didn't do it: {v}", "de": "Der Fernseher hat es nicht gemacht: {v}", "th": "ทีวีไม่ตอบสนองครับ: {v}"},
    "tv_unpaired": {"en": "The TV doesn't accept remote commands yet; it needs a one-time approval at the TV.",
                    "de": "Der Fernseher nimmt noch keine Befehle an; er braucht einmal eine Freigabe am Gerät.",
                    "th": "ทีวียังไม่รับคำสั่งครับ ต้องอนุญาตที่ตัวทีวีก่อนหนึ่งครั้ง"},
    "tv_unreachable": {"en": "The TV is not reachable; is it on?", "de": "Der Fernseher ist nicht erreichbar; ist er an?",
                       "th": "ติดต่อทีวีไม่ได้ครับ ทีวีเปิดอยู่ไหม"},
    "read_ac": {"en": "The aircon is {state}, set to {v} degrees.", "de": "Die Klimaanlage ist {state}, eingestellt auf {v} Grad.",
                "th": "แอร์{state} ตั้งไว้ที่ {v} องศาครับ"},
    "read_indoor": {"en": "It's {v} degrees in the living room, humidity {h} percent.",
                    "de": "Im Wohnzimmer sind es {v} Grad, Luftfeuchtigkeit {h} Prozent.",
                    "th": "ห้องนั่งเล่นตอนนี้ {v} องศา ความชื้น {h} เปอร์เซ็นต์ครับ"},
    "read_tv_on": {"en": "Yes, the TV is on.", "de": "Ja, der Fernseher ist an.", "th": "ทีวีเปิดอยู่ครับ"},
    "read_tv_off": {"en": "No, the TV is off.", "de": "Nein, der Fernseher ist aus.", "th": "ทีวีปิดอยู่ครับ"},
}
AC_STATE = {
    "off": {"en": "off", "de": "aus", "th": "ปิดอยู่"},
    "cool": {"en": "cooling", "de": "am Kühlen", "th": "เปิดโหมดเย็น"},
    "heat": {"en": "heating", "de": "am Heizen", "th": "เปิดโหมดร้อน"},
    "dry": {"en": "in dry mode", "de": "im Entfeuchtungsmodus", "th": "เปิดโหมดลดความชื้น"},
    "fan_only": {"en": "on fan only", "de": "nur im Lüftermodus", "th": "เปิดโหมดพัดลม"},
    "auto": {"en": "on auto", "de": "auf Automatik", "th": "เปิดโหมดอัตโนมัติ"},
}


def say(key: str, lang: str, **kw) -> str:
    return T[key].get(lang, T[key]["en"]).format(**kw)


def fmt_num(v: float, lang: str) -> str:
    if float(v).is_integer():
        return str(int(v))
    s = f"{v:.1f}"
    return s.replace(".", ",") if lang == "de" else s


# ---------------------------------------------------------------- weather
WMO = {
    0: ("clear", "klar", "ท้องฟ้าแจ่มใส"), 1: ("mostly clear", "überwiegend klar", "ท้องฟ้าโปร่งเป็นส่วนใหญ่"),
    2: ("partly cloudy", "teilweise bewölkt", "มีเมฆบางส่วน"), 3: ("overcast", "bedeckt", "เมฆมาก"),
    45: ("foggy", "neblig", "มีหมอก"), 48: ("foggy", "neblig", "มีหมอก"),
    51: ("light drizzle", "leichter Nieselregen", "ฝนปรอยเล็กน้อย"), 53: ("drizzle", "Nieselregen", "ฝนปรอย"),
    55: ("heavy drizzle", "starker Nieselregen", "ฝนปรอยหนัก"), 56: ("freezing drizzle", "gefrierender Nieselregen", "ฝนปรอยเยือกแข็ง"),
    57: ("freezing drizzle", "gefrierender Nieselregen", "ฝนปรอยเยือกแข็ง"),
    61: ("light rain", "leichter Regen", "ฝนตกเล็กน้อย"), 63: ("rain", "Regen", "ฝนตก"), 65: ("heavy rain", "starker Regen", "ฝนตกหนัก"),
    66: ("freezing rain", "gefrierender Regen", "ฝนเยือกแข็ง"), 67: ("freezing rain", "gefrierender Regen", "ฝนเยือกแข็ง"),
    71: ("light snow", "leichter Schneefall", "หิมะตกเล็กน้อย"), 73: ("snow", "Schneefall", "หิมะตก"), 75: ("heavy snow", "starker Schneefall", "หิมะตกหนัก"),
    77: ("snow grains", "Schneegriesel", "เกล็ดหิมะ"), 80: ("rain showers", "Regenschauer", "ฝนตกเป็นช่วงๆ"),
    81: ("rain showers", "Regenschauer", "ฝนตกเป็นช่วงๆ"), 82: ("violent rain showers", "heftige Regenschauer", "ฝนตกหนักเป็นช่วงๆ"),
    85: ("snow showers", "Schneeschauer", "หิมะตกเป็นช่วงๆ"), 86: ("snow showers", "Schneeschauer", "หิมะตกเป็นช่วงๆ"),
    95: ("thunderstorms", "Gewitter", "พายุฝนฟ้าคะนอง"), 96: ("thunderstorms with hail", "Gewitter mit Hagel", "พายุฝนฟ้าคะนองและลูกเห็บ"),
    99: ("thunderstorms with hail", "Gewitter mit Hagel", "พายุฝนฟ้าคะนองและลูกเห็บ"),
}


def wmo(code: Any, lang: str) -> str:
    e = WMO.get(int(code or 0), WMO[0])
    return e[{"en": 0, "de": 1, "th": 2}.get(lang, 0)]


FORECAST_Q = ("current=temperature_2m,relative_humidity_2m,apparent_temperature,weather_code,wind_speed_10m"
              "&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max"
              "&timezone=auto&forecast_days=3")


def weather_text(data: dict, day: int, lang: str, place: Optional[str]) -> str:
    c, d = data.get("current") or {}, data.get("daily") or {}
    r = lambda x: int(round(float(x)))  # noqa: E731
    try:
        hi, lo = r(d["temperature_2m_max"][day]), r(d["temperature_2m_min"][day])
        rain = d.get("precipitation_probability_max", [None] * 3)[day]
        code = d["weather_code"][day]
    except (KeyError, IndexError, TypeError):
        hi = lo = rain = code = None
    where = {"en": f" in {place}", "de": f" in {place}", "th": f"ที่{place}"}[lang] if place else ""
    if day == 0 and c:
        now = {"en": f"Now{where} {r(c['temperature_2m'])} degrees and {wmo(c.get('weather_code'), lang)}",
               "de": f"Gerade{where} {r(c['temperature_2m'])} Grad und {wmo(c.get('weather_code'), lang)}",
               "th": f"ตอนนี้{where} {r(c['temperature_2m'])} องศา {wmo(c.get('weather_code'), lang)}"}[lang]
        if hi is None:
            return now + ("." if lang != "th" else " ครับ")
        rest = {"en": f"; today {lo} to {hi}" + (f", {rain} percent chance of rain." if rain is not None else "."),
                "de": f"; heute {lo} bis {hi} Grad" + (f", Regenwahrscheinlichkeit {rain} Prozent." if rain is not None else "."),
                "th": f" วันนี้ {lo} ถึง {hi} องศา" + (f" โอกาสฝนตก {rain} เปอร์เซ็นต์ครับ" if rain is not None else " ครับ")}[lang]
        return now + rest
    if hi is None:
        return {"en": "I have no forecast for that day.", "de": "Für den Tag habe ich keine Vorhersage.",
                "th": "ไม่มีพยากรณ์สำหรับวันนั้นครับ"}[lang]
    dn = {"en": ["Today", "Tomorrow", "The day after tomorrow"], "de": ["Heute", "Morgen", "Übermorgen"],
          "th": ["วันนี้", "พรุ่งนี้", "มะรืนนี้"]}[lang][day]
    rn = {"en": f", {rain} percent chance of rain", "de": f", Regenwahrscheinlichkeit {rain} Prozent",
          "th": f" โอกาสฝนตก {rain} เปอร์เซ็นต์"}[lang] if rain is not None else ""
    return {"en": f"{dn}{where}: {wmo(code, lang)}, {lo} to {hi} degrees{rn}.",
            "de": f"{dn}{where}: {wmo(code, lang)}, {lo} bis {hi} Grad{rn}.",
            "th": f"{dn}{where} {wmo(code, lang)} {lo} ถึง {hi} องศา{rn}ครับ"}[lang]


class Weather:
    """Home's current conditions + 3-day forecast from Open-Meteo (no key),
    refreshed every `refresh` seconds in the background, so a home
    question is answered from memory. Other places: geocoded (cached) and
    fetched live with a tight timeout."""

    def __init__(self, get_json: Callable[[str, float], Awaitable[Any]], home: Optional[tuple[float, float]] = None,
                 refresh: float = 600, timeout: float = 2.5, clock: Callable[[], float] = time.time):
        self.get_json, self.home, self.refresh, self.timeout, self.clock = get_json, home, refresh, timeout, clock
        self.cache: Optional[dict] = None
        self.fetched = 0.0
        self.places: dict[str, Optional[tuple[float, float, str]]] = {}

    def url(self, lat: float, lon: float) -> str:
        return f"https://api.open-meteo.com/v1/forecast?latitude={lat:.3f}&longitude={lon:.3f}&{FORECAST_Q}"

    home_lookup: Optional[Callable[[], Awaitable[Optional[tuple[float, float]]]]] = None

    async def refresh_home(self) -> None:
        if self.home is None and self.home_lookup is not None:
            self.home = await self.home_lookup()
        if self.home:
            self.cache = await self.get_json(self.url(*self.home), 10)
            self.fetched = self.clock()

    async def loop(self) -> None:
        while True:
            try:
                await self.refresh_home()
            except Exception as e:
                log.warning("weather refresh failed: %s", e)
            await asyncio.sleep(self.refresh)

    async def geocode(self, place: str, lang: str) -> Optional[tuple[float, float, str]]:
        key = place.lower()
        if key not in self.places:
            q = urllib.parse.urlencode({"name": place, "count": 1, "language": "th" if lang == "th" else lang, "format": "json"})
            d = await self.get_json("https://geocoding-api.open-meteo.com/v1/search?" + q, self.timeout)
            res = (d or {}).get("results") or []
            if len(self.places) >= 256:  # misheard names must not grow it forever
                self.places.pop(next(iter(self.places)))
            self.places[key] = (res[0]["latitude"], res[0]["longitude"], res[0].get("name", place)) if res else None
        return self.places[key]

    async def answer(self, day: int, place: Optional[str], lang: str) -> Optional[str]:
        if place:
            g = await self.geocode(place, lang)
            if g is None:
                return None
            data = await self.get_json(self.url(g[0], g[1]), self.timeout)
            return weather_text(data, day, lang, g[2])
        if self.cache is None or self.clock() - self.fetched > 3 * self.refresh:
            await self.refresh_home()
        if not self.cache:
            return None  # no home forecast: the agent answers
        return weather_text(self.cache, day, lang, None)


# --------------------------------------------------------------- the runner
class FastPath:
    """cfg: {entities: {ac, indoorTemperature, indoorHumidity, tv}, acName,
    acArea, tvName}. mcp(tool, args) -> (is_error, text); state(entity)
    -> HA state dict."""

    def __init__(self, cfg: dict, mcp: Callable[[str, dict], Awaitable[tuple[bool, str]]],
                 state: Callable[[str], Awaitable[dict]], weather: Optional[Weather]):
        self.cfg, self.mcp, self.state, self.weather = cfg, mcp, state, weather
        self.ent = cfg.get("entities", {})
        self.session: Any = None  # the HTTP session and refresh task (gateway.make_fastpath)
        self.task: Optional[asyncio.Future] = None

    async def _act(self, tool: str, args: dict) -> Optional[str]:
        """None on success, else HA's error text. Raises on transport errors."""
        err, text = await self.mcp(tool, args)
        if err:
            return text or "error"
        try:
            d = json.loads(text)
        except (ValueError, TypeError):
            return None
        if isinstance(d, dict):
            if d.get("response_type") == "error" or (d.get("data") or {}).get("failed"):
                return str((d.get("speech") or {}).get("plain", {}).get("speech") or "failed")
            res = d.get("result")
            if isinstance(res, dict) and res.get("error"):
                return str(res["error"])
        return None

    def _tv_error(self, err: str, lang: str) -> str:
        if "does not accept" in err:
            return say("tv_unpaired", lang)
        if "not reachable" in err or "unreachable" in err:
            return say("tv_unreachable", lang)
        return say("tv_error", lang, v=err[:120])

    async def run(self, it: Intent) -> Optional[str]:
        try:
            return await self._run(it)
        except Exception as e:  # transport trouble: the agent takes over
            log.warning("fast path %s failed: %s", it.kind, e)
            return None

    async def _run(self, it: Intent) -> Optional[str]:
        L, a = it.lang, it.args
        ac = {"name": self.cfg.get("acName", "Aircon"), "area": self.cfg.get("acArea", "Living Room")}
        tv = {"name": self.cfg.get("tvName", "TV")}
        if it.kind in ("ac_temp", "ac_step"):
            st = await self.state(self.ent["ac"])
            at = st.get("attributes", {})
            lo, hi = at.get("min_temp", 16), at.get("max_temp", 30)
            v = a["temperature"] if it.kind == "ac_temp" else float(at.get("temperature") or 0) + a["delta"]
            if at.get("temperature") is None and it.kind == "ac_step":
                return None
            if not lo <= v <= hi:
                return say("ac_range", L, lo=fmt_num(lo, L), hi=fmt_num(hi, L))
            if await self._act("climate__HassClimateSetTemperature", {"temperature": v, **ac}):
                return None
            return say("ac_temp_off" if st.get("state") == "off" else "ac_temp", L, v=fmt_num(v, L))
        if it.kind in ("ac_on", "ac_off", "tv_on", "tv_off"):
            tool = "intent__HassTurnOn" if it.kind.endswith("_on") else "intent__HassTurnOff"
            if await self._act(tool, ac if it.kind.startswith("ac") else tv):
                return None
            return say(it.kind, L)
        if it.kind in ("light_on", "light_off"):
            name = re.sub(r"^(?:the|die|das|den) ", "", a["name"]).strip()
            tool = "intent__HassTurnOn" if it.kind == "light_on" else "intent__HassTurnOff"
            if await self._act(tool, {"name": name}):
                return None  # unknown name: the agent finds the right one
            return say(it.kind, L, v=name[:1].upper() + name[1:])
        if it.kind == "tv_volume":
            err = await self._act("script__tv_set_volume", {"volume": int(a["volume"])})
            return self._tv_error(err, L) if err else say("tv_volume", L, v=int(a["volume"]))
        if it.kind == "tv_key":
            err = await self._act("script__tv_press_key", {"key": a["key"], "times": a["times"]})
            return self._tv_error(err, L) if err else say(a["say"], L)
        if it.kind == "tv_app":
            err = await self._act("script__tv_open_app", {"app": a["app"]})
            if err and ("not installed" in err or "unknown app" in err.lower() or "installed" in err):
                return None  # the agent picks the obvious match or asks
            return self._tv_error(err, L) if err else say("tv_app", L, v=a["app"])
        if it.kind == "tv_input":
            err = await self._act("script__tv_switch_input", {"input": a["input"]})
            return self._tv_error(err, L) if err else say("tv_input", L, v=a["input"].upper().replace("HDMI", "HDMI "))
        if it.kind == "read_ac":
            st = await self.state(self.ent["ac"])
            s = st.get("state")
            if s in (None, "unavailable", "unknown"):
                return None
            return say("read_ac", L, state=AC_STATE.get(s, {}).get(L, s),
                       v=fmt_num(float(st.get("attributes", {}).get("temperature") or 0), L))
        if it.kind == "read_indoor":
            t = await self.state(self.ent["indoorTemperature"])
            h = await self.state(self.ent["indoorHumidity"]) if self.ent.get("indoorHumidity") else {}
            try:
                tv_ = round(float(t["state"]), 1)
                hv = round(float(h.get("state")))
            except (KeyError, TypeError, ValueError):
                return None
            return say("read_indoor", L, v=fmt_num(tv_, L), h=hv)
        if it.kind == "read_tv":
            st = await self.state(self.ent["tv"])
            if st.get("state") not in ("on", "off"):
                return None
            return say("read_tv_on" if st["state"] == "on" else "read_tv_off", L)
        if it.kind == "weather" and self.weather:
            return await self.weather.answer(a.get("day", 0), a.get("place"), L)
        return None
