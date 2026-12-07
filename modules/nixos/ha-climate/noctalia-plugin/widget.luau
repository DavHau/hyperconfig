--!nonstrict
-- Aircon bar item (design ../DESIGN.md §1-2): mode glyph + target, grey
-- glyph only when off / unavailable / HA unreachable. Left click toggles the
-- panel; scroll steps the target (only while on: never powers the AC on);
-- right click turns it off (only while on), otherwise opens the panel.

local PANEL = "hyperconfig/ha-climate:panel"
local LABEL_WIDTH = 26 -- fits "30°" at the bar font; fixed so scrolling never jitters

local MODE = {
  cool = { glyph = "snowflake", color = "primary", verb = "Cooling" },
  dry = { glyph = "droplet", color = "tertiary", verb = "Drying" },
  fan_only = { glyph = "propeller", color = "on_surface", verb = "Fan only" },
  auto = { glyph = "brightness-auto", color = "secondary", verb = "Auto" },
  heat = { glyph = "sun", color = "error", verb = "Heating" },
  heat_cool = { glyph = "brightness-auto", color = "secondary", verb = "Auto" },
}
local NAMES = { auto = "Auto", low = "Low", medium = "Medium", high = "High", off = "Off", vertical = "Vertical",
  horizontal = "Horizontal", both = "Both", none = "None", boost = "Boost", comfort = "Comfort", sleep = "Sleep" }

local view = noctalia.state.get("view")
local stamp = 0

local function nice(v): string
  if v == nil then
    return "?"
  end
  return NAMES[v] or (string.upper(string.sub(tostring(v), 1, 1)) .. string.sub(tostring(v), 2))
end

local function request(action: string, value)
  stamp += 1
  noctalia.state.set("req.widget", { action = action, value = value, stamp = noctalia.nowMs() * 1000 + stamp })
end

local function temp(t): string
  if type(t) ~= "number" then
    return "?"
  end
  return string.format("%d", math.floor(t + 0.5))
end

local function render()
  local v = view
  if v == nil or v.conn == "unconfigured" then
    barWidget.setVisible(false)
    return
  end
  barWidget.setVisible(true)
  local vertical = barWidget.isVertical()
  local box = if vertical then ui.column else ui.row
  local deg = if vertical then "" else "°"

  local glyph, gcolor, label, lcolor, bold = "air-conditioning", "on_surface_variant", nil, nil, false
  local tip

  if v.conn ~= "online" and v.conn ~= "connecting" then
    glyph, gcolor = "cloud-off", "on_surface_variant/0.6"
    tip = { { "Aircon", if v.conn == "auth" then "Home Assistant refused the token" else "Home Assistant unreachable" } }
  elseif v.conn == "connecting" or not v.known then
    glyph, gcolor = "air-conditioning", "on_surface_variant/0.6"
    tip = { { "Aircon", "Connecting…" } }
  elseif not v.available then
    glyph = "plug-connected-x"
    tip = { { "Aircon", "Unavailable" }, { "", "The AC is not responding (power or Wi-Fi?)" } }
  elseif v.error then
    glyph, gcolor = "alert-triangle", "error"
    label = temp(v.target) .. deg
    tip = { { "Aircon", v.error } }
  elseif not v.on then
    glyph = "air-conditioning-disabled"
    if v.hint then
      label, lcolor = "off", "on_surface_variant"
    end
    tip = { { "Aircon", "Off" }, { "Target", temp(v.target) .. " °C" }, { "", "Click to open" } }
  else
    local m = MODE[v.mode] or { glyph = "air-conditioning", color = "primary", verb = nice(v.mode) }
    glyph, gcolor = m.glyph, m.color
    label = temp(v.target) .. deg
    if v.pendingTemp then
      lcolor, bold = m.color, true
      tip = { { "Aircon", "Setting " .. temp(v.target) .. " °C…" } }
    else
      tip = { { "Aircon", m.verb }, { "Target", temp(v.target) .. " °C" } }
      if type(v.room) == "number" then
        table.insert(tip, { "Room", string.format("%.1f °C", v.room) })
      end
      table.insert(tip, { "Fan", nice(v.fan) })
      table.insert(tip, { "Swing", nice(v.swing) })
      if v.preset ~= nil then
        table.insert(tip, { "Preset", nice(v.preset) })
      end
      table.insert(tip, { "", "Scroll: target · Right-click: turn off" })
    end
  end

  local children = { ui.glyph({ key = "g", name = glyph, size = 16, color = gcolor }) }
  if label ~= nil then
    -- the label sits in a fixed-width row: a label's own width only caps it
    table.insert(children, ui.row({ key = "t", minWidth = if vertical then nil else LABEL_WIDTH, justify = "center" }, {
      ui.label({ text = label, color = lcolor, fontWeight = if bold then "bold" else nil }),
    }))
  end
  barWidget.render(box({ gap = 4, align = "center" }, children))
  barWidget.setTooltip(tip)
end

function onClick()
  noctalia.togglePanel(PANEL)
end

function onRightClick()
  if view and view.available and view.on then
    request("power", "off")
  else
    noctalia.togglePanel(PANEL)
  end
end

function onScroll(axis, steps)
  if axis ~= "vertical" or view == nil or not view.available then
    return
  end
  -- wheel up (negative steps) raises the target
  request("temp_step", -steps)
end

noctalia.state.watch("view", function(v)
  view = v
  render()
end)
render()
