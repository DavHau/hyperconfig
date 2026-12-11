"""Unit tests of the fast path (./fastpath.py) and its use by the gateway:
matcher per language, the HA calls it makes (mocked MCP/state), the
fallbacks to the agent, the weather cache, the MCP weather tool, /v1/ask.
Run: python -m pytest test_fastpath.py (the package's checkPhase does)."""

import asyncio
import json

import pytest
from aiohttp.test_utils import TestClient, TestServer

import fastpath as f
import gateway as g
from test_gateway import env  # noqa: F401 (fixture)

APPS = ("Netflix", "YouTube", "Prime Video")


def m(text):
    return f.match(text, f.lang_of(text, g.reply_language), APPS)


@pytest.mark.parametrize("text,kind,args,lang", [
    ("Set the living room aircon to 28 degrees.", "ac_temp", {"temperature": 28.0}, "en"),
    ("Set the air can to 26 degrees.", "ac_temp", {"temperature": 26.0}, "en"),
    ("Set the AC to twenty four", "ac_temp", {"temperature": 24.0}, "en"),
    ("Stell die Klimaanlage auf 26 Grad.", "ac_temp", {"temperature": 26.0}, "de"),
    ("ปรับแอร์เป็นยี่สิบหกองศา", "ac_temp", {"temperature": 26.0}, "th"),
    ("ปรับแอร์ห้องนั่งเล่นเป็น 28 องศา", "ac_temp", {"temperature": 28.0}, "th"),
    ("Make the aircon warmer", "ac_step", {"delta": 1}, "en"),
    ("mach die Klimaanlage kühler", "ac_step", {"delta": -1}, "de"),
    ("ปรับแอร์ให้เย็นขึ้น", "ac_step", {"delta": -1}, "th"),
    ("ตั้งแอร์ที่ 25", "ac_temp", {"temperature": 25.0}, "th"),
    ("pause the movie", "tv_key", {"key": "play_pause", "times": 1, "say": "play_pause"}, "en"),
    ("Turn on the TV", "tv_on", {}, "en"),
    ("Schalte den Fernseher aus", "tv_off", {}, "de"),
    ("ปิดทีวี", "tv_off", {}, "th"),
    ("Set the TV volume to 20.", "tv_volume", {"volume": 20.0}, "en"),
    ("Stell die Lautstärke vom Fernseher auf 20.", "tv_volume", {"volume": 20.0}, "de"),
    ("ปรับเสียงทีวีเป็นยี่สิบ", "tv_volume", {"volume": 20.0}, "th"),
    ("Mach den Fernseher lauter", "tv_key", {"key": "volume_up", "times": 3, "say": "louder"}, "de"),
    ("Open Netflix on the TV.", "tv_app", {"app": "Netflix"}, "en"),
    ("Öffne YouTube", "tv_app", {"app": "YouTube"}, "de"),
    ("Switch to HDMI 1", "tv_input", {"input": "hdmi1"}, "en"),
    ("Turn on the Apollo AIR-1 RGB light.", "light_on", {"name": "apollo air-1 rgb light"}, "en"),
    ("Mach das Licht aus", "light_off", {"name": "das licht"}, "de"),
    ("What's the temperature in the living room?", "read_indoor", {}, "en"),
    ("Wie warm ist es im Wohnzimmer?", "read_indoor", {}, "de"),
    ("ห้องนั่งเล่นตอนนี้อุณหภูมิเท่าไหร่", "read_indoor", {}, "th"),
    ("What is the air consent to?", None, None, "en"),
    ("What is the aircon set to?", "read_ac", {}, "en"),
    ("Ist der Fernseher an?", "read_tv", {}, "de"),
    ("What's the weather like today?", "weather", {"day": 0, "place": None}, "en"),
    ("Will it rain tomorrow?", "weather", {"day": 1, "place": None}, "en"),
    ("Wie ist das Wetter morgen in München?", "weather", {"day": 1, "place": "münchen"}, "de"),
    ("พรุ่งนี้ฝนจะตกไหม", "weather", {"day": 1, "place": None}, "th"),
    ("พรุ่งนี้ที่กรุงเทพอากาศเป็นยังไง", "weather", {"day": 1, "place": "กรุงเทพ"}, "th"),
])
def test_match(text, kind, args, lang):
    it = m(text)
    if kind is None:
        assert it is None
        return
    assert it is not None and it.kind == kind and it.lang == lang
    assert it.args == args


@pytest.mark.parametrize("text", [
    "Who is the prime minister of Thailand?", "Tell me a joke", "Turn off the bedroom aircon",
    "Open the door", "Open the garage", "Turn on the aircon and set it to 24",
    "Remind me to open netflix", "Set a timer for 5 minutes", "ข้างนอกร้อนกว่าในห้องนั่งเล่นไหม",
    "Is it warmer outside or in the living room right now?", "unlock", "what's on the list",
    "Set the aircon to 24 and turn off the TV",
    # review: substrings, negations, questions, up/down, odd days
    "Make the place warmer", "turn the backlight lower", "make it a cooler color", "is tomorrow a colder day",
    "the black cat is cooler", "wird der Klimawandel es wärmer machen",
    "อย่าปรับแอร์เป็น 20 องศา", "ทำไมแอร์ 25 องศายังร้อน", "ค่าไฟแอร์ 30 บาท", "สามารถเปิดเก้าอี้ได้ไหม",
    "turn down the aircon", "turn down the tv", "turn up the aircon",
    "Will it rain on Friday?", "will it rain at noon", "weather for the weekend", "Wie wird das Wetter heute morgen",
    "พรุ่งนี้ตอนเย็นฝนจะตกไหม", "weiter", "play", "pause", "lauter", "leiser", "mute",
    "อย่าปรับเสียงทีวีเป็น 50", "ทำไมเสียงทีวีเป็น 80 ดังจัง", "เสียงที่ 3 คืออะไร",
    "what is the weather in the kitchen",
    "I love the rain in Spain but not the cold winds of the north",
])
def test_no_match_goes_to_agent(text):
    assert m(text) is None


def test_thai_numbers():
    assert f.th_numbers("ปรับแอร์เป็นยี่สิบหกองศา") == "ปรับแอร์เป็น 26องศา"
    assert f.th_numbers("ตั้งแอร์ที่สิบแปด") == "ตั้งแอร์ที่ 18"
    assert f.th_numbers("เสียงสามสิบ") == "เสียง 30"
    assert f.th_numbers("สามารถ เก้าอี้") == "สามารถ เก้าอี้"  # not inside words


class FakeHA:
    def __init__(self):
        self.calls = []
        self.states = {
            "climate.ac": {"state": "off", "attributes": {"temperature": 27, "min_temp": 16, "max_temp": 30}},
            "sensor.t": {"state": "28.64"}, "sensor.h": {"state": "42.4"}, "switch.tv": {"state": "on"},
        }
        self.reply = {}

    async def mcp(self, tool, args):
        self.calls.append((tool, args))
        return self.reply.get(tool, (False, json.dumps({"response_type": "action_done", "data": {"failed": []}})))

    async def state(self, e):
        return self.states[e]


def fp(ha, weather=None):
    cfg = {"entities": {"ac": "climate.ac", "indoorTemperature": "sensor.t", "indoorHumidity": "sensor.h",
                        "tv": "switch.tv"}, "acName": "Aircon", "acArea": "Living Room", "tvName": "TV",
           "apps": list(APPS)}
    return f.FastPath(cfg, ha.mcp, ha.state, weather)


def test_ac_temp_never_switches_on():
    ha = FakeHA()
    r = asyncio.run(fp(ha).run(m("Set the aircon to 26 degrees")))
    assert ha.calls == [("climate__HassClimateSetTemperature", {"temperature": 26.0, "name": "Aircon", "area": "Living Room"})]
    assert r == "Aircon set to 26 degrees; it is switched off right now."
    ha.states["climate.ac"]["state"] = "cool"
    assert asyncio.run(fp(ha).run(m("ปรับแอร์เป็นยี่สิบหกองศา"))) == "ตั้งแอร์ไว้ที่ 26 องศาแล้วครับ"


def test_ac_out_of_range_is_not_sent():
    ha = FakeHA()
    r = asyncio.run(fp(ha).run(m("Stell die Klimaanlage auf 35 Grad")))
    assert ha.calls == [] and "16 bis 30" in r


def test_ac_step_uses_current_target():
    ha = FakeHA()
    asyncio.run(fp(ha).run(m("make the aircon cooler")))
    assert ha.calls[0][1]["temperature"] == 26


def test_errors_fall_back_or_explain():
    ha = FakeHA()
    ha.reply["intent__HassTurnOn"] = (True, "No entities matched")
    assert asyncio.run(fp(ha).run(m("turn on the kitchen light"))) is None  # agent takes over
    ha.reply["script__tv_set_volume"] = (False, json.dumps({"result": {"error": "TV does not accept this key yet"}}))
    assert "approval" in asyncio.run(fp(ha).run(m("set the tv volume to 10")))

    async def boom(*_):
        raise OSError("down")
    ha.mcp = boom
    assert asyncio.run(fp(ha).run(m("turn on the tv"))) is None


def test_reads():
    ha = FakeHA()
    assert asyncio.run(fp(ha).run(m("Wie warm ist es im Wohnzimmer?"))) == "Im Wohnzimmer sind es 28,6 Grad, Luftfeuchtigkeit 42 Prozent."
    assert asyncio.run(fp(ha).run(m("What is the aircon set to?"))) == "The aircon is off, set to 27 degrees."
    assert ha.calls == []


FORECAST = {"current": {"temperature_2m": 23.3, "weather_code": 0},
            "daily": {"weather_code": [0, 61, 3], "temperature_2m_max": [30.6, 29, 28],
                      "temperature_2m_min": [17.2, 18, 19], "precipitation_probability_max": [0, 60, 10]}}


def test_weather_cache_and_places():
    fetched = []

    async def get_json(url, timeout):
        fetched.append(url)
        if "geocoding" in url:
            return {"results": [{"latitude": 52.5, "longitude": 13.4, "name": "Berlin"}]} if "Berlin" in url else {}
        return FORECAST
    clock = [1000.0]
    w = f.Weather(get_json, (18.79, 98.96), refresh=600, clock=lambda: clock[0])
    asyncio.run(w.refresh_home())
    n = len(fetched)
    r = asyncio.run(w.answer(0, None, "en"))
    assert r == "Now 23 degrees and clear; today 17 to 31, 0 percent chance of rain."
    assert len(fetched) == n  # from the cache
    assert asyncio.run(w.answer(1, None, "de")) == "Morgen: leichter Regen, 18 bis 29 Grad, Regenwahrscheinlichkeit 60 Prozent."
    assert "พรุ่งนี้" in asyncio.run(w.answer(1, None, "th"))
    assert "in Berlin" in asyncio.run(w.answer(0, "Berlin", "en"))
    assert asyncio.run(w.answer(0, "Nowhere", "en")) is None


def test_weather_without_home_goes_to_agent():
    async def get_json(url, timeout):
        raise OSError("down")

    async def no_home():
        return None
    w = f.Weather(get_json, None)
    w.home_lookup = no_home
    assert asyncio.run(w.answer(0, None, "en")) is None


def test_gateway_uses_fast_path_and_falls_back(env):  # noqa: F811
    ha = FakeHA()
    env.gw.fast = fp(ha)
    env.gw.cfg["fastPath"] = {"apps": list(APPS)}

    async def t():
        assert await env.gw.handle("Set the TV volume to 20", "sat-device") == "TV volume 20."
        assert env.calls == []
        assert await env.gw.handle("Who is the chancellor?", "sat-device") == "voice says hi"
        assert env.calls == [("voice", "Who is the chancellor?")]
    asyncio.run(t())


def test_trusted_mode_bypasses_fast_path(env):  # noqa: F811
    ha = FakeHA()
    env.gw.fast = fp(ha)
    env.gw.enter_trusted("sat-device", "test")

    async def t():
        assert await env.gw.handle("Set the TV volume to 20", "sat-device") == "infra says hi"
        assert ha.calls == []
    asyncio.run(t())


def test_ask_app_untrusted_only(env):  # noqa: F811
    ha = FakeHA()
    env.gw.fast = fp(ha)
    env.gw.enter_trusted("sat-device", "test")  # the bridge never gets trusted mode

    async def t():
        c = TestClient(TestServer(g.ask_app(env.gw)))
        await c.start_server()
        r = await (await c.post("/v1/ask", json={"text": "What's the weather tomorrow?"})).json()
        assert "reply" in r
        r = await (await c.post("/v1/ask", json={"text": "unlock"})).json()
        assert r["reply"] == "voice says hi"  # no unlock from the bridge
        assert ("voice", "unlock") in env.calls and not any(a == "infra" for a, _ in env.calls)
        assert (await c.post("/v1/ask", json={"text": ""})).status == 400
        await c.close()
    asyncio.run(t())


def test_mcp_weather_tool(env):  # noqa: F811
    async def get_json(url, timeout):
        return FORECAST
    w = f.Weather(get_json, (1.0, 2.0))
    env.gw.fast = fp(FakeHA(), w)

    async def t():
        c = TestClient(TestServer(g.mcp_app(env.gw, lambda: {"voice": "tok-v"})))
        await c.start_server()
        h = {"Authorization": "Bearer tok-v"}
        r = await (await c.post("/mcp", json={"jsonrpc": "2.0", "id": 1, "method": "tools/list"}, headers=h)).json()
        assert [x["name"] for x in r["result"]["tools"]] == ["voice_trusted_mode_off", "weather"]
        r = await (await c.post("/mcp", json={"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {
            "name": "weather", "arguments": {"day": 1, "language": "de"}}}, headers=h)).json()
        assert r["result"]["content"][0]["text"].startswith("Morgen:")
        await c.close()
    asyncio.run(t())


def test_bridge_turns_get_their_own_session(env):  # noqa: F811
    env.gw.cfg["agents"] = {"voice": {"session": "voice"}}
    tok = g.SESSION_KEY.set("voice-sophon")
    try:
        sid = env.gw.session_id("voice")
    finally:
        g.SESSION_KEY.reset(tok)
    other = env.gw.session_id("voice")
    assert sid.startswith("voice-sophon-") and other.startswith("voice-") and not other.startswith("voice-sophon")
