--!nonstrict
-- Aircon service: the one link to Home Assistant (design ../DESIGN.md).
--
-- `<command> watch` streams the entity's state as JSON lines; every change
-- the user makes goes through `<command> call <service> <json>` (argv form,
-- no shell). Changes are optimistic: the view shows the wanted value at
-- once, the call goes out (temperature after a 700 ms debounce, so a scroll
-- burst is one call), and the value is confirmed when HA reports it. No
-- confirmation within 8 s, or a refused call: roll back to HA's state and
-- show an error for 5 s.
--
-- Safety: nothing here turns the AC on except an explicit "power on" or a
-- mode choice (panel only). Temperature steps are dropped while the AC is
-- off, unavailable or HA is unreachable.
--
-- Power on = set_hvac_mode(<last mode it ran in>): HA's generic
-- climate.turn_on would pick "heat" for this entity (first of heat_cool,
-- heat, cool it supports). The last mode is remembered in pluginDataDir.

local DEBOUNCE_MS = 700
local CONFIRM_MS = 8000
local ERROR_MS = 5000
local HINT_MS = 1500
local WATCHDOG_MS = 90000
local CALL_TIMEOUT_MS = 6000 -- the helper's own HTTP timeout is 4 s

local command: string = noctalia.getConfig("command") or "ha-climate"

local conn = "connecting" -- connecting | online | offline | auth | unconfigured
local base = nil -- last HA state object of the entity
local lastLine = noctalia.nowMs()
local pending = {} -- field -> { value, phase = "debounce"|"inflight", due, deadline, label }
local errorInfo = nil -- { text, untilMs }
local hintUntil = 0
local lastSeen = {} -- entry -> last request stamp handled
local restartAt: number? = nil -- when to restart the helper after it exited
local restartDelay = 2000
local stale = false -- no line from the helper for WATCHDOG_MS

local dataDir = noctalia.pluginDataDir()
local lastModePath = if dataDir then dataDir .. "/last-mode" else nil
local lastMode = "cool"
local knownMode = nil -- last reported state that wasn't unavailable/unknown (incl. "off")
if lastModePath then
  local raw = noctalia.readFile(lastModePath)
  if raw and raw ~= "" then
    lastMode = noctalia.string.trim(raw)
  end
end

local LABELS = {
  temperature = "change the temperature",
  hvac = "change the mode",
  fan = "change the fan speed",
  swing = "change the swing",
  preset = "change the preset",
}

local function attrs()
  return (base and base.attributes) or {}
end

local function confirmed(field: string, value): boolean
  if base == nil then
    return false
  end
  local a = attrs()
  if field == "hvac" then
    return base.state == value
  elseif field == "temperature" then
    return tonumber(a.temperature) == value
  elseif field == "fan" then
    return a.fan_mode == value
  elseif field == "swing" then
    return a.swing_mode == value
  elseif field == "preset" then
    return a.preset_mode == value
  end
  return false
end

local function effective(field: string)
  local p = pending[field]
  if p then
    return p.value
  end
  local a = attrs()
  if field == "hvac" then
    return base and base.state
  elseif field == "temperature" then
    return tonumber(a.temperature)
  elseif field == "fan" then
    return a.fan_mode
  elseif field == "swing" then
    return a.swing_mode
  elseif field == "preset" then
    return a.preset_mode
  end
  return nil
end

local function available(): boolean
  return conn == "online" and not stale and base ~= nil and base.state ~= "unavailable" and base.state ~= "unknown"
end

local function fmtTemp(t): string
  if type(t) ~= "number" then
    return "?"
  end
  if t == math.floor(t) then
    return string.format("%d °C", t)
  end
  return string.format("%.1f °C", t)
end

local function displayMode()
  return effective("hvac")
end

local function isOn(): boolean
  local m = displayMode()
  return m ~= nil and m ~= "off" and m ~= "unavailable" and m ~= "unknown"
end

local function fail(field: string, why: string?)
  pending[field] = nil
  local text = "Couldn't " .. (LABELS[field] or "change that") .. "."
  if field == "temperature" then
    local t = effective("temperature")
    if t then
      text = text .. " Reverted to " .. fmtTemp(t) .. "."
    end
  elseif field == "hvac" then
    local wanted = why
    text = if wanted == "off" then "Couldn't turn the aircon off."
      elseif wanted == "on" then "Couldn't turn the aircon on."
      else text
  end
  errorInfo = { text = text, untilMs = noctalia.nowMs() + ERROR_MS }
end

local publish -- defined below; send()'s callback needs it

local SERVICE = {
  temperature = { "set_temperature", "temperature" },
  hvac = { "set_hvac_mode", "hvac_mode" },
  fan = { "set_fan_mode", "fan_mode" },
  swing = { "set_swing_mode", "swing_mode" },
  preset = { "set_preset_mode", "preset_mode" },
}

local inflight = 0 -- calls started and not yet returned
local inflightSince = 0

-- Calls go out one at a time (each is its own process, so two in flight
-- could reach HA in either order: a setpoint could land after an "off").
-- A change that finds another call in flight waits as "queued" and is sent
-- by update() once that call returned. (Ordering is per process: a call
-- that timed out may still be running in HA and be overtaken; rare, and the
-- UI rolls back.)
local function send(field: string)
  local p = pending[field]
  if p == nil then
    return
  end
  if inflight > 0 then
    p.phase = "queued"
    p.deadline = p.deadline or noctalia.nowMs() + CONFIRM_MS
    return
  end
  if field == "temperature" then
    if not (available() and isOn()) then
      -- never write a setpoint to an off (or turning-off) unit: it may switch on
      pending[field] = nil
      return
    elseif pending.hvac ~= nil then
      -- guard only: both callers already hold a setpoint while hvac is pending
      p.phase = "queued"
      p.deadline = p.deadline or noctalia.nowMs() + CONFIRM_MS
      return
    end
  end
  p.phase = "inflight"
  p.deadline = noctalia.nowMs() + CONFIRM_MS
  local svc = SERVICE[field]
  local body = noctalia.json.encode({ [svc[2]] = p.value })
  local token = p
  inflight += 1
  inflightSince = noctalia.nowMs()
  local ok = noctalia.runAsync({ command, "call", svc[1], body }, function(result)
    inflight = math.max(0, inflight - 1)
    if pending[field] ~= token then
      return -- superseded by a newer change
    end
    if result.timedOut or result.exitCode ~= 0 then
      noctalia.log("ha-climate: " .. svc[1] .. " failed: " .. tostring(result.stderr))
      fail(field, token.kind)
      publish()
    end
  end, CALL_TIMEOUT_MS)
  if not ok then
    inflight = math.max(0, inflight - 1)
    fail(field, p.kind)
  end
end

local function want(field: string, value, kind: string?)
  if confirmed(field, value) and pending[field] == nil then
    return
  end
  errorInfo = nil
  local p = { value = value, kind = kind }
  if field == "temperature" then
    p.phase = "debounce"
    p.due = noctalia.nowMs() + DEBOUNCE_MS
    pending[field] = p
  else
    pending[field] = p
    send(field)
  end
end

local function handle(req)
  if type(req) ~= "table" then
    return
  end
  local action, value = req.action, req.value
  if action == "hint" then
    return
  end
  if not available() then
    return
  end
  local a = attrs()
  if action == "temp_step" then
    if not isOn() then
      hintUntil = noctalia.nowMs() + HINT_MS
      return
    end
    local t = effective("temperature")
    if type(t) ~= "number" or type(value) ~= "number" then
      return
    end
    local step = tonumber(a.target_temp_step) or 1
    local lo, hi = tonumber(a.min_temp) or 16, tonumber(a.max_temp) or 30
    local n = math.clamp(t + value * step, lo, hi)
    if n ~= t then
      want("temperature", n)
    end
  elseif action == "mode" then
    if type(value) == "string" and table.find(a.hvac_modes or {}, value) then
      want("hvac", value, value)
    end
  elseif action == "power" then
    local on = if value == "toggle" then not isOn() else value == "on"
    if on and not isOn() then
      local m = lastMode
      if not table.find(a.hvac_modes or {}, m) or m == "off" then
        m = "cool"
      end
      want("hvac", m, "on")
    elseif not on and isOn() then
      want("hvac", "off", "off")
    end
  elseif action == "fan" or action == "swing" or action == "preset" then
    if not isOn() then
      return
    end
    local list = a[action .. "_modes"] or {}
    if type(value) == "string" and table.find(list, value) then
      want(action, value)
    end
  end
end

local lastPublished = nil

publish = function()
  local a = attrs()
  local now = noctalia.nowMs()
  if errorInfo and now >= errorInfo.untilMs then
    errorInfo = nil
  end
  local anyPending = next(pending) ~= nil
  local view = {
    conn = if stale then "offline" else conn,
    available = available(),
    known = base ~= nil,
    name = a.friendly_name or "Aircon",
    mode = displayMode(),
    knownMode = knownMode,
    on = isOn(),
    target = effective("temperature"),
    room = tonumber(a.current_temperature),
    minTemp = tonumber(a.min_temp) or 16,
    maxTemp = tonumber(a.max_temp) or 30,
    step = tonumber(a.target_temp_step) or 1,
    fan = effective("fan"),
    swing = effective("swing"),
    preset = effective("preset"),
    hvacModes = a.hvac_modes or {},
    fanModes = a.fan_modes or {},
    swingModes = a.swing_modes or {},
    presetModes = a.preset_modes or {},
    pending = anyPending,
    pendingTemp = pending.temperature ~= nil,
    error = if errorInfo then errorInfo.text else nil,
    hint = now < hintUntil,
  }
  local enc = noctalia.json.encode(view)
  if enc ~= lastPublished then
    lastPublished = enc
    noctalia.state.set("view", view)
  end
end

-- Values kept from the last report that had them: an entity that goes
-- "unavailable" loses its attributes, the panel still shows what was set.
local KEEP = { "temperature", "fan_mode", "swing_mode", "preset_mode", "hvac_modes", "fan_modes", "swing_modes",
  "preset_modes", "min_temp", "max_temp", "target_temp_step", "friendly_name" }

local function onState(s)
  if (s.state == "unavailable" or s.state == "unknown") and base ~= nil then
    s.attributes = s.attributes or {}
    for _, k in ipairs(KEEP) do
      if s.attributes[k] == nil then
        s.attributes[k] = (base.attributes or {})[k]
      end
    end
  end
  base = s
  local m = s.state
  if m ~= "unavailable" and m ~= "unknown" then
    knownMode = m
  end
  if type(m) == "string" and m ~= "off" and m ~= "unavailable" and m ~= "unknown" and m ~= lastMode then
    lastMode = m
    if lastModePath then
      noctalia.writeFile(lastModePath, m)
    end
  end
  for field, p in pairs(pending) do
    if p.phase == "inflight" and confirmed(field, p.value) then
      pending[field] = nil
    end
  end
end

local function onLine(line: string)
  lastLine = noctalia.nowMs()
  stale = false
  local ok, msg = pcall(noctalia.json.decode, line)
  if not ok or type(msg) ~= "table" then
    return
  end
  if msg.type == "state" and type(msg.state) == "table" then
    conn = "online"
    onState(msg.state)
  elseif msg.type == "offline" then
    conn = "offline"
    pending = {}
  elseif msg.type == "auth_invalid" then
    conn = "auth"
    pending = {}
  elseif msg.type == "unconfigured" then
    conn = "unconfigured"
  elseif msg.type == "exited" then
    conn = "offline"
    pending = {}
    restartAt = noctalia.nowMs() + restartDelay
    restartDelay = math.min(restartDelay * 2, 60000)
  end
  if msg.type == "state" then
    restartDelay = 2000 -- backoff (2 s .. 60 s) resets only once HA answers
  end
  publish()
end

-- The helper reconnects to HA by itself; it is only restarted when it
-- exited (the trailing line; the host never calls back when a stream ends),
-- with backoff. Never a second stream while one runs: a stream can't be
-- stopped individually (only all, on reload).
-- Not covered: the `sh -c` wrapper itself killed (no "exited" line): the
-- bar then shows offline until `systemctl --user restart noctalia-shell`.
local function startWatch()
  lastLine = noctalia.nowMs()
  restartAt = nil
  local cmd = command .. " watch; echo '{\"type\":\"exited\"}'"
  if not noctalia.runStream(cmd, onLine) then
    conn = "offline"
    restartAt = noctalia.nowMs() + restartDelay
    restartDelay = math.min(restartDelay * 2, 60000)
  end
end

local function onRequest(entry: string)
  return function(req)
    if type(req) ~= "table" or req.stamp == nil or req.stamp == lastSeen[entry] then
      return
    end
    lastSeen[entry] = req.stamp
    handle(req)
    publish()
  end
end

-- `noctalia msg plugin hyperconfig/ha-climate:ha all <action> [value]`:
-- the same requests as the UI (temp_step <n>, mode <m>, power on|off|toggle,
-- fan|swing|preset <v>), e.g. for a compositor keybinding.
function onIpc(event, payload)
  local value: any = payload
  if event == "temp_step" then
    value = tonumber(payload)
  end
  handle({ action = event, value = value })
  publish()
end

noctalia.state.watch("req.widget", onRequest("widget"))
noctalia.state.watch("req.panel", onRequest("panel"))

function update()
  local now = noctalia.nowMs()
  if inflight > 0 and now - inflightSince > CALL_TIMEOUT_MS + 2000 then
    -- the host dropped the result (its event queue overflowed): unjam
    noctalia.log("ha-climate: call result lost, releasing the queue")
    inflight = 0
  end
  if inflight == 0 then
    -- hvac first: a queued setpoint is re-checked against the new mode
    for _, field in ipairs({ "hvac", "fan", "swing", "preset", "temperature" }) do
      local p = pending[field]
      if p and p.phase == "queued" and inflight == 0 and not (field == "temperature" and pending.hvac ~= nil) then
        send(field)
      end
    end
  end
  for field, p in pairs(pending) do
    if p.phase == "queued" and p.deadline and now >= p.deadline then
      fail(field, p.kind)
    elseif p.phase == "debounce" and now >= p.due then
      if confirmed(field, p.value) then
        pending[field] = nil
      elseif field == "temperature" and available() and isOn() and pending.hvac ~= nil then
        p.due = now + DEBOUNCE_MS -- a power/mode change is in flight: send after it
      elseif field == "temperature" and not (available() and isOn() and pending.hvac == nil) then
        -- went off (or away) during the debounce, or a power change is in
        -- flight: never send a setpoint to an off unit (may switch it on)
        pending[field] = nil
      else
        send(field)
      end
    elseif p.phase == "inflight" and now >= p.deadline then
      fail(field, p.kind)
    end
  end
  if restartAt ~= nil and now >= restartAt then
    startWatch()
  elseif conn == "online" and not stale and now - lastLine > WATCHDOG_MS then
    -- no state and no heartbeat for 90 s: show offline until the next line
    -- (the helper's own websocket ping/reconnect brings it back)
    stale = true
    pending = {}
  end
  publish()
end

function onResume()
  -- the websocket died with the suspend; the helper reconnects by itself,
  -- the watchdog covers a helper that died too.
  lastLine = noctalia.nowMs()
end

noctalia.setUpdateInterval(250)
publish()
startWatch()
