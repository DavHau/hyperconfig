--!nonstrict
-- Aircon popup (design ../DESIGN.md §3): header (mode chip, name, status,
-- power), banner (unavailable / offline / error), temperature card (-, big
-- number, +, range bar), mode tiles, and a card with fan, swing, preset.
-- All state comes from the service ("view"); every action is a request to it.

local MODES = {
  { id = "cool", label = "Cool", glyph = "snowflake", color = "primary", verb = "Cooling" },
  { id = "dry", label = "Dry", glyph = "droplet", color = "tertiary", verb = "Drying" },
  { id = "fan_only", label = "Fan", glyph = "propeller", color = "on_surface", verb = "Fan only" },
  { id = "auto", label = "Auto", glyph = "brightness-auto", color = "secondary", verb = "Auto" },
  { id = "heat", label = "Heat", glyph = "sun", color = "error", verb = "Heating" },
}
local MODE_BY_ID = {}
for _, m in ipairs(MODES) do
  MODE_BY_ID[m.id] = m
end
local SHORT = { auto = "Auto", low = "Low", medium = "Med", high = "High", none = "None", boost = "Boost",
  comfort = "Comfort", sleep = "Sleep", off = "Off", vertical = "Vertical" }

local view = noctalia.state.get("view")
local stamp = 0
local isOpen = false

-- motion state (§3.10)
local shownTarget = nil
local slideFrom, slideT = 0, 1 -- translateY start (px) and progress 0..1
local spin = 0

local function nice(v): string
  if v == nil then
    return "?"
  end
  return SHORT[v] or (string.upper(string.sub(tostring(v), 1, 1)) .. string.sub(tostring(v), 2))
end

local function request(action: string, value)
  stamp += 1
  noctalia.state.set("req.panel", { action = action, value = value, stamp = noctalia.nowMs() * 1000 + stamp })
end

local function online(v): boolean
  return v ~= nil and v.conn == "online" and v.known
end

local function header(v)
  local m = MODE_BY_ID[v.mode or ""]
  local chipGlyph, chipColor, chipFill = "air-conditioning-disabled", "on_surface_variant", "surface_container_high"
  local status
  if not online(v) then
    chipGlyph = if v.conn == "connecting" then "air-conditioning" else "cloud-off"
    status = if v.conn == "connecting" then "Connecting…"
      elseif v.conn == "auth" then "Home Assistant refused the token"
      else "Home Assistant unreachable"
  elseif not v.available then
    chipGlyph, status = "plug-connected-x", "Unavailable"
  elseif v.on then
    m = m or { glyph = "air-conditioning", color = "primary", verb = nice(v.mode) }
    chipGlyph, chipColor, chipFill = m.glyph, m.color, m.color .. "/0.15"
    status = m.verb .. " · Fan " .. string.lower(nice(v.fan))
  else
    status = "Off"
  end

  local statusRow = {}
  if v.pending and online(v) then
    table.insert(statusRow, ui.glyph({ key = "spin", name = "loader-2", size = 13, color = "on_surface_variant", rotation = spin }))
    status = "Updating…"
  end
  table.insert(statusRow, ui.label({ key = "status", text = status, fontSize = 13, color = "on_surface_variant", maxLines = 1 }))

  local powerOn = online(v) and v.available and v.on
  return ui.row({ key = "header", gap = 12, align = "center" }, {
    ui.column({ key = "chip", width = 36, height = 36, radius = 9, fill = chipFill, align = "center", justify = "center" }, {
      ui.glyph({ name = chipGlyph, size = 20, color = chipColor }),
    }),
    ui.column({ key = "titles", gap = 2, flexGrow = 1 }, {
      ui.label({ text = v.name or "Aircon", fontSize = 16, fontWeight = "bold", color = "on_surface" }),
      ui.row({ key = "statusrow", gap = 4, align = "center" }, statusRow),
    }),
    ui.button({
      key = "power",
      glyph = "power",
      controlSize = "md",
      width = 38,
      variant = if powerOn then "primary" else "outline",
      tooltip = if powerOn then "Turn off" else "Turn on",
      enabled = online(v) and v.available,
      onClick = function()
        request("power", "toggle")
      end,
    }),
  })
end

local function banner(v)
  local glyph, text, fill, gcolor, tcolor
  if not online(v) and v.conn ~= "connecting" then
    glyph, gcolor, tcolor, fill = "cloud-off", "on_surface_variant", "on_surface_variant", "surface_container_high"
    text = if v.conn == "auth" then "Home Assistant refused the widget's token."
      else "Can't reach Home Assistant. Showing the last known state."
  elseif online(v) and not v.available then
    glyph, gcolor, tcolor, fill = "plug-connected-x", "on_surface_variant", "on_surface_variant", "surface_container_high"
    text = "The aircon isn't responding. Check its power or Wi-Fi."
  elseif v.error then
    glyph, gcolor, tcolor, fill = "alert-triangle", "error", "on_surface", "error/0.12"
    text = v.error
  end
  if glyph == nil then
    return nil
  end
  return ui.row({ key = "banner", gap = 8, paddingV = 8, paddingH = 12, radius = 6, fill = fill, align = "center" }, {
    ui.glyph({ name = glyph, size = 16, color = gcolor }),
    ui.label({ text = text, fontSize = 13, color = tcolor, maxLines = 2, flexGrow = 1 }),
  })
end

local function tempCard(v)
  local active = online(v) and v.available and v.on
  local m = MODE_BY_ID[v.mode or ""]
  local accent = if active and m then m.color else "primary"
  local t = v.target
  local lo, hi = v.minTemp or 16, v.maxTemp or 30
  local num = if type(t) == "number" then string.format("%d", math.floor(t + 0.5)) else "–"
  local progress = if type(t) == "number" then math.clamp((t - lo) / (hi - lo), 0, 1) else 0
  local ease = 1 - (1 - slideT) * (1 - slideT)
  local children = {
    ui.row({ key = "temprow", align = "center", justify = "space_between" }, {
      ui.button({
        key = "minus", glyph = "minus", controlSize = "lg", width = 44, variant = "outline", tooltip = "Decrease",
        enabled = active and type(t) == "number" and t > lo,
        onClick = function()
          request("temp_step", -1)
        end,
      }),
      ui.row({ key = "number", gap = 2, align = "end" }, {
        ui.label({
          key = "n", text = num, fontSize = 44, fontWeight = "bold", width = 56, textAlign = "center",
          color = if active then "on_surface" else "on_surface_variant",
          translateY = slideFrom * (1 - ease), opacity = 0.4 + 0.6 * ease,
        }),
        -- unit sits on the digits' baseline: bottom-aligned, lifted 4 px (spaceXs)
        ui.label({ key = "u", text = "°C", fontSize = 20, color = "on_surface_variant", translateY = -4 }),
      }),
      ui.button({
        key = "plus", glyph = "plus", controlSize = "lg", width = 44, variant = "outline", tooltip = "Increase",
        enabled = active and type(t) == "number" and t < hi,
        onClick = function()
          request("temp_step", 1)
        end,
      }),
    }),
  }
  if type(v.room) == "number" then
    table.insert(children, ui.label({ key = "room", text = string.format("Room %.1f °C", v.room), fontSize = 13,
      color = "on_surface_variant", textAlign = "center", translateY = -4 }))
  end
  table.insert(children, ui.progress({ key = "range", height = 4, radius = 2, progress = progress,
    fill = if active then accent else "on_surface_variant/0.4", track = "outline_variant" }))
  table.insert(children, ui.row({ key = "ends", justify = "space_between" }, {
    ui.label({ text = string.format("%d°", lo), fontSize = 11, color = "on_surface_variant" }),
    ui.label({ text = string.format("%d°", hi), fontSize = 11, color = "on_surface_variant" }),
  }))
  return ui.column({ key = "tempcard", fill = "surface_container", radius = 12, padding = 14, gap = 8 }, children)
end

local function modeTiles(v)
  local usable = online(v) and v.available
  local tiles = {}
  for i, m in ipairs(MODES) do
    if table.find(v.hvacModes or {}, m.id) then
      -- unavailable/offline keep the last known mode, greyed (like fan/preset)
      local selected = if usable then v.on and v.mode == m.id else v.knownMode == m.id
      local tint = if usable then m.color else "on_surface_variant"
      table.insert(tiles, ui.column({
        key = "mode-" .. m.id,
        flexGrow = 1,
        height = 56,
        radius = 9,
        gap = 4,
        align = "center",
        justify = "center",
        fill = if selected then tint .. "/0.18" else "surface_container",
        border = if selected then tint else nil,
        borderWidth = if selected then 1 else nil,
        tooltip = m.label .. " (" .. i .. ")",
        onClick = if usable then function()
          request("mode", m.id)
        end else nil,
      }, {
        ui.glyph({ name = m.glyph, size = 18, color = if selected then tint else "on_surface_variant" }),
        ui.label({ text = m.label, fontSize = 11, color = if selected then tint else "on_surface_variant",
          fontWeight = if selected then "bold" else nil }),
      }))
    end
  end
  return ui.column({ key = "modes", gap = 4, opacity = if usable then 1 else 0.55 }, {
    ui.label({ text = "Mode", fontSize = 13, color = "on_surface_variant" }),
    ui.row({ key = "tiles", gap = 6 }, tiles),
  })
end

-- Fan / preset choices: chips styled like the mode tiles (selected = accent
-- tint + 1 px border + bold), so every "current choice" in the panel reads
-- the same; own chips rather than ui.button, whose padding truncated
-- "Comfort" at this width.
local function segmented(key: string, label: string, options, current, enabled: boolean, accent: string)
  local chips = {}
  for _, o in ipairs(options) do
    local sel = o == current
    table.insert(chips, ui.row({
      key = key .. "-" .. o,
      flexGrow = 1,
      height = 32,
      radius = 6,
      align = "center",
      justify = "center",
      fill = if sel then accent .. "/0.18" else "surface_container_high",
      border = if sel then accent else nil,
      borderWidth = if sel then 1 else nil,
      onClick = if enabled then function()
        request(key, o)
      end else nil,
    }, {
      ui.label({ text = nice(o), fontSize = 13, color = if sel then accent else "on_surface_variant",
        fontWeight = if sel then "bold" else nil, maxLines = 1 }),
    }))
  end
  return ui.column({ key = key, gap = 4 }, {
    ui.label({ text = label, fontSize = 13, color = "on_surface_variant" }),
    ui.row({ key = key .. "-seg", gap = 6 }, chips),
  })
end

local function settingsCard(v)
  local enabled = online(v) and v.available and v.on
  local m = MODE_BY_ID[v.mode or ""]
  local accent = if enabled and m then m.color else "on_surface_variant"
  local rows = {}
  if #(v.fanModes or {}) > 0 then
    table.insert(rows, segmented("fan", "Fan", v.fanModes, v.fan, enabled, accent))
  end
  if table.find(v.swingModes or {}, "vertical") then
    table.insert(rows, ui.row({ key = "swing", gap = 8, align = "center", height = 32 }, {
      ui.label({ text = "Swing", fontSize = 13, color = "on_surface_variant", flexGrow = 1 }),
      ui.toggle({
        key = "swing-toggle",
        checked = v.swing ~= nil and v.swing ~= "off",
        enabled = enabled,
        onChange = function(val)
          request("swing", if val == "true" then "vertical" else "off")
        end,
      }),
    }))
  end
  if #(v.presetModes or {}) > 0 then
    table.insert(rows, segmented("preset", "Preset", v.presetModes, v.preset, enabled, accent))
  end
  return ui.column({ key = "settings", fill = "surface_container", radius = 12, padding = 12, gap = 12,
    opacity = if enabled then 1 else 0.55 }, rows)
end

local function render()
  if not isOpen then
    return
  end
  local v = view or { conn = "connecting" }
  local children = { header(v) }
  local b = banner(v)
  if b then
    table.insert(children, b)
  end
  table.insert(children, tempCard(v))
  table.insert(children, modeTiles(v))
  table.insert(children, settingsCard(v))
  panel.render(ui.column({ gap = 12, padding = 14 }, children))
  panel.setNeedsFrameTick(slideT < 1 or (v.pending == true))
end

function onOpen()
  isOpen = true
  shownTarget = view and view.target
  slideT = 1
  render()
end

function onClose()
  isOpen = false
end

function onFrameTick(dt)
  if slideT < 1 then
    slideT = math.min(1, slideT + dt / 100)
  end
  if view and view.pending then
    spin = (spin + dt * 360 / 900) % 360
  end
  render()
end

function onKey(chord, pressed)
  if not pressed then
    return
  end
  if chord == "Up" or chord == "plus" or chord == "KP_Add" then
    request("temp_step", 1)
  elseif chord == "Down" or chord == "minus" or chord == "KP_Subtract" then
    request("temp_step", -1)
  elseif chord == "p" then
    request("power", "toggle")
  else
    local i = tonumber(chord)
    if i and MODES[i] then
      request("mode", MODES[i].id)
    end
  end
end

noctalia.state.watch("view", function(v)
  local old = shownTarget
  view = v
  if v and type(v.target) == "number" and type(old) == "number" and v.target ~= old then
    slideFrom = if v.target > old then 6 else -6
    slideT = 0
  end
  shownTarget = v and v.target
  render()
end)
