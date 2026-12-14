"""The weather cache of the voice gateway: home's current conditions and
3-day forecast from Open-Meteo (no key), refreshed in the background, so a
weather question costs no network round trip; other places are geocoded
(cached) and fetched live. Served to the voice brain (./brain.py) as its
tool `weather` and on the gateway's MCP server for the agents.

(The regex fast path that used to live here, fastpath.py, is gone: its
"aircon on" switched the aircon to HEAT and it duplicated what the brain
does with HA's tools; tools/voice-bench measures the brain instead.)
"""

from __future__ import annotations

import asyncio
import logging
import time
import urllib.parse
from typing import Any, Awaitable, Callable, Optional

log = logging.getLogger("voice-gateway.weather")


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

