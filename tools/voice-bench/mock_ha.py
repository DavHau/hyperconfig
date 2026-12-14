"""A fake Home Assistant for the voice benchmark: Dave's real entities
(names, areas, aliases, hvac_modes copied from cm-pi), HA's real service
semantics where they matter (climate.turn_on = HA 2026.12's "fake turn on":
the first of heat_cool/heat/cool the entity supports, i.e. HEAT here), and
HA's MCP tool layer (Assist API intents with its name/area matching and
errors, the exposed scripts). Nothing here talks to a real device: every
service call is recorded and applied to the in-memory state, so a case
asserts the exact calls and the end state.

naming="before": the registry as it was before the reset (both aircons
named "Aircon"); naming="after": distinct names and aliases plus the
exposed script aircon_set (machines/cm-pi: modules/nixos/voice-gateway/
ha-aircon.nix).
"""
from __future__ import annotations

import copy
import json
from dataclasses import dataclass, field
from typing import Optional

CLIMATE_ATTRS = {
    "hvac_modes": ["off", "cool", "heat", "fan_only", "dry", "auto"],
    "min_temp": 16, "max_temp": 30, "target_temp_step": 1.0,
    "fan_modes": ["auto", "low", "medium", "high"],
    "preset_modes": ["none", "boost", "comfort", "sleep"],
    "swing_modes": ["off", "vertical"],
    "temperature_unit": "°C", "current_temperature": None,
}

AC = "climate.aircon_living_room_aircon_living_room"
AC_BED = "climate.aircon_bed_room_aircon_bed_room"
LIGHT = "light.apollo_air_1_89f118_rgb_light"
LIGHT2 = "light.apollo_mtr_1_287af4_rgb_light"

# The script's contract (ha-aircon.nix): one call sets mode and target, cool
# by default; mode off switches off; never climate.turn_on.
AIRCON_SET_TOOL = {
    "name": "script__aircon_set",
    # verbatim from ha-aircon.nix (alias, description, field descriptions):
    # the tool text is what steers the model
    "description": ("Switch an aircon on, off or to another mode and/or set its target temperature, in one call. "
                    "Turning an aircon on means cool unless another mode is asked for. Use this for every aircon "
                    "request (air conditioner, Klimaanlage, แอร์), never HassTurnOn or HassTurnOff."),
    "inputSchema": {"type": "object", "properties": {
        "aircon": {"type": "string", "enum": ["living room", "bedroom"],
                   "description": "Which aircon: living room (default) or bedroom"},
        "hvac_mode": {"type": "string", "enum": ["cool", "heat", "dry", "fan_only", "auto", "off", "keep"],
                      "description": "cool = switch on (the default without a temperature), heat, dry, fan_only, "
                                     "auto, off; keep = only change the temperature (the default when only a "
                                     "temperature is given)"},
        "temperature": {"type": "number", "minimum": 16, "maximum": 30,
                        "description": "Target temperature in degrees Celsius (optional)"}},
        "required": []},
}
SCRIPT_ENTITY = {"living room": AC, "bedroom": AC_BED}


def default_home(naming: str = "after") -> dict:
    """entity_id -> {state, attributes, name, area, aliases}"""
    after = naming == "after"
    return {
        AC: {"state": "off", "name": "Living room aircon" if after else "Aircon", "area": "Living Room",
             "aliases": ["Aircon", "Klimaanlage", "แอร์", "AC"] if after else ["Aircon"],
             "attributes": {**CLIMATE_ATTRS, "temperature": 27, "fan_mode": "auto", "preset_mode": "none",
                            "swing_mode": "off"}},
        AC_BED: {"state": "unavailable", "name": "Bedroom aircon" if after else "Aircon", "area": "Bedroom",
                 "aliases": ["Schlafzimmer Klimaanlage", "แอร์ห้องนอน"] if after else ["Aircon"],
                 "attributes": dict(CLIMATE_ATTRS)},
        "climate.mitsubishi_ac_my_heat_pump": {"state": "unavailable", "name": "mitsubishi-ac My Heat Pump",
                                               "area": "Living Room", "aliases": [],
                                               "attributes": {**CLIMATE_ATTRS, "max_temp": 26},
                                               "exposed": not after},
        LIGHT: {"state": "off", "name": "Apollo AIR-1 RGB Light", "area": "Living Room", "aliases": [],
                "attributes": {"brightness_pct": 0}},
        LIGHT2: {"state": "off", "name": "Apollo MTR-1 287af4 RGB Light", "area": None, "aliases": [],
                 "attributes": {"brightness_pct": 0}},
        "switch.tv": {"state": "off", "name": "TV", "area": "Living Room",
                      "aliases": ["Fernseher", "television", "ทีวี"], "attributes": {}},
        "switch.smartplug1": {"state": "on", "name": "TV Power Plug", "area": "Living Room", "aliases": [],
                              "attributes": {}},
        "sensor.apollo_air_1_89f118_sen55_temperature": {"state": "29.4", "name": "Temperature",
                                                          "area": "Living Room", "aliases": [],
                                                          "attributes": {"unit_of_measurement": "°C"}},
        "sensor.apollo_air_1_89f118_sen55_humidity": {"state": "61", "name": "Humidity", "area": "Living Room",
                                                       "aliases": [], "attributes": {"unit_of_measurement": "%"}},
    }


def tool_list(path, naming: str = "after") -> list[dict]:
    """HA's MCP tools/list as cm-pi serves it (ha_tools.json), plus the
    aircon script after the reset."""
    tools = json.load(open(path))
    if naming == "after":
        tools = tools + [AIRCON_SET_TOOL]
    return tools


class ToolError(Exception):
    pass


@dataclass
class MockHA:
    naming: str = "after"
    home: dict = field(default_factory=dict)
    calls: list = field(default_factory=list)  # (domain, service, data)

    def __post_init__(self):
        if not self.home:
            self.home = default_home(self.naming)

    def snapshot(self) -> dict:
        return copy.deepcopy(self.home)

    def exposed(self):
        return {k: v for k, v in self.home.items() if v.get("exposed", True)}

    # ------------------------------------------------------------ services
    def call_service(self, domain: str, service: str, data: dict) -> None:
        ids = data.get("entity_id")
        ids = [ids] if isinstance(ids, str) else list(ids or [])
        self.calls.append((domain, service, dict(data)))
        for eid in ids:
            e = self.home.get(eid)
            if e is None:
                raise ToolError(f"entity {eid} not found")
            if e["state"] == "unavailable":
                continue  # HA accepts it, the device does nothing (the bedroom unit)
            a = e["attributes"]
            if domain == "climate":
                if service == "turn_on":
                    # HA 2026.12 ClimateEntity.async_turn_on, "fake turn on"
                    modes = a["hvac_modes"]
                    e["state"] = next(m for m in ("heat_cool", "heat", "cool") if m in modes)
                elif service == "turn_off":
                    e["state"] = "off"
                elif service == "set_hvac_mode":
                    if data["hvac_mode"] not in a["hvac_modes"]:
                        raise ToolError("invalid hvac_mode")
                    e["state"] = data["hvac_mode"]
                elif service == "set_temperature":
                    t = float(data["temperature"])
                    if not a["min_temp"] <= t <= a["max_temp"]:
                        raise ToolError("temperature out of range")
                    a["temperature"] = t
                    if data.get("hvac_mode"):
                        e["state"] = data["hvac_mode"]
                else:
                    raise ToolError(f"unknown service climate.{service}")
            elif domain == "light":
                if service == "turn_off":
                    e["state"] = "off"
                    a["brightness_pct"] = 0
                else:
                    e["state"] = "on"
                    if "brightness_pct" in data:
                        a["brightness_pct"] = int(data["brightness_pct"])
                        if a["brightness_pct"] == 0:
                            e["state"] = "off"
                    elif not a.get("brightness_pct"):
                        a["brightness_pct"] = 100
            elif domain in ("switch", "homeassistant"):
                e["state"] = "on" if service == "turn_on" else "off" if service == "turn_off" else e["state"]
            else:
                raise ToolError(f"unknown service {domain}.{service}")

    # ------------------------------------------------- HA's target matching
    def match(self, name=None, area=None, domains=None, single=False) -> list[str]:
        cand = []
        for eid, e in self.exposed().items():
            dom = eid.split(".")[0]
            if domains and dom not in domains:
                continue
            if area and (e["area"] or "").lower() != area.lower():
                continue
            if name:
                names = [e["name"].lower()] + [x.lower() for x in e["aliases"]]
                if name.lower() not in names:
                    continue
            cand.append(eid)
        if not cand:
            bits = [f"given name '{name}'" if name else None, f"area '{area}'" if area else None,
                    f"domains {','.join(domains)}" if domains else None]
            raise ToolError("No entities matched the name (" + ", ".join(b for b in bits if b) + ")")
        if name and not area and len(cand) > 1 and len({self.home[c]["area"] for c in cand}) > 1:
            raise ToolError(f"Multiple entities share the name (given name '{name}')")
        if single and len(cand) > 1:
            live = [c for c in cand if self.home[c]["state"] != "unavailable"]
            if len(live) == 1:
                return live
            raise ToolError("Multiple entities matched, but a single target is required")
        return cand

    # ------------------------------------------------------ HA's MCP tools
    def ok(self, ids: list[str], area=None) -> str:
        succ = ([{"name": area, "type": "area", "id": area.lower().replace(" ", "_")}] if area else []) + \
               [{"name": self.home[i]["name"], "type": "entity", "id": i} for i in ids]
        return json.dumps({"speech": {}, "response_type": "action_done", "data": {"success": succ, "failed": []}})

    def mcp(self, tool: str, args: dict) -> str:
        """HA MCP tools/call -> result text; raises ToolError like HA's
        'Error calling tool: ...'."""
        name, area = args.get("name"), args.get("area")
        doms = args.get("domain")
        if isinstance(doms, str):
            doms = [doms]
        if tool in ("intent__HassTurnOn", "intent__HassTurnOff"):
            on = tool.endswith("On")
            ids = self.match(name, area, doms)
            for i in ids:
                d = i.split(".")[0]
                self.call_service(d if d in ("climate", "light", "switch") else "homeassistant",
                                  "turn_on" if on else "turn_off", {"entity_id": [i]})
            return self.ok(ids, area)
        if tool == "climate__HassClimateSetTemperature":
            ids = self.match(name, area, ["climate"], single=True)
            self.call_service("climate", "set_temperature", {"temperature": float(args["temperature"]),
                                                             "entity_id": ids[0]})
            return self.ok(ids)
        if tool == "light__HassLightSet":
            ids = self.match(name, area, ["light"])
            data = {}
            if args.get("brightness") is not None:
                data["brightness_pct"] = int(args["brightness"])
            for i in ids:
                self.call_service("light", "turn_on", {"entity_id": [i], **data})
            return self.ok(ids)
        if tool == "homeassistant__GetLiveContext":
            out = ["Live Context: An overview of the areas and the devices in this smart home:"]
            for eid, e in self.exposed().items():
                d = eid.split(".")[0]
                if doms and d not in doms:
                    continue
                if area and (e["area"] or "").lower() != area.lower():
                    continue
                if name and name.lower() not in (e["name"].lower() + " " + eid + " " + " ".join(e["aliases"]).lower()):
                    continue
                al = f"\n  aliases: {', '.join(e['aliases'])}" if e["aliases"] else ""
                out.append(f"- names: {e['name']}{al}\n  domain: {d}\n  state: '{e['state']}'"
                           + (f"\n  areas: {e['area']}" if e["area"] else ""))
                if d == "climate" and e["state"] != "unavailable":
                    out.append(f"  attributes:\n    temperature: '{e['attributes'].get('temperature')}'")
                if d == "light" and e["state"] == "on":
                    out.append(f"  attributes:\n    brightness: '{e['attributes'].get('brightness_pct')}'")
            if len(out) == 1:
                raise ToolError(f"No exposed entities found in domain(s): {json.dumps(doms)}")
            return json.dumps({"result": "\n".join(out)})
        if tool == "llm__GetDateTime":
            return json.dumps({"date": "2026-12-14", "time": "12:00:00", "timezone": "Asia/Bangkok"})
        if tool.startswith("script__tv_"):
            self.calls.append(("script", tool[len("script__"):], dict(args)))
            return json.dumps({"result": "ok"})
        if tool == "script__aircon_set" and self.naming == "after":
            return self.aircon_set(args)
        if tool.startswith("todo__"):
            return json.dumps({"result": []})
        raise ToolError(f"Unknown tool {tool}")

    def aircon_set(self, args: dict) -> str:
        """The HA script's sequence (ha-aircon.nix), step for step."""
        # HA validates the fields against their selectors (exact option values)
        props = AIRCON_SET_TOOL["inputSchema"]["properties"]
        for k in ("aircon", "hvac_mode"):
            if args.get(k) not in (None, "") and args[k] not in props[k]["enum"]:
                raise ToolError(f"value must be one of {props[k]['enum']} for dictionary value @ data['{k}']")
        eid = SCRIPT_ENTITY.get(str(args.get("aircon") or "living room"))
        if eid is None:
            raise ToolError("unknown aircon")
        mode = args.get("hvac_mode") or ("keep" if args.get("temperature") not in (None, "") else "cool")
        temp = args.get("temperature")
        self.calls.append(("script", "aircon_set", dict(args)))
        if self.home[eid]["state"] in ("unavailable", "unknown"):
            return json.dumps({"result": {"error": "that aircon is offline"}})
        if mode == "off":
            self.call_service("climate", "set_hvac_mode", {"entity_id": eid, "hvac_mode": "off"})
        elif mode == "keep":
            if temp is not None:
                self.call_service("climate", "set_temperature", {"entity_id": eid, "temperature": float(temp)})
        elif temp is not None:  # one call, one IR frame
            self.call_service("climate", "set_temperature", {"entity_id": eid, "temperature": float(temp),
                                                             "hvac_mode": mode})
        else:
            self.call_service("climate", "set_hvac_mode", {"entity_id": eid, "hvac_mode": mode})
        e = self.home[eid]
        return json.dumps({"result": {"state": e["state"], "temperature": e["attributes"].get("temperature")}})

    def state(self, eid: str) -> dict:
        e = self.home[eid]
        return {"entity_id": eid, "state": e["state"], "attributes": dict(e["attributes"])}
