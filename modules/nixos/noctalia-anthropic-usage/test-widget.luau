--!nonstrict
-- Behavior test for plugin/usage.luau under the plain `luau` CLI (no io):
-- this prelude stubs the noctalia host (noctalia, ui, barWidget) with an
-- in-memory state file, the widget's source is appended after it and a final
-- `runTests()` line checks the rendered tree (see test.nix):
--   cat test-widget.luau plugin/usage.luau > t.luau; echo 'runTests()' >> t.luau; luau t.luau
-- The widget draws one mini-bar per account; its geometry is checked on the
-- rendered tree (sizes in logical px at the stubbed output scale 2).

local stateDir = "/state"
local statePath = stateDir .. "/anthropic-usage.json"
local files: { [string]: string } = {}

failures = 0
local function check(cond: boolean, msg: string)
  if not cond then
    failures += 1
    print("FAIL: " .. msg)
  end
end

local function readAll(path: string): string?
  return files[path]
end

-- Minimal JSON decoder for the state files this test writes.
local function decode(s: string)
  local i = 1
  local function ws()
    i = string.find(s, "[^%s]", i) or #s + 1
  end
  local value
  local function str()
    local j = string.find(s, '"', i + 1, true)
    local out = string.sub(s, i + 1, j - 1)
    i = j + 1
    return out
  end
  function value()
    ws()
    local c = string.sub(s, i, i)
    if c == "{" then
      local t = {}
      i += 1
      ws()
      if string.sub(s, i, i) == "}" then
        i += 1
        return t
      end
      while true do
        ws()
        local k = str()
        ws()
        i += 1 -- :
        t[k] = value()
        ws()
        local d = string.sub(s, i, i)
        i += 1
        if d == "}" then
          return t
        end
      end
    elseif c == "[" then
      local t = {}
      i += 1
      ws()
      if string.sub(s, i, i) == "]" then
        i += 1
        return t
      end
      while true do
        table.insert(t, value())
        ws()
        local d = string.sub(s, i, i)
        i += 1
        if d == "]" then
          return t
        end
      end
    elseif c == '"' then
      return str()
    elseif string.sub(s, i, i + 3) == "null" then
      i += 4
      return nil
    elseif string.sub(s, i, i + 3) == "true" then
      i += 4
      return true
    elseif string.sub(s, i, i + 4) == "false" then
      i += 5
      return false
    end
    local num = string.match(s, "^-?[%d.eE+-]+", i)
    i += #num
    return tonumber(num)
  end
  return value()
end

-- Host stubs.
local rendered, tooltip, visible, vertical, mtime = nil, nil, nil, false, 0
local outputScale = 2
-- The props this widget may use per node type: a subset of what noctalia 5.6
-- knows (ui_tree_reconciler knownProps, plus the paint-only translates). An
-- unknown prop only logs a warning at runtime, so a typo fails here.
local flexProps = { "width", "height", "opacity", "visible", "gap", "align", "justify", "fill", "radius", "clip" }
local allowed = {
  row = flexProps,
  column = flexProps,
  box = { "width", "height", "opacity", "visible", "fill", "radius" },
  label = { "text", "fontSize", "color", "fontWeight" },
}
local function node(kind)
  return function(props, children)
    for k in pairs(props or {}) do
      if k ~= "key" and k ~= "translateX" and k ~= "translateY" and not table.find(allowed[kind], k) then
        failures += 1
        print("FAIL: ui." .. kind .. " has no prop " .. k)
      end
    end
    return { kind = kind, props = props or {}, children = children or {} }
  end
end
ui = { row = node("row"), column = node("column"), box = node("box"), label = node("label") }
barWidget = {
  render = function(tree) rendered = tree end,
  setTooltip = function(t) tooltip = t end,
  clearTooltip = function() tooltip = nil end,
  setVisible = function(v) visible = v end,
  isVertical = function() return vertical end,
  outputName = function() return "eDP-1" end,
}
noctalia = {
  getenv = function(name) return if name == "XDG_STATE_HOME" then stateDir else nil end,
  fileInfo = function(path)
    local s = readAll(path)
    if s == nil then
      return nil
    end
    return { mtime = mtime, size = #s }
  end,
  readFile = readAll,
  json = { decode = decode },
  formatTime = function(_, secs) return "t" .. tostring(secs) end,
  setUpdateInterval = function() end,
  outputs = function()
    return { { name = "HDMI-A-1", scale = 1 }, { name = "eDP-1", scale = outputScale } }
  end,
}

local function writeState(accounts: { string })
  mtime += 1
  files[statePath] = '{"version":3,"updatedAt":1,"accounts":[' .. table.concat(accounts, ",") .. "]}"
end

local function acc(name: string, weekly: number?, fable: number?, stale: boolean?): string
  local function n(v)
    return if v == nil then "null" else tostring(v)
  end
  return string.format(
    '{"email":"%s@x","weekly":%s,"weeklyResetsAt":null,"fable":%s,"fableResetsAt":null,"fetchedAt":5000,"stale":%s}',
    name, n(weekly), n(fable), tostring(stale == true))
end

local function find(tree, key)
  if tree == nil then
    return nil
  end
  if tree.props.key == key then
    return tree
  end
  for _, c in ipairs(tree.children) do
    local hit = find(c, key)
    if hit then
      return hit
    end
  end
  return nil
end

local function count(tree): number
  local n = 1
  for _, c in ipairs(tree.children) do
    n += count(c)
  end
  return n
end

local function tip(key: string): string?
  for _, r in ipairs(tooltip or {}) do
    if r.key == key then
      return r.value
    end
  end
  return nil
end

-- The bars in stacking order.
local function bars()
  local out = {}
  for i = 1, 100 do
    local b = find(rendered, "bar" .. i)
    if b == nil then
      break
    end
    table.insert(out, b)
  end
  return out
end

-- Layout of a rendered widget, upright bar: bar width, gap, capsule width
-- (bars + the host's 2 x 7 padding, at least 28).
local function geometry()
  local bs = bars()
  local n = #bs
  local w = bs[1].props.width
  local gap = rendered.props.gap
  return n, w, gap, math.max(28, 14 + n * w + (n - 1) * gap)
end

-- A bar's segments from its base up: { from, to, fill } (fill nil = track).
-- Checks on the way that each box, laid out by flex at the rounded sum of
-- the heights above it, is shifted back onto its exact position.
local function segs(b)
  local out, pos = {}, 0
  for k = #b.children, 1, -1 do
    local s = b.children[k]
    local top = 16 - pos - s.props.height
    check(s.props.translateY == top - math.floor(top + 0.5),
      string.format("segment at %s px shifted by %s", tostring(top), tostring(s.props.translateY)))
    table.insert(out, { from = pos, to = pos + s.props.height, fill = s.props.fill })
    pos += s.props.height
  end
  return out, pos
end

local function fillAt(b, h: number): string?
  for _, s in ipairs((segs(b))) do
    if s.from <= h and h < s.to then
      return s.fill
    end
  end
  return "outside"
end

local function many(n: number, weekly: number?)
  local t = {}
  for i = 1, n do
    table.insert(t, acc(string.format("a%02d", i), weekly or 10, nil))
  end
  return t
end

function runTests()
  local refresh = update
  -- The widget ran once at load, without a state file: hidden.
  check(visible == false, "hidden without a state file")

  -- Widths: within the 64 px design budget up to a dozen accounts, the gap
  -- drops to 1 past 90 px, whole physical px (0.5 at scale 2) everywhere.
  local expect = {
    [1] = { w = 8, gap = 2, cap = 28 },
    [5] = { w = 8, gap = 2, cap = 62 },
    [2] = { w = 8, gap = 2, cap = 32 },
    [6] = { w = 6.5, gap = 2, cap = 63 },
    [10] = { w = 3, gap = 2, cap = 62 },
    [14] = { w = 2, gap = 2, cap = 68 },
    [26] = { w = 2, gap = 1, cap = 91 },
  }
  for _, n in ipairs({ 1, 2, 5, 6, 10, 14, 26 }) do
    writeState(many(n))
    refresh()
    local got, w, gap, cap = geometry()
    local e = expect[n]
    check(got == n, string.format("N=%d: %d bars", n, got))
    check(w == e.w and gap == e.gap and cap == e.cap,
      string.format("N=%d: bar %s gap %s capsule %s, want %s/%s/%s", n, tostring(w), tostring(gap), tostring(cap), e.w, e.gap, e.cap))
    check(w * 2 == math.floor(w * 2), string.format("N=%d: bar width on whole physical px", n))
    check(rendered.props.width >= n * w + (n - 1) * gap and rendered.props.width == math.floor(rendered.props.width),
      string.format("N=%d: the row holds every bar in whole px", n))
  end
  for n = 1, 25 do
    writeState(many(n))
    refresh()
    local _, w, _, cap = geometry()
    check(cap <= 90 and w >= 2, string.format("N=%d fits 90 px, got %s", n, tostring(cap)))
  end
  -- On a scale-1 output the widths snap to whole logical px.
  outputScale = 1
  writeState(many(6))
  refresh()
  check(bars()[1].props.width == 6, "N=6 at scale 1: 6 px bars, got " .. tostring(bars()[1].props.width))
  outputScale = 2

  -- Flex layout rounds positions to whole px: half-px bars are shifted back.
  writeState(many(6))
  refresh()
  check(bars()[2].props.translateX == -0.5 and bars()[3].props.translateX == 0,
    "6.5 px bars at 8.5 / 17 px: shifted -0.5 / 0, got " .. tostring(bars()[2].props.translateX) .. " / " .. tostring(bars()[3].props.translateX))

  -- Today's six accounts: colours, Fable tick, unknown stub, tooltip.
  writeState({
    acc("d.hauer.it", 98, 1), acc("hauerstefan31", nil, nil), acc("hsngrmpf", 98, 53),
    acc("infra", 98, 1), acc("klaus", 1, nil), acc("peter", 98, 11),
  })
  refresh()
  check(visible == true, "visible with accounts")
  local b = bars()
  for _, bb in ipairs(b) do
    local _, total = segs(bb)
    check(total == 16, "every bar's segments add up to its 16 px track, got " .. tostring(total))
    check(bb.props.height == 16 and bb.props.clip == true and bb.props.radius == 1, "16 px clipped track, radius 1")
  end
  check(b[1].props.fill == "outline", "known usage: outline track")
  check(fillAt(b[1], 0.5) == "secondary" and fillAt(b[1], 15.4) == "error" and fillAt(b[1], 15.6) == nil, "98 %: Fable 1 % tick at the base, red fill to 15.5 px, track above")
  check(fillAt(b[3], 8) == "secondary" and fillAt(b[3], 7.9) == "error", "Fable 53 %: 1 px tick at 8 px over the fill")
  check(fillAt(b[5], 0) == "tertiary" and fillAt(b[5], 1) == nil, "1 %: at least 1 px of green")
  check(b[2].props.fill == "outline/0.55" and fillAt(b[2], 0) == "on_surface_variant"
    and fillAt(b[2], 2) == nil, "unknown: dimmed track, 2 px stub")
  check(tip("Pool left") == "21%", "tooltip pool left, got " .. tostring(tip("Pool left")))
  check(tip("Near limit") == "4 of 6", "tooltip near limit")
  check(tip("hsngrmpf") ~= nil and tip("  Fable") ~= nil, "tooltip lists accounts")
  check(find(rendered, "pool") == nil and find(rendered, "pill") == nil and find(rendered, "stale") == nil,
    "no pool bar, pill or stale dot")

  -- Colour threshold at exactly 80 %, Fable tick clamp, blocked cap, stale.
  writeState({
    acc("a", 79.9, nil), acc("b", 80, 100), acc("c", 100, 0), acc("d", 40, 100, true), acc("e", nil, 30),
    acc("f", 100, 100), acc("g", 140, -3), acc("h", -5, nil),
  })
  refresh()
  b = bars()
  check(fillAt(b[1], 0) == "tertiary", "79.9 % is green")
  check(fillAt(b[2], 0) == "error", "80 % is red")
  check(fillAt(b[2], 15) == "secondary" and fillAt(b[2], 14.9) == nil, "Fable 100 % tick clamped to 15 px")
  check(fillAt(b[3], 15) == "on_surface" and fillAt(b[3], 14.9) == "error", "blocked: 1 px on_surface cap on the red fill")
  check(fillAt(b[3], 0) == "secondary", "Fable 0 %: tick at the base")
  check(fillAt(b[2], 15.9) == "secondary", "80 % weekly: no blocked cap")
  check(b[4].props.opacity == 0.4 and b[1].props.opacity == 1, "stale bar at 40 % opacity, fresh at 100 %")
  check(b[5].props.fill == "outline" and fillAt(b[5], 0) == nil and fillAt(b[5], 4.5) == "secondary",
    "only Fable known: no fill, tick at 4.5 px")
  check(fillAt(b[6], 15) == "on_surface" and fillAt(b[6], 14) == "secondary" and fillAt(b[6], 13.9) == "error",
    "blocked with Fable 100 %: tick kept under the cap")
  check(fillAt(b[7], 15) == "on_surface" and fillAt(b[7], 0) == "secondary", "weekly 140 % clamps to blocked, Fable -3 % to 0")
  check(fillAt(b[8], 0) == "tertiary" and fillAt(b[8], 1) == nil, "weekly -5 % clamps to the 1 px minimum")
  local base = b[1].children[#b[1].children]
  check(base.props.radius == 1 and b[1].children[1].props.radius == nil, "a filled end segment is rounded like the track")
  check(tip("Near limit") == "5 of 8", "near limit counts max(weekly, Fable), got " .. tostring(tip("Near limit")))

  -- Vertical bar: bars lie down in a column, filled from the left.
  vertical = true
  writeState({ acc("a", 50, 25), acc("b", 10, nil), acc("c", 10, nil), acc("d", 10, nil), acc("e", 10, nil), acc("f", 10, nil) })
  refresh()
  check(rendered.kind == "column", "vertical bar stacks a column")
  b = bars()
  check(b[2].props.height == 6.5 and b[2].props.translateY == -0.5 and b[2].props.translateX == nil,
    "lying 6.5 px bars shifted back along the column")
  check(b[1].kind == "row" and b[1].props.width == 16 and b[1].props.height == 6.5, "a lying 16x6.5 bar")
  local first = b[1].children[1]
  check(first.props.fill == "tertiary" and first.props.width == 4, "lying bar starts with the fill, got " .. tostring(first.props.fill))
  check(b[1].children[2].props.fill == "secondary", "then the Fable tick")
  vertical = false

  -- Accounts gone: hidden again.
  writeState({})
  refresh()
  check(visible == false, "hidden with no accounts")

  if failures > 0 then
    error(tostring(failures) .. " failure(s)")
  end
  print("ok")
end

-- plugin/usage.luau follows.
