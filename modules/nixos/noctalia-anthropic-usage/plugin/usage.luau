--!nonstrict
-- Anthropic Weekly Usage - bar widget.
--
-- Reads the state file the anthropic-usage-poll user timer publishes
-- ($XDG_STATE_HOME/anthropic-usage.json, default ~/.local/state/...):
--   { version: 3, updatedAt,
--     accounts: [ { email, weekly, weeklyResetsAt, fable, fableResetsAt, fetchedAt, stale } ] }
--   weekly / fable in 0..100 or null; *ResetsAt epoch ms or null;
--   fetchedAt epoch ms of the last successful fetch or null.
--
-- One fixed-size summary of the whole pool, whatever the account count (one
-- gauge per account stopped fitting the bar at six accounts):
--   * a pool bar: the capacity left, the mean over accounts with known usage
--     of 100 - used, where used = max(weekly, fable). Tertiary (green in
--     Tokyo Night) from 40 % left, amber from 15 %, error (red) below.
--   * a pill "hot/N": accounts at >= 80 % used out of all N. Muted when none
--     is hot, red-tinted when some are, solid red once any account is at
--     100 % (blocked): filled vs tinted, not only a hue.
--   * a small dot when any account's data is stale (failed fetch); the pool
--     bar dims when all are.
-- Hidden while there are no accounts. Per-account numbers, reset times and
-- staleness live in the tooltip.

-- Geometry in logical px (the host scales by the widget scale).
local BAR_LENGTH = 22
local BAR_THICKNESS = 6
local PILL_HEIGHT = 14
local PILL_FONT = 10
local DOT = 4
local GAP = 4

local WARN_PERCENT = 80
local BLOCKED_PERCENT = 100
local LOW_LEFT = 40 -- pool bar amber below this much capacity left
local CRITICAL_LEFT = 15 -- pool bar red below this
-- The plugin palette has no amber role: Tokyo Night's yellow.
local AMBER = "#e0af68"
local STALE_ALPHA = 0.4
local CHECK_INTERVAL_MS = 5000
local TIME_FORMAT = "{:%a %H:%M}"

local stateHome = noctalia.getenv("XDG_STATE_HOME")
local statePath = if stateHome ~= nil and stateHome ~= ""
  then stateHome .. "/anthropic-usage.json"
  else "~/.local/state/anthropic-usage.json"

local accounts = {}
local lastStamp: string? = nil

local function pct(p: any): string
  if type(p) ~= "number" then
    return "?"
  end
  return string.format("%d%%", math.floor(p + 0.5))
end

local function usageText(p: any, resetsAt: any): string
  if type(p) ~= "number" then
    return "?"
  end
  if type(resetsAt) ~= "number" then
    return pct(p)
  end
  return pct(p) .. ", resets " .. noctalia.formatTime(TIME_FORMAT, resetsAt // 1000)
end

-- An account's binding usage: the higher of weekly and Fable, nil if neither is known.
local function used(a): number?
  local w = if type(a.weekly) == "number" then a.weekly else nil
  local f = if type(a.fable) == "number" then a.fable else nil
  if w == nil then
    return f
  end
  if f == nil then
    return w
  end
  return math.max(w, f)
end

-- The pool at a glance: capacity left (0..100, nil while no account's usage
-- is known), accounts at >= WARN_PERCENT, any blocked, any / all stale.
local function summary()
  local leftSum, known, hot, blocked, anyStale, allStale = 0, 0, 0, false, false, true
  for _, a in ipairs(accounts) do
    local u = used(a)
    if u ~= nil then
      known += 1
      leftSum += 100 - math.clamp(u, 0, 100)
      if u >= WARN_PERCENT then
        hot += 1
      end
      if u >= BLOCKED_PERCENT then
        blocked = true
      end
    end
    if a.stale == true then
      anyStale = true
    else
      allStale = false
    end
  end
  return {
    left = if known > 0 then leftSum / known else nil,
    hot = hot,
    blocked = blocked,
    anyStale = anyStale,
    allStale = allStale,
  }
end

local function poolColor(left: number): string
  if left < CRITICAL_LEFT then
    return "error"
  elseif left < LOW_LEFT then
    return AMBER
  end
  return "tertiary"
end

-- Sized for noctalia's tooltip table (280 px across key + value): keys are
-- the email's local part, values stay within ~21 monospace characters.
local function tooltipRows(s)
  local rows = {
    { key = "Pool left", value = if s.left ~= nil then pct(s.left) else "?" },
    { key = "Near limit", value = string.format("%d of %d", s.hot, #accounts) },
  }
  for _, a in ipairs(accounts) do
    local status = ""
    if a.stale then
      status = if type(a.fetchedAt) == "number"
        then "stale since " .. noctalia.formatTime(TIME_FORMAT, a.fetchedAt // 1000)
        else "stale"
    end
    local name = string.match(tostring(a.email or "?"), "^([^@]*)") or "?"
    table.insert(rows, { key = name, value = status })
    table.insert(rows, { key = "  Weekly", value = usageText(a.weekly, a.weeklyResetsAt) })
    -- JSON null: the gateway has seen no Fable quota for this account.
    if type(a.fable) == "number" then
      table.insert(rows, { key = "  Fable", value = usageText(a.fable, a.fableResetsAt) })
    end
  end
  return rows
end

-- The pool bar: a track with the capacity left filled from its start (left on
-- a horizontal bar, bottom on a vertical one). Any capacity left shows at
-- least a round dot; none (or unknown) leaves the track empty.
local function poolBar(s, vertical: boolean)
  local left = s.left or 0
  local len = 0
  if left > 0 then
    len = math.max(BAR_THICKNESS, math.floor(math.clamp(left / 100, 0, 1) * BAR_LENGTH + 0.5))
  end
  local container = if vertical then ui.column else ui.row
  local function size(l: number)
    if vertical then
      return BAR_THICKNESS, l
    end
    return l, BAR_THICKNESS
  end
  local trackW, trackH = size(BAR_LENGTH)
  local fillW, fillH = size(math.max(1, len))
  return container({
    key = "pool",
    width = trackW,
    height = trackH,
    radius = BAR_THICKNESS / 2,
    fill = "outline_variant",
    justify = if vertical then "end" else "start",
    opacity = if s.allStale then STALE_ALPHA else 1,
  }, {
    ui.box({
      key = "fill",
      width = fillW,
      height = fillH,
      radius = BAR_THICKNESS / 2,
      fill = poolColor(left),
      visible = len > 0,
    }),
  })
end

-- "hot/N"; only "hot" on a vertical bar, where width is scarce.
local function pill(s, vertical: boolean)
  local fill, color
  if s.blocked then
    fill, color = "error", "on_error"
  elseif s.hot > 0 then
    fill, color = "error/0.22", "error"
  else
    fill, color = "on_surface_variant/0.22", "on_surface_variant"
  end
  local text = if vertical then tostring(s.hot) else string.format("%d/%d", s.hot, #accounts)
  return ui.row({
    key = "pill",
    height = PILL_HEIGHT,
    paddingH = 4,
    radius = PILL_HEIGHT / 2,
    fill = fill,
    align = "center",
    justify = "center",
  }, {
    ui.label({ key = "count", text = text, fontSize = PILL_FONT, fontWeight = "bold", color = color }),
  })
end

local function render()
  if #accounts == 0 then
    barWidget.clearTooltip()
    barWidget.setVisible(false)
    return
  end

  local s = summary()
  local vertical = barWidget.isVertical()
  local stack = if vertical then ui.column else ui.row
  barWidget.render(stack({ gap = GAP, align = "center", justify = "center" }, {
    poolBar(s, vertical),
    pill(s, vertical),
    ui.box({
      key = "stale",
      width = DOT,
      height = DOT,
      radius = DOT / 2,
      fill = "on_surface_variant",
      visible = s.anyStale,
    }),
  }))
  barWidget.setTooltip(tooltipRows(s))
  barWidget.setVisible(true)
end

local function load()
  local info = noctalia.fileInfo(statePath)
  if info == nil then
    -- No state yet (poller has not run): show nothing.
    if lastStamp ~= "missing" then
      lastStamp = "missing"
      accounts = {}
      render()
    end
    return
  end

  local stamp = tostring(info.mtime) .. ":" .. tostring(info.size)
  if stamp == lastStamp then
    return
  end

  local raw = noctalia.readFile(statePath)
  if raw == nil then
    return
  end
  local ok, data = pcall(noctalia.json.decode, raw)
  if not ok or type(data) ~= "table" then
    -- Partial read during a rewrite: keep the previous values and retry next tick.
    return
  end
  lastStamp = stamp
  accounts = if type(data.accounts) == "table" then data.accounts else {}
  render()
end

function update()
  load()
end

noctalia.setUpdateInterval(CHECK_INTERVAL_MS)
load()
if lastStamp == nil then
  -- Unreadable on the first try: start hidden rather than as an empty capsule.
  render()
end
