"""Bridge between the noctalia aircon plugin and Home Assistant.

  ha-climate watch        stream the entity's state as JSON lines on stdout:
                            {"type":"state","state":{...HA state object...}}
                            {"type":"offline","error":"..."}   (HA unreachable)
                            {"type":"auth_invalid"}            (token rejected)
                          Reconnects forever with backoff (1 s .. 30 s); after
                          a rejected token it retries only once the token file
                          changed (or every 6 h), so a stale token never trips
                          HA's login ban.
  ha-climate call <service> [json]
                          POST /api/services/climate/<service> for the entity
                          (entity_id is always set here, never by the caller);
                          only the climate services and the one data key each
                          needs; no turn_on. Exit 0 =
                          accepted by HA, 1 = HA refused/failed, 2 = usage.

Config from the environment (set by the wrapper in ./default.nix):
  HA_CLIMATE_URL         e.g. http://cm-pi.d:8123
  HA_CLIMATE_ENTITY      climate.<...>
  HA_CLIMATE_TOKEN_FILE  long-lived token of the scoped HA user (clan var)
The token is read from the file here and sent only in the websocket auth
message / Authorization header: never in argv or on stdout.
"""

import asyncio
import json
import os
import sys
import urllib.error
import urllib.request

import websockets

HEARTBEAT_S = 25

# service -> the only data key it may carry (entity_id is always ours).
# No turn_on: HA's generic one would pick "heat" for this entity; power on
# is set_hvac_mode(<last mode>) in the plugin.
SERVICES = {
    "set_temperature": "temperature",
    "set_hvac_mode": "hvac_mode",
    "set_fan_mode": "fan_mode",
    "set_swing_mode": "swing_mode",
    "set_preset_mode": "preset_mode",
}


def cfg():
    url = os.environ["HA_CLIMATE_URL"].rstrip("/")
    entity = os.environ["HA_CLIMATE_ENTITY"]
    with open(os.environ["HA_CLIMATE_TOKEN_FILE"]) as f:
        token = f.read().strip()
    return url, entity, token


def emit(obj):
    try:
        sys.stdout.write(json.dumps(obj, separators=(",", ":")) + "\n")
        sys.stdout.flush()
    except BrokenPipeError:
        # the plugin's reader is gone (noctalia stopped or reloaded): exit
        # instead of lingering as an orphaned websocket client
        os._exit(0)


class AuthInvalid(Exception):
    pass


def token_stamp():
    try:
        st = os.stat(os.environ["HA_CLIMATE_TOKEN_FILE"])
        return (st.st_mtime_ns, st.st_size, st.st_ino)
    except (KeyError, OSError):
        return None


async def wait_for_new_token():
    """After HA rejected the token: every rejected login counts towards HA's
    IP ban, so retry only once the var changed (a deploy rotated it), or
    blindly every 6 h."""
    old = token_stamp()
    for _ in range(6 * 60):
        await asyncio.sleep(60)
        if token_stamp() != old:
            return


async def watch_once(url, entity, token, session):
    ws_url = url.replace("http", "ws", 1) + "/api/websocket"
    async with websockets.connect(
        ws_url, ping_interval=20, ping_timeout=20, open_timeout=10, max_size=8 * 2**20
    ) as ws:
        hello = json.loads(await ws.recv())
        if hello.get("type") != "auth_required":
            raise RuntimeError(f"unexpected greeting {hello.get('type')}")
        await ws.send(json.dumps({"type": "auth", "access_token": token}))
        res = json.loads(await ws.recv())
        if res.get("type") == "auth_invalid":
            raise AuthInvalid()
        if res.get("type") != "auth_ok":
            raise RuntimeError(f"unexpected auth reply {res.get('type')}")
        # Subscribe first, then read the current state: no change is lost
        # between the two. state_changed reaches a non-admin user only for
        # entities it may read.
        await ws.send(json.dumps({"id": 1, "type": "subscribe_events", "event_type": "state_changed"}))
        await ws.send(json.dumps({"id": 2, "type": "get_states"}))
        found = False
        async for raw in ws:
            msg = json.loads(raw)
            if msg.get("id") == 2 and msg.get("type") == "result":
                for s in msg.get("result") or []:
                    if s.get("entity_id") == entity:
                        found = True
                        emit({"type": "state", "state": s})
                session["ok"] = True
                if not found:
                    emit({"type": "state", "state": {"entity_id": entity, "state": "unavailable", "attributes": {}}})
            elif msg.get("type") == "event":
                data = (msg.get("event") or {}).get("data") or {}
                if data.get("entity_id") == entity:
                    new = data.get("new_state") or {"entity_id": entity, "state": "unavailable", "attributes": {}}
                    emit({"type": "state", "state": new})
            elif msg.get("type") == "result" and not msg.get("success", True):
                raise RuntimeError(f"HA refused request {msg.get('id')}: {(msg.get('error') or {}).get('code')}")


async def heartbeat():
    # Lets the plugin tell a dead watcher from a quiet entity; a plugin that
    # went away is noticed by the write failing (emit exits on EPIPE).
    while True:
        await asyncio.sleep(HEARTBEAT_S)
        emit({"type": "alive"})


async def watch():
    hb = asyncio.get_running_loop().create_task(heartbeat())  # noqa: F841 (kept referenced)
    delay = 1
    while True:
        try:
            url, entity, token = cfg()
        except (KeyError, OSError):
            token = ""
        if not token:
            emit({"type": "unconfigured"})
            await asyncio.sleep(60)
            continue
        session = {"ok": False}
        try:
            await watch_once(url, entity, token, session)
            emit({"type": "offline", "error": "connection closed"})
        except AuthInvalid:
            emit({"type": "auth_invalid"})
            await wait_for_new_token()
            continue
        except Exception as e:  # network, DNS, HA restarting
            emit({"type": "offline", "error": f"{type(e).__name__}: {e}"[:200]})
        if session["ok"]:
            delay = 1  # had a working session: reconnect quickly
        await asyncio.sleep(delay)
        delay = min(delay * 2, 30)


def call(service, data_json):
    if service not in SERVICES:
        print(f"unsupported service {service}", file=sys.stderr)
        return 2
    try:
        data = json.loads(data_json) if data_json else {}
    except ValueError:
        print("data is not JSON", file=sys.stderr)
        return 2
    if not isinstance(data, dict):
        print("data must be a JSON object", file=sys.stderr)
        return 2
    key = SERVICES[service]
    if key not in data:
        print(f"{service} needs {key}", file=sys.stderr)
        return 2
    url, entity, token = cfg()
    data = {key: data[key]}
    data["entity_id"] = entity
    req = urllib.request.Request(
        f"{url}/api/services/climate/{service}",
        data=json.dumps(data).encode(),
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=4) as r:  # < the plugin's 5 s runAsync limit
            r.read()
        return 0
    except urllib.error.HTTPError as e:
        body = e.read()[:300].decode(errors="replace")
        print(f"HTTP {e.code}: {body}", file=sys.stderr)
    except Exception as e:
        print(f"{type(e).__name__}: {e}", file=sys.stderr)
    return 1


def main(argv):
    if len(argv) >= 2 and argv[1] == "watch":
        try:
            asyncio.run(watch())
        except KeyboardInterrupt:
            pass
        return 0
    if len(argv) in (3, 4) and argv[1] == "call":
        return call(argv[2], argv[3] if len(argv) == 4 else "")
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
