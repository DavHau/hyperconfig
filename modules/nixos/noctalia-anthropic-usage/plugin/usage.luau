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
-- One mini-bar per account, side by side (concept 1 of the design round):
--   * a 16 px tall track (outline) per account, its width shared out of a
--     50 px budget: 8 px up to 5 accounts, 6.5 at 6 (6 on a scale-1
--     output), 3 at 10, at least 2;
--     past 90 px of capsule the gap drops from 2 to 1 (fits 25 accounts).
--   * weekly usage fills from the bottom: tertiary (green) below 80 %,
--     error (red) from 80 %; a blocked account (100 %) gets a 1 px
--     on_surface cap on top.
--   * Fable usage is a 1 px secondary (purple) tick at its level, kept
--     below the cap on a blocked bar.
--   * unknown usage (neither known): a dimmed track with a 2 px stub;
--     stale data (failed fetch): the whole bar at 40 % opacity.
-- On a vertical (side) bar the same bars lie horizontally, filling from the
-- left, stacked top to bottom. Sizes snap to whole physical pixels of the
-- bar's output (scale 2 on amy: 0.5 px steps; assumes an integer output
-- scale and no widget/bar `scale` setting, as on Dave's machines). Hidden while there are no
-- accounts. Numbers, reset times and staleness live in the tooltip, led
-- by the pool's capacity left and the count of accounts near their limit.

-- Geometry in logical px (the host scales by the widget scale).
local TRACK = 16 -- bar length along its fill axis
local BUDGET = 50 -- width shared by the bars (capsule 64 minus 2 x 7 padding)
local GAP = 2
local GAP_TIGHT = 1 -- once the capsule would pass MAX_CAPSULE
local MAX_CAPSULE = 90
local CAPSULE_PAD = 14 -- what the capsule adds around the bars (2 x 7)
local MIN_CAPSULE = 28
local MIN_BAR, MAX_BAR = 2, 8
local STUB = 2 -- unknown usage stub

local WARN_PERCENT = 80
local BLOCKED_PERCENT = 100
local UNKNOWN_TRACK = "outline/0.55"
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

-- A usable percentage: a number (not NaN), else nil.
local function num(v: any): number?
  return if type(v) == "number" and v == v then v else nil
end

-- An account's binding usage: the higher of weekly and Fable, nil if neither is known.
local function used(a): number?
  local w = num(a.weekly)
  local f = num(a.fable)
  if w == nil then
    return f
  end
  if f == nil then
    return w
  end
  return math.max(w, f)
end

-- The pool at a glance for the tooltip: capacity left (0..100, nil while no
-- account's usage is known) and the accounts at >= WARN_PERCENT.
local function summary()
  local leftSum, known, hot = 0, 0, 0
  for _, a in ipairs(accounts) do
    local u = used(a)
    if u ~= nil then
      known += 1
      leftSum += 100 - math.clamp(u, 0, 100)
      if u >= WARN_PERCENT then
        hot += 1
      end
    end
  end
  return { left = if known > 0 then leftSum / known else nil, hot = hot }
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

-- Physical pixels per logical px on this bar's output (1 if unknown).
local function outputScale(): number
  local name = barWidget.outputName()
  for _, o in ipairs(noctalia.outputs()) do
    if o.name == name and type(o.scale) == "number" and o.scale >= 1 then
      return o.scale
    end
  end
  return 1
end

-- Bar width, gap and the capsule width they make for n accounts, sizes
-- floored to whole physical px (1 / scale logical px).
local function layout(n: number, scale: number)
  local function snap(v: number): number
    return math.floor(v * scale) / scale
  end
  local function fit(gap: number)
    local w = math.clamp(snap((BUDGET - (n - 1) * gap) / n), MIN_BAR, MAX_BAR)
    return w, math.max(MIN_CAPSULE, CAPSULE_PAD + n * w + (n - 1) * gap)
  end
  local gap = GAP
  local w, capsule = fit(gap)
  if capsule > MAX_CAPSULE then
    gap = GAP_TIGHT
    w, capsule = fit(gap)
  end
  return { width = w, gap = gap, capsule = capsule, snap = snap }
end

-- The bar's painted segments along its fill axis, from its base (bottom, or
-- left on a vertical bar) to TRACK: { from, to, fill } with fill nil where
-- the track shows. Later layers paint over earlier ones.
local function segments(a, snap): { { from: number, to: number, fill: string? } }
  local weekly = if num(a.weekly) then math.clamp(a.weekly, 0, 100) else nil
  local fable = if num(a.fable) then math.clamp(a.fable, 0, 100) else nil
  local blocked = weekly ~= nil and weekly >= BLOCKED_PERCENT
  local layers = {}
  if weekly == nil and fable == nil then
    table.insert(layers, { from = 0, to = STUB, fill = "on_surface_variant" })
  else
    if weekly ~= nil then
      local h = math.clamp(snap(TRACK * weekly / 100), 1, TRACK)
      table.insert(layers, { from = 0, to = h, fill = if weekly >= WARN_PERCENT then "error" else "tertiary" })
    end
    if fable ~= nil then
      -- Inside the track, and under the blocked cap rather than hidden by it.
      local t = math.min(snap(TRACK * fable / 100), TRACK - (if blocked then 2 else 1))
      table.insert(layers, { from = t, to = t + 1, fill = "secondary" })
    end
    if blocked then
      table.insert(layers, { from = TRACK - 1, to = TRACK, fill = "on_surface" })
    end
  end
  local edges, seen = { 0, TRACK }, { [0] = true, [TRACK] = true }
  for _, l in ipairs(layers) do
    for _, e in ipairs({ l.from, l.to }) do
      if not seen[e] then
        seen[e] = true
        table.insert(edges, e)
      end
    end
  end
  table.sort(edges)
  local out = {}
  for i = 1, #edges - 1 do
    local from, to = edges[i], edges[i + 1]
    local mid, fill = (from + to) / 2, nil
    for _, l in ipairs(layers) do
      if l.from <= mid and mid < l.to then
        fill = l.fill
      end
    end
    local last = out[#out]
    if last ~= nil and last.fill == fill then
      last.to = to
    else
      table.insert(out, { from = from, to = to, fill = fill })
    end
  end
  return out
end

-- Flex layout rounds each child's position to a whole logical px; this
-- paint-only shift puts it back on the sub-px it was computed at.
local function nudge(pos: number): number
  return pos - math.floor(pos + 0.5)
end

-- One account's bar: a clipped track holding its segments end to end (top to
-- bottom upright, left to right lying down), shifted by `offset` px along
-- the stacking axis to undo the rounding of its own position.
local function bar(a, i: number, l, vertical: boolean, offset: number)
  local segs = segments(a, l.snap)
  local children = {}
  local order = {}
  if vertical then
    order = segs
  else
    for k = #segs, 1, -1 do
      table.insert(order, segs[k])
    end
  end
  for k, s in ipairs(order) do
    local len = s.to - s.from
    local pos = if vertical then s.from else TRACK - s.to
    -- The track's clip is square: a filled end segment repeats its rounding.
    local atEnd = s.fill ~= nil and (s.from == 0 or s.to == TRACK)
    local props = { key = "seg" .. k, fill = s.fill, radius = if atEnd then 1 else nil }
    if vertical then
      props.width, props.height, props.translateX = len, l.width, nudge(pos)
    else
      props.width, props.height, props.translateY = l.width, len, nudge(pos)
    end
    table.insert(children, ui.box(props))
  end
  local unknown = num(a.weekly) == nil and num(a.fable) == nil
  local props = {
    key = "bar" .. i,
    width = if vertical then TRACK else l.width,
    height = if vertical then l.width else TRACK,
    radius = 1,
    fill = if unknown then UNKNOWN_TRACK else "outline",
    clip = true,
    opacity = if a.stale == true then STALE_ALPHA else 1,
  }
  if vertical then
    props.translateY = offset
  else
    props.translateX = offset
  end
  return (if vertical then ui.row else ui.column)(props, children)
end

local function render()
  if #accounts == 0 then
    barWidget.clearTooltip()
    barWidget.setVisible(false)
    return
  end

  local vertical = barWidget.isVertical()
  local l = layout(#accounts, outputScale())
  local bars = {}
  for i, a in ipairs(accounts) do
    table.insert(bars, bar(a, i, l, vertical, nudge((i - 1) * (l.width + l.gap))))
  end
  -- Whole px across the stacking axis (the host centres us in the capsule);
  -- the bars start at 0, a sub-px remainder stays at the end.
  local extent = math.ceil(l.capsule - CAPSULE_PAD)
  local stack = if vertical then ui.column else ui.row
  barWidget.render(stack({
    key = "bars",
    width = if vertical then TRACK else extent,
    height = if vertical then extent else TRACK,
    gap = l.gap,
    align = "center",
    justify = "center",
  }, bars))
  barWidget.setTooltip(tooltipRows(summary()))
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
