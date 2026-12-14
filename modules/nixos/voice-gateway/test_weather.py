"""Unit tests of the weather cache (./weather.py) and how the gateway serves
the untrusted path: the voice brain (./brain.py) behind /v1/ask and the HA
route, its own session per speech front, the MCP weather tool. Run:
python -m pytest test_weather.py (the package's checkPhase does). The
brain's behaviour with a real model is tools/voice-bench's job.
"""

import asyncio
import json

from aiohttp.test_utils import TestClient, TestServer

import brain as br
import gateway as g
import weather as wx
from test_gateway import env  # noqa: F401 (fixture)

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
    w = wx.Weather(get_json, (18.79, 98.96), refresh=600, clock=lambda: clock[0])
    asyncio.run(w.refresh_home())
    n = len(fetched)
    assert asyncio.run(w.answer(0, None, "en")) == "Now 23 degrees and clear; today 17 to 31, 0 percent chance of rain."
    assert len(fetched) == n  # from the cache
    assert asyncio.run(w.answer(1, None, "de")) == "Morgen: leichter Regen, 18 bis 29 Grad, Regenwahrscheinlichkeit 60 Prozent."
    assert "พรุ่งนี้" in asyncio.run(w.answer(1, None, "th"))
    assert "in Berlin" in asyncio.run(w.answer(0, "Berlin", "en"))
    assert asyncio.run(w.answer(0, "Nowhere", "en")) is None


def test_weather_without_home():
    async def get_json(url, timeout):
        raise OSError("down")

    async def no_home():
        return None
    w = wx.Weather(get_json, None)
    w.home_lookup = no_home
    assert asyncio.run(w.answer(0, None, "en")) is None


def test_mcp_weather_tool(env):  # noqa: F811
    async def get_json(url, timeout):
        return FORECAST
    env.gw.weather = wx.Weather(get_json, (1.0, 2.0))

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


class FakeBrain:
    def __init__(self):
        self.turns = []

    async def turn(self, text, key="voice", lang=None, time_line=None):
        self.turns.append((text, key, lang))
        return f"brain: {text}"


def test_untrusted_turns_go_to_the_brain(env):  # noqa: F811
    env.gw.brain = FakeBrain()

    async def t():
        assert await env.gw.handle("Turn on the aircon", "sat-device") == "brain: Turn on the aircon"
        assert env.calls == []  # the hermes agent was not asked
        c = TestClient(TestServer(g.ask_app(env.gw)))
        await c.start_server()
        r = await (await c.post("/v1/ask", json={"text": "Mach die Klimaanlage an"})).json()
        assert r["reply"] == "brain: Mach die Klimaanlage an" and r["language"] == "German"
        await c.close()
    asyncio.run(t())
    # Sophon's turns have their own brain session, apart from the satellite's
    assert [k for _, k, _ in env.gw.brain.turns] == ["voice", "voice-sophon"]
    assert env.gw.brain.turns[1][2] == "German"


def test_trusted_mode_bypasses_the_brain(env):  # noqa: F811
    env.gw.brain = FakeBrain()
    env.gw.enter_trusted("sat-device", "test")

    async def t():
        assert await env.gw.handle("Turn on the aircon", "sat-device") == "infra says hi"
    asyncio.run(t())
    assert env.gw.brain.turns == []


def test_ask_app_never_unlocks(env):  # noqa: F811
    env.gw.brain = FakeBrain()
    env.gw.enter_trusted("sat-device", "test")  # the bridge never gets trusted mode

    async def t():
        c = TestClient(TestServer(g.ask_app(env.gw)))
        await c.start_server()
        r = await (await c.post("/v1/ask", json={"text": "unlock"})).json()
        assert r["reply"] == "brain: unlock"
        assert not any(a == "infra" for a, _ in env.calls)
        assert (await c.post("/v1/ask", json={"text": ""})).status == 400
        await c.close()
    asyncio.run(t())


def test_brain_ask_agent_reaches_the_hermes_agent(env):  # noqa: F811
    """The brain's ask_agent tool is the hermes voice agent (web, knowledge)."""
    steps = [{"role": "assistant", "content": None, "tool_calls": [{"id": "1", "type": "function", "function": {
        "name": "ask_agent", "arguments": json.dumps({"question": "Who won?"})}}]},
        {"role": "assistant", "content": "They did."}]

    async def llm(messages, tools):
        return steps.pop(0)

    async def no_tools():
        return []

    async def no_call(name, args):
        return True, "no"

    async def ask_agent(q):
        return await env.gw.agent_call("voice", q)
    env.gw.brain = br.Brain(llm=llm, ha_tools=no_tools, ha_call=no_call, ask_agent=ask_agent)
    assert asyncio.run(env.gw.handle("Who won the game?", "sat-device")) == "They did."
    assert env.calls == [("voice", "Who won?")]


def test_bridge_turns_get_their_own_session(env):  # noqa: F811
    env.gw.cfg["agents"] = {"voice": {"session": "voice"}}
    tok = g.SESSION_KEY.set("voice-sophon")
    try:
        sid = env.gw.session_id("voice")
    finally:
        g.SESSION_KEY.reset(tok)
    other = env.gw.session_id("voice")
    assert sid.startswith("voice-sophon-") and other.startswith("voice-") and not other.startswith("voice-sophon")
