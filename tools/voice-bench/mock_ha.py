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

# The living-room TV behind the tv_* scripts (modules/nixos/tv-remote:
# home-assistant.nix renders the scripts, tv_control.py answers them).
# Package -> spoken names, a subset of hyper.tvRemote.apps; "installed" are
# the TV's launcher apps (Disney+ is not installed: the error case).
TV_APPS = {
    "com.nuvio.tv": ["Nuvio"],
    "com.netflix.ninja": ["Netflix"],
    "com.google.android.youtube.tv": ["YouTube"],
    "org.smarttube.stable": ["SmartTube", "Smart Tube"],
    "com.amazon.amazonvideo.livingroom": ["Prime Video", "Amazon Prime", "Amazon", "Prime"],
    "com.plexapp.android": ["Plex"],
    "org.jellyfin.androidtv": ["Jellyfin"],
    "org.xbmc.kodi": ["Kodi"],
    "org.schabi.newpipe": ["NewPipe", "New Pipe"],
    "com.android.tv.settings": ["Settings", "Einstellungen"],
    "com.conreo.couchytv": ["Home screen", "Launcher", "Startbildschirm"],
    "com.tcl.tv": ["Live TV", "TV input", "Fernsehen"],
    "com.disney.disneyplus": ["Disney+", "Disney Plus"],
}
TV_INSTALLED = [p for p in TV_APPS if p != "com.disney.disneyplus"]
TV_HOME = "com.conreo.couchytv"
TV_INPUTS = ["hdmi1", "hdmi2", "hdmi3", "hdmi4", "tv", "av"]
TV_KEYS = ["up", "down", "left", "right", "ok", "back", "home", "menu", "settings", "info", "play_pause", "play",
           "pause", "stop", "next", "previous", "rewind", "fast_forward", "volume_up", "volume_down", "mute",
           "channel_up", "channel_down"]
TV_VOLUME_STEP = 2  # one volume_up press, in percent (stream 3 range 0..50)


def tv_attrs() -> dict:
    """The TV's state as tv_control.py sees it. boot = how many script calls
    right after switching it on still answer 'TV not reachable' (adb not up
    yet); paired = HA's adb key accepted (else every call is refused)."""
    return {"app": "Home screen", "input": None, "volume": 20, "muted": False, "playing": False,
            "title": None, "play_fails": False, "boot": 0, "boot_after_on": 0, "paired": True}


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
                      "aliases": ["Fernseher", "television", "ทีวี"], "attributes": tv_attrs()},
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
    attempts: list = field(default_factory=list)  # tv_* script names as called, valid or not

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
                was = e["state"]
                e["state"] = "on" if service == "turn_on" else "off" if service == "turn_off" else e["state"]
                if eid == "switch.tv" and was != "on" and e["state"] == "on":
                    # the TV boots (adb comes up after `boot_after_on` calls)
                    # and starts on its home screen
                    a.update(app="Home screen", input=None, playing=False, boot=a.get("boot_after_on", 0))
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
            return self.tv_script(tool[len("script__"):], args)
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

    # ------------------------------------------------- the TV's scripts
    TV_FIELDS = {"tv_open_app": ({"app"}, {"app"}), "tv_close_app": ({"app"}, set()),
                 "tv_switch_input": ({"input"}, {"input"}), "tv_press_key": ({"key", "times"}, {"key"}),
                 "tv_set_volume": ({"volume"}, {"volume"}), "tv_status": (set(), set()),
                 "tv_play": ({"title", "kind", "app", "season", "episode", "muted"}, set())}
    TV_PLAY_SELECT = {"kind": ["film", "series", "video"], "app": ["Nuvio", "SmartTube", "Jellyfin"]}

    def tv_script(self, script: str, args: dict) -> str:
        """script.tv_* (home-assistant.nix): HA validates the fields, the
        template cleans the text (app names: only [0-9A-Za-z .+-] survive),
        shell_command runs tv_control.py, the script returns its JSON. HA's
        MCP answers a script with a response as {"success", "result"}."""
        if script not in self.TV_FIELDS:
            raise ToolError(f"Unknown tool script__{script}")
        allowed, required = self.TV_FIELDS[script]
        self.attempts.append(script)  # every call, also the ones HA refuses (max_calls)
        if set(args) - allowed:
            raise ToolError(f"extra keys not allowed @ data['{sorted(set(args) - allowed)[0]}']")
        if required - set(a for a in args if args[a] not in (None, "")):
            raise ToolError(f"required key not provided @ data['{sorted(required)[0]}']")
        if script == "tv_switch_input" and args["input"] not in TV_INPUTS:
            raise ToolError(f"value must be one of {TV_INPUTS} for dictionary value @ data['input']")
        if script == "tv_press_key":
            if args["key"] not in TV_KEYS:
                raise ToolError(f"value must be one of {TV_KEYS} for dictionary value @ data['key']")
            if args.get("times") is not None and not 1 <= float(args["times"]) <= 20:
                raise ToolError("value must be at most 20 for dictionary value @ data['times']")
        if script == "tv_play":
            for k, options in self.TV_PLAY_SELECT.items():
                if args.get(k) is not None and args[k] not in options:
                    raise ToolError(f"value must be one of {options} for dictionary value @ data['{k}']")
            for k, top in (("season", 99), ("episode", 999)):
                if args.get(k) is not None and not 1 <= float(args[k]) <= top:
                    raise ToolError(f"value must be at most {top} for dictionary value @ data['{k}']")
        if script == "tv_set_volume" and not 0 <= float(args["volume"]) <= 100:
            raise ToolError("value must be at most 100 for dictionary value @ data['volume']")
        self.calls.append(("script", script, dict(args)))
        res = self.tv_control(script, args)
        return json.dumps({"success": True, "result": res}, ensure_ascii=False)

    def tv_control(self, script: str, args: dict) -> dict:
        """tv_control.py's answers, same strings."""
        e = self.home["switch.tv"]
        a = e["attributes"]
        if script == "tv_play" and e["state"] != "on" and not a.get("boot_after_on"):
            e["state"] = "on"  # standby: adb answers, tv_play wakes the screen
        if e["state"] != "on" or self.home["switch.smartplug1"]["state"] != "on":
            return {"error": "TV not reachable (OSError: [Errno 113] No route to host)"}
        if a.get("boot", 0) > 0:
            a["boot"] -= 1
            return {"error": "TV not reachable (TcpTimeoutException: Connecting to 192.168.8.204:5555 timed out)"}
        if not a.get("paired", True):
            return {"error": "TV does not accept this key yet (run tv-remote-pair with Dave at the TV)"}

        def norm(t):
            return "".join(ch for ch in str(t).lower() if ch.isascii() and ch.isalnum())

        def label(p):
            return TV_APPS[p][0]

        def resolve(name):
            name = "".join(ch for ch in str(name) if ch.isascii() and (ch.isalnum() or ch in " .+-")).strip()
            if not name:
                raise ToolError("say which app")
            key = norm(name)
            table = {norm(n): p for p, ns in TV_APPS.items() for n in ns}
            if key in table and table[key] in TV_INSTALLED:
                return table[key]
            hits = sorted({p for p in TV_INSTALLED if key and key in norm(p)}
                          | {p for n, p in table.items() if key and key in n and p in TV_INSTALLED})
            if len(hits) == 1:
                return hits[0]
            raise ToolError(("ambiguous: " + ", ".join(label(p) for p in hits)) if hits else
                            "no such app on the TV; installed: " + ", ".join(sorted(label(p) for p in TV_INSTALLED)))

        pkg_of = {label(p): p for p in TV_APPS}
        try:
            if script == "tv_status":
                r = {"app": a["app"], "package": pkg_of.get(a["app"]), "volume": a["volume"],
                     "apps": sorted(label(p) for p in TV_INSTALLED)}
                if a["app"] == "Live TV":
                    r["input"] = a["input"]
                return r
            if script == "tv_open_app":
                p = resolve(args["app"])
                a.update(app=label(p), input=None, playing=p not in (TV_HOME, "com.android.tv.settings"))
                return {"opened": label(p), "package": p}
            if script == "tv_play":
                if args.get("episode") and not args.get("season"):
                    args = {**args, "season": 1}
                kind = args.get("kind") or ("series" if args.get("season") else "film")
                app = args.get("app") or ("SmartTube" if kind == "video" else "Nuvio")
                # tv_play.py's refusals
                if app == "Nuvio" and kind == "video":
                    raise ToolError("videos play in SmartTube, not Nuvio")
                if app == "Jellyfin" and not args.get("title"):
                    raise ToolError("Jellyfin needs a title")
                if args.get("season") and (app != "Nuvio" or not args.get("title")):
                    raise ToolError("say which series" if app == "Nuvio" else "season and episode work only in Nuvio")
                ok = app != "Jellyfin" and not a["play_fails"]
                title = args.get("title") or "The Third Man"
                a.update(app=app, input=None, playing=ok, title=title, muted=bool(args.get("muted")) or a["muted"])
                r = {"playing": ok, "title": title, "app": app}
                if app == "Nuvio":
                    r["year"] = 1982
                if args.get("season"):
                    r.update(season=int(args["season"]), episode=int(args.get("episode") or 1))
                if args.get("muted"):
                    r["muted"] = True
                if not ok:
                    r["tv_shows"] = "Jellyfin, but not its search results; it may need a sign-in with the remote" if app == "Jellyfin" \
                        else "Nuvio; 3 stream(s) did not start"
                return r
            if script == "tv_close_app":
                p = resolve(args["app"]) if args.get("app") else pkg_of.get(a["app"])
                if p and p not in ("com.tcl.tv", TV_HOME):
                    if a["app"] == label(p):
                        a.update(app="Home screen", playing=False)
                    return {"closed": label(p), "package": p}
                was = p
                a.update(app="Home screen", playing=False, input=None)
                return {"closed": None, "home": True, "was": was}
            if script == "tv_switch_input":
                a.update(app="Live TV", input=args["input"], playing=False)
                return {"input": args["input"]}
            if script == "tv_press_key":
                k, n = args["key"], int(float(args.get("times") or 1))
                for _ in range(n):
                    if k in ("volume_up", "volume_down"):
                        step = TV_VOLUME_STEP if k == "volume_up" else -TV_VOLUME_STEP
                        a.update(volume=max(0, min(100, a["volume"] + step)), muted=False)
                    elif k == "mute":
                        a["muted"] = not a["muted"]
                    elif k == "play_pause":
                        a["playing"] = not a["playing"]
                    elif k == "play":
                        a["playing"] = True
                    elif k in ("pause", "stop"):
                        a["playing"] = False
                    elif k == "home":
                        a.update(app="Home screen", playing=False, input=None)
                return {"key": k, "times": n}
            if script == "tv_set_volume":
                # tv_control.py sets round(v * top / 100) on stream 3 (0..50) and reads it back
                top = 100 // TV_VOLUME_STEP
                a.update(volume=round(round(int(float(args["volume"])) * top / 100) * 100 / top), muted=False)
                return {"volume": a["volume"]}
        except ToolError as err:  # tv_control's Refused: exit 0, JSON error
            return {"error": str(err)}
        return {"error": "unknown action"}

    def state(self, eid: str) -> dict:
        e = self.home[eid]
        return {"entity_id": eid, "state": e["state"], "attributes": dict(e["attributes"])}
