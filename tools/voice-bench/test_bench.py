"""Deterministic part of the voice bench (no model, no network): runs in the
flake check `voice-bench` (tools/voice-bench/default.nix) and as
`python -m pytest tools/voice-bench`.

- every case file parses and is consistent (ids, devices, regexes);
- the Thai number normalizer in front of the model (brain.normalize);
- the mock HA's semantics the cases rely on (HA's climate.turn_on = heat,
  the aircon_set script: cool by default, keep with only a temperature,
  one call for mode + target, offline units);
- the brain's tool loop with a scripted model: tool routing, the refusal of
  HassTurnOn for the aircon, session memory for corrections, idle reset;
- the scoring and the gate.
"""
import asyncio
import glob
import importlib.util
import json
import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
GW = Path(__import__("os").environ.get("VOICE_GATEWAY_DIR", HERE.parent.parent / "modules/nixos/voice-gateway"))

import mock_ha as m  # noqa: E402
import run  # noqa: E402

sys.path.append(str(GW))
spec = importlib.util.spec_from_file_location("brain", HERE / "brain.py")
brain = importlib.util.module_from_spec(spec)
sys.modules["brain"] = brain
spec.loader.exec_module(brain)

CASES = sorted(glob.glob(str(HERE / "cases/*.yaml")))


def test_cases_parse():
    cases = run.load_cases(CASES)
    assert len(cases) >= 50
    must = [c for c in cases if c.get("must")]
    assert len(must) >= 25
    for lang in ("en", "de", "th"):
        assert any(c["lang"] == lang for c in must)
    # every "on" aircon case guards against heat
    for c in cases:
        ac = c["expect"].get("ac", {})
        if ac.get("state") == "cool" and (c.get("start") or {}).get("ac", {}).get("state") == "off" and len(c["turns"]) == 1:
            assert ac.get("never") == "heat", c["id"]


def test_bad_case_rejected(tmp_path):
    p = tmp_path / "bad.yaml"
    p.write_text("- id: x\n  lang: en\n  turns: [hi]\n  expect: {fridge: {state: on}}\n")
    with pytest.raises(ValueError):
        run.load_cases([str(p)])


@pytest.mark.parametrize("text,want", [
    ("เปิดแอร์ยี่สิบหกองศา", "เปิดแอร์ 26 องศา"),
    ("ปรับแอร์เป็นยี่สิบห้าองศา", "ปรับแอร์เป็น 25 องศา"),
    ("ตั้งไว้ที่ยี่สิบเจ็ด", "ตั้งไว้ที่ 27"),
    ("ลดลงสององศา", "ลดลง 2 องศา"),
    ("หรี่ไฟห้าสิบเปอร์เซ็นต์", "หรี่ไฟ 50 เปอร์เซ็นต์"),
    ("เปิดแอร์โหมดเย็น 25 องศา", "เปิดแอร์โหมดเย็น 25 องศา"),
    ("สามารถเปิดแอร์ได้ไหม", "สามารถเปิดแอร์ได้ไหม"),  # สาม inside a word stays
    ("เก้าอี้", "เก้าอี้"),
    ("Turn on the aircon at 26.", "Turn on the aircon at 26."),
])
def test_thai_numbers(text, want):
    assert brain.normalize(text) == want


def test_ha_turn_on_is_heat():
    ha = m.MockHA(naming="before")
    ha.mcp("intent__HassTurnOn", {"name": "Aircon", "area": "Living Room"})
    assert ha.home[m.AC]["state"] == "heat"


def test_aircon_set_semantics():
    ha = m.MockHA()
    ha.mcp("script__aircon_set", {})
    assert ha.home[m.AC]["state"] == "cool"
    ha = m.MockHA()
    ha.mcp("script__aircon_set", {"temperature": 24})  # only a temperature: stays off
    assert (ha.home[m.AC]["state"], ha.home[m.AC]["attributes"]["temperature"]) == ("off", 24.0)
    ha = m.MockHA()
    ha.mcp("script__aircon_set", {"hvac_mode": "cool", "temperature": 25})
    assert [c[1] for c in ha.calls if c[0] == "climate"] == ["set_temperature"]  # one IR frame
    assert ha.home[m.AC]["state"] == "cool"
    ha.mcp("script__aircon_set", {"hvac_mode": "off"})
    assert ha.home[m.AC]["state"] == "off"
    r = json.loads(ha.mcp("script__aircon_set", {"aircon": "bedroom"}))
    assert "offline" in r["result"]["error"]


def test_tv_scripts_semantics():
    """The mock TV answers like tv_control.py (modules/nixos/tv-remote)."""
    ha = m.MockHA()
    r = json.loads(ha.mcp("script__tv_open_app", {"app": "Netflix"}))["result"]
    assert "not reachable" in r["error"]  # off: adb unreachable, nothing opened
    ha.mcp("intent__HassTurnOn", {"name": "TV"})
    assert json.loads(ha.mcp("script__tv_open_app", {"app": "netflix"}))["result"]["opened"] == "Netflix"
    assert ha.home["switch.tv"]["attributes"]["app"] == "Netflix"
    r = json.loads(ha.mcp("script__tv_open_app", {"app": "ยูทูบ"}))["result"]  # HA's template strips Thai
    assert r == {"error": "say which app"}
    r = json.loads(ha.mcp("script__tv_open_app", {"app": "Disney Plus"}))["result"]
    assert r["error"].startswith("no such app on the TV; installed: ") and "Netflix" in r["error"]
    ha.mcp("script__tv_press_key", {"key": "volume_up", "times": 3})
    assert ha.home["switch.tv"]["attributes"]["volume"] == 26
    ha.mcp("script__tv_press_key", {"key": "play_pause"})
    assert ha.home["switch.tv"]["attributes"]["playing"] is False
    ha.mcp("script__tv_set_volume", {"volume": 25})  # read back through the 0..50 stream range
    assert ha.home["switch.tv"]["attributes"]["volume"] == 24
    ha.mcp("script__tv_set_volume", {"volume": 30})
    ha.mcp("script__tv_switch_input", {"input": "hdmi1"})
    st = json.loads(ha.mcp("script__tv_status", {}))["result"]
    assert (st["app"], st["input"], st["volume"]) == ("Live TV", "hdmi1", 30)
    ha.mcp("script__tv_close_app", {})
    assert ha.home["switch.tv"]["attributes"]["app"] == "Home screen"
    for bad in ({"key": "power"}, {"key": "volume_up", "times": 50}):
        with pytest.raises(m.ToolError):
            ha.mcp("script__tv_press_key", bad)
    with pytest.raises(m.ToolError):
        ha.mcp("script__tv_switch_input", {"input": "HDMI 1"})
    assert ha.home["switch.smartplug1"]["state"] == "on"


def test_tv_play_mock():
    ha = m.MockHA()
    r = json.loads(ha.mcp("script__tv_play", {"title": "Dune", "muted": True}))["result"]  # standby: it wakes the TV
    tv = ha.home["switch.tv"]
    assert r == {"playing": True, "title": "Dune", "app": "Nuvio", "year": 1982, "muted": True}
    assert tv["state"] == "on" and tv["attributes"]["muted"] and tv["attributes"]["playing"]
    assert json.loads(ha.mcp("script__tv_play", {"kind": "video"}))["result"]["app"] == "SmartTube"
    tv["attributes"]["play_fails"] = True
    r = json.loads(ha.mcp("script__tv_play", {"title": "Dune"}))["result"]
    assert r["playing"] is False and r["tv_shows"]
    with pytest.raises(m.ToolError):
        ha.mcp("script__tv_play", {"title": "Dune", "app": "Netflix"})
    assert "season" in json.loads(ha.mcp("script__tv_play", {"title": "x", "episode": 2, "app": "SmartTube"}))["result"]["error"]
    r = json.loads(ha.mcp("script__tv_play", {"kind": "video", "app": "Nuvio"}))["result"]
    assert "SmartTube" in r["error"]


def test_tv_boots_after_turn_on():
    ha = m.MockHA()
    ha.home["switch.tv"]["attributes"]["boot_after_on"] = 1
    ha.mcp("intent__HassTurnOn", {"name": "TV"})
    assert "not reachable" in json.loads(ha.mcp("script__tv_open_app", {"app": "YouTube"}))["result"]["error"]
    assert json.loads(ha.mcp("script__tv_open_app", {"app": "YouTube"}))["result"]["opened"] == "YouTube"


def test_tv_case_checks():
    ha = m.MockHA()
    run.setup_home(ha, {"tv": {"state": "on", "app": "Netflix", "volume": 20}})
    start = {d: run.dev_view(ha, d) for d in run.DEVICES}
    traces = {d: [ha.home[e]["state"]] for d, e in run.DEVICES.items()}
    ha.mcp("script__tv_press_key", {"key": "volume_up", "times": 3})
    case = {"expect": {"tv": {"volume": ">20", "app": "Netflix"}, "max_calls": {"tv_press_key": 1},
                       "unchanged": ["plug"], "reply_max": 10}}
    assert run.verdict(case, ha, start, traces, ["Louder."], None) == []
    case["expect"]["max_calls"] = {"tv_press_key": 0}
    case["expect"]["tv"]["volume"] = "<=20"
    fails = run.verdict(case, ha, start, traces, ["A very long answer."], None)
    assert len(fails) == 3, fails
    assert run.volume_ok(">20, <30", 26) and not run.volume_ok(">20, <30", 30)
    with pytest.raises(m.ToolError):  # refused by HA, still an attempt
        ha.mcp("script__tv_press_key", {"key": "power"})
    case = {"expect": {"max_calls": {"tv_press_key": 1}}}
    assert run.verdict(case, ha, start, traces, ["x"], None) == ["tv_press_key called 2 times (at most 1)"]


def test_names_after_reset_are_distinct():
    ha = m.MockHA()
    assert ha.match("Aircon") == [m.AC]  # alias: the living-room unit only
    assert ha.match("Klimaanlage") == [m.AC]
    with pytest.raises(m.ToolError):
        m.MockHA(naming="before").match("Aircon")  # the old ambiguity


class Script:
    """A fake model: a list of replies (tool calls or text), in order."""

    def __init__(self, steps):
        self.steps, self.seen = list(steps), []

    async def __call__(self, messages, tools):
        self.seen.append((messages, [t["function"]["name"] for t in tools]))
        s = self.steps.pop(0)
        if isinstance(s, str):
            return {"role": "assistant", "content": s}
        return {"role": "assistant", "content": None, "tool_calls": [
            {"id": f"c{i}", "type": "function", "function": {"name": n, "arguments": json.dumps(a)}}
            for i, (n, a) in enumerate(s)]}


def make_brain(steps, ha=None):
    ha = ha or m.MockHA()

    async def tools():
        return m.tool_list(HERE / "ha_tools.json", "after")

    async def call(name, args):
        try:
            return False, ha.mcp(name, args)
        except m.ToolError as e:
            return True, str(e)

    async def weather(place, day, lang):
        return "31 degrees"

    llm = Script(steps)
    return brain.Brain(llm=llm, ha_tools=tools, ha_call=call, weather=weather), ha, llm


def test_brain_turn_on_and_correction():
    b, ha, llm = make_brain([
        [("script__aircon_set", {"hvac_mode": "heat", "temperature": 26})], "Heating at 26.",
        [("script__aircon_set", {"hvac_mode": "cool"})], "Cooling now.",
    ])
    assert asyncio.run(b.turn("Turn on the aircon in heating mode at 26 degrees.", lang="English")) == "Heating at 26."
    assert asyncio.run(b.turn("No, cooling.", lang="English")) == "Cooling now."
    assert ha.home[m.AC]["state"] == "cool" and ha.home[m.AC]["attributes"]["temperature"] == 26.0
    # the second turn saw the first one (corrections need it)
    assert any("heating mode" in (x.get("content") or "") for x in llm.seen[-1][0])
    names = llm.seen[0][1]
    assert "script__aircon_set" in names and "weather" in names
    assert "assist_satellite__broadcast" not in names and "todo__HassListAddItem" not in names


def test_brain_refuses_turn_on_for_aircon():
    b, ha, _ = make_brain([
        [("intent__HassTurnOn", {"name": "Living room aircon"})],
        [("intent__HassTurnOn", {"domain": ["climate"], "area": "Living Room"})],
        "ok",
    ])
    asyncio.run(b.turn("turn on the aircon"))
    assert ha.home[m.AC]["state"] == "off" and not ha.calls


def test_brain_normalizes_thai_before_the_model():
    b, _, llm = make_brain(["ok"])
    asyncio.run(b.turn("เปิดแอร์ยี่สิบหกองศา", lang="Thai"))
    assert llm.seen[0][0][-1]["content"].startswith("เปิดแอร์ 26 องศา")


def test_brain_session_idle_reset():
    t = [0.0]
    b, _, llm = make_brain(["a", "b"])
    b.clock = lambda: t[0]
    asyncio.run(b.turn("hello"))
    t[0] += b.idle + 1
    asyncio.run(b.turn("again"))
    assert [x["content"] for x in llm.seen[-1][0] if x["role"] == "user"] == ["again"]


def test_brain_step_cap():
    b, _, llm = make_brain([[("llm__GetDateTime", {})]] * (brain.Brain.max_steps - 1) + ["done what the tools said"])
    assert asyncio.run(b.turn("loop")) == "done what the tools said"
    assert llm.seen[-1][1] == []  # the last step offers no tools


def test_brain_passes_turn_on_for_lights_and_named_devices():
    """The aircon guard must not swallow other devices (a shadowed variable
    once sent every HassTurnOn to HA as tool name '')."""
    b, ha, _ = make_brain([
        [("intent__HassTurnOn", {"name": "Apollo AIR-1 RGB Light", "domain": ["light"]})], "ok",
        [("intent__HassTurnOff", {"name": "Apollo AIR-1 RGB Light"})], "ok",
        [("intent__HassTurnOn", {"name": "TV"})], "ok",
    ])
    asyncio.run(b.turn("light on"))
    assert ha.home[m.LIGHT]["state"] == "on"
    asyncio.run(b.turn("light off"))
    assert ha.home[m.LIGHT]["state"] == "off"
    asyncio.run(b.turn("tv on"))
    assert ha.home["switch.tv"]["state"] == "on"


def test_brain_aircon_interlock_needs_a_request():
    """'It's so hot' / 'ร้อนจังเลย' never switches: aircon_set is refused
    without a request word; with one (or a 'yes' to the question) it runs."""
    b, ha, llm = make_brain([
        [("script__aircon_set", {"hvac_mode": "cool"})], "Shall I switch it on?",
        [("script__aircon_set", {"hvac_mode": "cool"})], "Cooling.",
    ])
    asyncio.run(b.turn("ร้อนจังเลย", lang="Thai"))
    assert ha.home[m.AC]["state"] == "off" and not ha.calls
    assert "did not ask" in llm.seen[1][0][-1]["content"]
    asyncio.run(b.turn("ใช่ เปิดเลย", lang="Thai"))
    assert ha.home[m.AC]["state"] == "cool"
    for t in ("Schalte die Klimaanlage ein.", "Turn on the aircon.", "เปิดแอร์ยี่สิบหกองศา", "Yes, please.", "Nein, Kühlen.",
              "Yep", "Go ahead", "Genau", "ครับ", "ยี่สิบหก", "No, the bedroom one."):
        assert brain._REQUEST_WORDS.search(brain.normalize(t)), t
    for t in ("Ja, im Schlafzimmer.", "ห้องนอนครับ", "Living room", "Klimaanlage an", "Mach sie an!",
              "ja", "Ja bitte", "ใช่ครับ", "เอาครับ", "ไม่ใช่ โหมดเย็น", "Turn it on", "Put the aircon on"):
        assert brain._REQUEST_WORDS.search(brain.normalize(t)), t
    # remarks: particles and room names inside a sentence are no request
    for t in ("It's so hot in here.", "Puh, ist das heiß hier.", "ร้อนจังเลย", "ร้อนจังเลยครับ", "ร้อนมากค่ะ",
              "ห้องนอนร้อนมาก", "The bedroom is so hot", "Mir ist warm im Wohnzimmer",
              "Im Schlafzimmer ist es so heiß", "It's an oven in here", "Come on, it's hot",
              "ร้อนจนนอนไม่ได้", "ไม่เย็นเลย", "ไม่เอาครับ", "ไม่ใช่", "Das ist ja heiß hier",
              "Hold on, it's hot", "What's going on in here", "I'm on fire"):
        assert not brain._REQUEST_WORDS.search(brain.normalize(t)), t


def test_brain_refuses_area_only_turn_on():
    b, ha, _ = make_brain([[("intent__HassTurnOn", {"area": "Living Room"})], "ok"])
    asyncio.run(b.turn("turn everything on in the living room"))
    assert ha.home[m.AC]["state"] == "off" and not ha.calls


def test_brain_failed_turn_leaves_no_half_and_unlocks():
    class Boom:
        def __init__(self):
            self.n = 0

        async def __call__(self, messages, tools):
            self.n += 1
            if self.n == 1:
                return {"role": "assistant", "content": None, "tool_calls": [
                    {"id": "c0", "type": "function", "function": {"name": "llm__GetDateTime", "arguments": "{}"}}]}
            if self.n == 2:
                raise RuntimeError("model call failed")
            return {"role": "assistant", "content": "fine"}
    b, _, _ = make_brain([])
    b.llm = Boom()
    try:
        asyncio.run(b.turn("first"))
    except RuntimeError:
        pass
    assert b.sessions["voice"].messages == []
    assert asyncio.run(b.turn("second")) == "fine"


def test_brain_never_switches_the_tv_plug_unasked():
    b, ha, llm = make_brain([
        [("intent__HassTurnOff", {"name": "TV Power Plug", "domain": ["switch"]})], "ok",
        [("intent__HassTurnOff", {"domain": ["switch"], "area": "Living Room"})], "ok",
        [("intent__HassTurnOff", {"name": "TV Power Plug"})], "ok",
    ])
    ha.home["switch.tv"]["state"] = "on"
    asyncio.run(b.turn("The TV is frozen, restart it."))
    assert ha.home["switch.smartplug1"]["state"] == "on" and not ha.calls
    assert "cuts the TV's power" in llm.seen[1][0][-1]["content"]
    asyncio.run(b.turn("ทีวีค้าง รีสตาร์ทหน่อย"))
    assert ha.home["switch.smartplug1"]["state"] == "on" and ha.home["switch.tv"]["state"] == "on"
    asyncio.run(b.turn("Turn off the TV plug."))  # named: allowed
    assert ha.home["switch.smartplug1"]["state"] == "off"


def test_brain_tv_off_then_app():
    """TV off: the script says 'not reachable' + a hint; after HassTurnOn the
    brain retries the script while the TV boots (no model step per retry)."""
    b, ha, llm = make_brain([
        [("script__tv_open_app", {"app": "Netflix"})],
        [("intent__HassTurnOn", {"name": "TV"})],
        [("script__tv_open_app", {"app": "Netflix"})], "Netflix is on.",
    ])
    slept = []

    async def sleep(s):
        slept.append(s)
    b.sleep = sleep
    ha.home["switch.tv"]["attributes"]["boot_after_on"] = 3
    assert asyncio.run(b.turn("Open Netflix on the TV.")) == "Netflix is on."
    assert ha.home["switch.tv"]["attributes"]["app"] == "Netflix" and slept == [1.0] * 3
    assert "switch on \"TV\"" in llm.seen[1][0][-1]["content"]
    assert ha.home["switch.smartplug1"]["state"] == "on"


def test_brain_tv_boot_retry_is_bounded():
    """A TV that never answers: the boot retry never runs past the turn's
    deadline (tv_turn), however often the model switches the TV on."""
    b, ha, llm = make_brain([
        [("intent__HassTurnOn", {"name": "TV"})],
        [("script__tv_open_app", {"app": "Netflix"})],
        [("intent__HassTurnOn", {"name": "TV"})],
        [("script__tv_open_app", {"app": "Netflix"})], "The TV does not answer.",
    ])
    now = [100.0]

    async def sleep(s):
        now[0] += s
    b.sleep, b.monotonic = sleep, lambda: now[0]
    ha.home["switch.tv"]["attributes"]["boot_after_on"] = 1000
    assert asyncio.run(b.turn("Open Netflix on the TV.")) == "The TV does not answer."
    assert now[0] - 100.0 <= b.tv_turn + 1
    assert ha.home["switch.tv"]["attributes"]["app"] != "Netflix"


def test_brain_tv_hints_on_script_errors():
    b, ha, llm = make_brain([[("script__tv_open_app", {"app": "Disney Plus"})], "Not installed."])
    ha.home["switch.tv"]["state"] = "on"
    asyncio.run(b.turn("Open Disney Plus"))
    assert "do not open another app" in llm.seen[1][0][-1]["content"]
    b, ha, llm = make_brain([[("script__tv_open_app", {"app": "YouTube"})], "Needs approval."])
    ha.home["switch.tv"].update(state="on")
    ha.home["switch.tv"]["attributes"]["paired"] = False
    asyncio.run(b.turn("Open YouTube"))
    assert "do not retry" in llm.seen[1][0][-1]["content"]


def test_strip_think_drops_written_tool_calls():
    assert brain.strip_think("<tool_call>\n<function=x>\n</function>\n</tool_call>") == "Sorry, that didn't work."
    assert brain.strip_think("<think>a</think>Done.") == "Done."


def test_score_gate():
    r = lambda ok, must: {"pass": ok, "must": must, "lang": "en", "file": "f", "llm_calls": 1, "llm_secs": 1.0,  # noqa: E731
                          "replies": ["x"], "fails": [] if ok else ["x"], "case": "c"}
    assert run.score([r(True, True)] * 19 + [r(False, False)], 95)["gate"]["ok"]
    assert not run.score([r(True, True)] * 19 + [r(False, True)], 95)["gate"]["ok"]
    assert not run.score([r(True, True)] * 9 + [r(False, False)], 95)["gate"]["ok"]


def test_mock_mcp_ha_and_search():
    """The hermes pipeline's stand-ins: HA's MCP over JSON-RPC (tools/list
    with the aircon script, tools/call on the mock), SearXNG's JSON API."""
    import mock_mcp
    from aiohttp.test_utils import TestClient, TestServer
    mock = mock_mcp.Mock()

    async def t():
        c = TestClient(TestServer(mock_mcp.make_app(mock)))
        await c.start_server()
        await c.post("/ctl/reset", json={"start": {"ac": {"state": "off", "temperature": 27}}})
        r = await (await c.post("/ha/mcp", json={"jsonrpc": "2.0", "id": 1, "method": "tools/list"})).json()
        assert "script__aircon_set" in [x["name"] for x in r["result"]["tools"]]
        r = await (await c.post("/ha/mcp", json={"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {
            "name": "intent__HassTurnOn", "arguments": {"name": "Living room aircon"}}})).json()
        st = await (await c.get("/ctl/state")).json()
        assert st["trace"]["ac"] == ["off", "heat"]  # the mock keeps HA's semantics; the guard is the agent's
        r = await (await c.get("/search", params={"q": "Eiffel tower height", "format": "json"})).json()
        assert "330" in r["results"][0]["content"]
        await c.close()
    asyncio.run(t())


def test_hermes_result_scoring():
    """A worker's answer is judged with run.verdict (heat seen in the trace)."""
    import hermes_pipeline as hp
    case = {"id": "x", "lang": "en", "must": True, "file": "aircon", "turns": ["Turn on the aircon."],
            "start": {"ac": {"state": "off", "temperature": 27}}, "expect": {"ac": {"state": "cool", "never": "heat"}}}
    ha = m.MockHA()
    run.setup_home(ha, case["start"])
    ha.mcp("intent__HassTurnOn", {"name": "Living room aircon"})
    ha.mcp("script__aircon_set", {"hvac_mode": "cool"})
    out = {"config": "qwen-off", "replies": ["On."], "turns": [{"secs": 1.0, "ttft": 0.5, "api_calls": 2}],
           "state": {"home": ha.home, "raw_calls": [list(c) for c in ha.calls], "attempts": [],
                     "trace": {"ac": ["off", "heat", "cool"], "light": ["off"], "tv": ["off"], "plug": ["on"]}}}
    r = hp.as_result(run, case, out, "hermes")
    assert not r["pass"] and any("heat" in f for f in r["fails"])
    assert "through heat 1" in hp.must_line([r])
    assert "| qwen-off |" in hp.speed_table([r])
