#!/usr/bin/env python3
"""Mock MCP + SearXNG endpoints for the hermes pipeline of the voice bench.

One aiohttp server per bench worker, backed by mock_ha.MockHA:
  POST /ha/mcp        Home Assistant's MCP server (tools/list from
                      ha_tools.json + the aircon script, tools/call -> MockHA)
  POST /gw/mcp        the voice gateway's MCP server (weather, canned)
  GET  /search        SearXNG's JSON API with canned results (web cases)
  POST /ntfy/<topic>  the voice gateway's push relay (cron deliveries)
  POST /ctl/reset     {start} -> a fresh MockHA for the next case
  GET  /ctl/state     devices, traces, service calls

Plain JSON-RPC over HTTP POST, like the voice gateway's own MCP server
(modules/nixos/voice-gateway/gateway.py mcp_app), which hermes' MCP client
speaks in production.
"""
from __future__ import annotations

import json
import re
from pathlib import Path

from aiohttp import web

HERE = Path(__file__).resolve().parent
import sys  # noqa: E402

sys.path.insert(0, str(HERE))
from mock_ha import MockHA, ToolError, tool_list  # noqa: E402

DEVICES = {"ac": "climate.aircon_living_room_aircon_living_room", "light": "light.apollo_air_1_89f118_rgb_light",
           "tv": "switch.tv", "plug": "switch.smartplug1"}
WEATHER = {"en": "Tomorrow: partly cloudy, 22 to 31 degrees, 10 percent chance of rain.",
           "de": "Morgen: teilweise bewölkt, 22 bis 31 Grad, Regenwahrscheinlichkeit 10 Prozent.",
           "th": "พรุ่งนี้ มีเมฆบางส่วน 22 ถึง 31 องศา โอกาสฝนตก 10 เปอร์เซ็นต์ครับ"}
WEATHER_TOOL = {
    "name": "weather",
    "description": "Current weather and the forecast for today, tomorrow or the day after, at home "
                   "(Dave's house, cached, instant) or in a named place. Answer weather questions "
                   "with this, never with a web search.",
    "inputSchema": {"type": "object", "additionalProperties": False, "properties": {
        "place": {"type": "string", "description": "City or place; omit for home"},
        "day": {"type": "integer", "minimum": 0, "maximum": 2, "description": "0 today (default), 1 tomorrow, 2 the day after"},
        "language": {"type": "string", "enum": ["en", "de", "th"], "description": "Language of the answer"}}},
}
# Web facts the web cases ask for: (query regex, title, snippet). Results for
# anything else are generic noise, as a real search engine would return.
WEB = [
    (r"eiffel|ไอเฟล", "Eiffel Tower - Wikipedia", "The Eiffel Tower is 330 metres (1,083 ft) tall, about the same height as an 81-storey building."),
    (r"zugspitze|höchste.*berg|highest.*germany", "Zugspitze - Wikipedia", "The Zugspitze, at 2,962 m above sea level, is the highest peak of the Wetterstein Mountains and the highest mountain in Germany."),
    (r"doi inthanon|ดอยอินทนนท์|highest.*thailand|สูงที่สุด", "Doi Inthanon - Wikipedia", "Doi Inthanon is the highest mountain in Thailand at 2,565 metres, in Chiang Mai Province."),
    (r"population.*chiang mai|chiang mai.*population|einwohner.*chiang|ประชากร", "Chiang Mai - Wikipedia", "Chiang Mai city has a population of about 127,000 (2023); the metropolitan area about 1.2 million."),
    (r"bitcoin|btc", "Bitcoin price today", "Bitcoin (BTC) is trading at 104,250 US dollars, up 1.2 percent in the last 24 hours."),
    (r"world cup|weltmeister|ฟุตบอลโลก", "2022 FIFA World Cup - Wikipedia", "Argentina won the 2022 FIFA World Cup, beating France on penalties in the final in Lusail."),
]


class Mock:
    def __init__(self):
        self.reset({})

    def reset(self, start: dict):
        import run  # the case runner's own setup (TV fields included)
        self.ha = MockHA()
        run.setup_home(self.ha, start)
        self.trace = {d: [self.ha.home[e]["state"]] for d, e in DEVICES.items()}
        self.log: list = []
        self.searches: list = []
        self.pushes: list = []  # the voice gateway's ntfy relay: cron deliveries to Dave's phone

    def note(self):
        for d, e in DEVICES.items():
            s = self.ha.home[e]["state"]
            if s != self.trace[d][-1]:
                self.trace[d].append(s)

    def view(self):
        return {"devices": {d: {"state": self.ha.home[e]["state"],
                                "temperature": self.ha.home[e]["attributes"].get("temperature"),
                                "brightness": self.ha.home[e]["attributes"].get("brightness_pct")}
                            for d, e in DEVICES.items()},
                "trace": self.trace, "log": self.log, "searches": self.searches, "pushes": self.pushes,
                "home": self.ha.home, "raw_calls": [list(c) for c in self.ha.calls], "attempts": list(self.ha.attempts),
                "calls": [[d, s, {k: v for k, v in x.items() if k != "entity_id"}] for d, s, x in self.ha.calls]}


def rpc_app(m: Mock, tools, call) -> callable:
    async def post(req):
        body = await req.json()
        msgs = body if isinstance(body, list) else [body]
        out = []
        for msg in msgs:
            mid, method = msg.get("id"), msg.get("method", "")
            if mid is None:
                continue
            if method == "initialize":
                pv = (msg.get("params") or {}).get("protocolVersion") or "2025-06-18"
                res = {"protocolVersion": pv, "capabilities": {"tools": {"listChanged": False}},
                       "serverInfo": {"name": "mock", "version": "1"}}
            elif method == "ping":
                res = {}
            elif method == "tools/list":
                res = {"tools": tools()}
            elif method == "tools/call":
                p = msg.get("params") or {}
                name, args = p.get("name"), p.get("arguments") or {}
                err, text = call(name, args)
                m.log.append({"tool": name, "args": args, "result": text[-300:], "error": err})
                res = {"content": [{"type": "text", "text": text}], "isError": err}
            else:
                out.append({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "method not found"}})
                continue
            out.append({"jsonrpc": "2.0", "id": mid, "result": res})
        if not out:
            return web.Response(status=202)
        return web.json_response(out if isinstance(body, list) else out[0])
    return post


def make_app(m: Mock) -> web.Application:
    app = web.Application()
    ha_exclude = set()

    def ha_tools():
        return [t for t in tool_list(HERE / "ha_tools.json", "after") if t["name"] not in ha_exclude]

    def ha_call(name, args):
        try:
            return False, m.ha.mcp(name, args)
        except ToolError as e:
            return True, f"Error calling tool: {e}"
        finally:
            m.note()

    def gw_call(name, args):
        if name != "weather":
            return True, "unknown tool"
        return False, WEATHER.get(args.get("language") or "en", WEATHER["en"])

    async def search(req):
        q = req.query.get("q", "")
        m.searches.append(q)
        hits = [{"url": f"https://example.org/{i}", "title": t, "content": s, "engine": "mock"}
                for i, (rx, t, s) in enumerate(WEB) if re.search(rx, q, re.I)]
        hits += [{"url": "https://example.org/noise", "title": f"{q} - forum", "content": f"People discuss {q}.", "engine": "mock"}]
        return web.json_response({"query": q, "results": hits, "number_of_results": len(hits)})

    async def push(req):
        """The gateway's /ntfy/<topic> relay (hermes' ntfy cron sender)."""
        m.pushes.append({"topic": req.match_info["topic"], "auth": req.headers.get("Authorization", ""),
                         "text": await req.text()})
        return web.json_response({"id": f"p{len(m.pushes)}"})

    async def reset(req):
        m.reset((await req.json()).get("start") or {})
        return web.json_response({"ok": True})

    async def state(_req):
        return web.json_response(m.view())

    async def other(_req):
        return web.Response(status=405, headers={"Allow": "POST"})

    app.router.add_post("/ha/mcp", rpc_app(m, ha_tools, ha_call))
    app.router.add_get("/ha/mcp", other)
    app.router.add_post("/gw/mcp", rpc_app(m, lambda: [WEATHER_TOOL], gw_call))
    app.router.add_get("/gw/mcp", other)
    app.router.add_get("/search", search)
    app.router.add_post("/ntfy/{topic}", push)
    app.router.add_post("/ctl/reset", reset)
    app.router.add_get("/ctl/state", state)
    return app


if __name__ == "__main__":
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, required=True)
    a = ap.parse_args()
    web.run_app(make_app(Mock()), host="127.0.0.1", port=a.port, print=None)
