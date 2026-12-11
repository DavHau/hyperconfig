--!nonstrict
-- Behavior test for plugin/usage.luau under the plain `luau` CLI (no io):
-- this prelude stubs the noctalia host (noctalia, ui, barWidget) with an
-- in-memory state file, the widget's source is appended after it and a final
-- `runTests()` line checks the rendered tree (see test.nix):
--   cat test-widget.luau plugin/usage.luau > t.luau; echo 'runTests()' >> t.luau; luau t.luau
-- The widget stays one fixed-size summary (pool bar, hot/N pill, stale dot)
-- whatever the account count.

local stateDir = "/state"
local statePath = stateDir .. "/anthropic-usage.json"
local files: { [string]: string } = {}

local failures = 0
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
local function node(kind)
  return function(props, children)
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

function runTests()
  local refresh = update
  -- The widget ran once at load, without a state file: hidden.
  check(visible == false, "hidden without a state file")

  -- Today's six accounts.
  writeState({
    acc("d.hauer.it", 98, 1), acc("hauerstefan31", nil, nil), acc("hsngrmpf", 98, 53),
    acc("infra", 98, 1), acc("klaus", 1, nil), acc("peter", 98, 11),
  })
  refresh()
  check(visible == true, "visible with accounts")
  local label6 = find(rendered, "count")
  check(label6 ~= nil and label6.props.text == "4/6", "N=6 pill reads 4/6, got " .. tostring(label6 and label6.props.text))
  local pill6 = find(rendered, "pill")
  check(pill6.props.fill == "error/0.22", "hot but none blocked: tinted pill, got " .. tostring(pill6.props.fill))
  -- Capacity left: (2 + 2 + 2 + 99 + 2) / 5 known = 21.4 % -> amber, 5 of 22 px -> min 6.
  local fill6 = find(rendered, "fill")
  check(fill6.props.fill == "#e0af68", "21 % left is amber, got " .. tostring(fill6.props.fill))
  check(fill6.props.width == 6, "21 % of 22 px rounds to 5, floored at the 6 px dot, got " .. tostring(fill6.props.width))
  check(find(rendered, "stale").props.visible == false, "no stale dot when fresh")
  check(tip("Pool left") == "21%", "tooltip pool left, got " .. tostring(tip("Pool left")))
  check(tip("Near limit") == "4 of 6", "tooltip near limit")
  check(tip("hsngrmpf") ~= nil, "tooltip lists accounts")
  local nodes6 = count(rendered)

  -- Fourteen accounts, one blocked, one stale: same tree size (fixed width), solid pill.
  local many = {}
  for i = 1, 14 do
    local weekly = if i == 3 then 100 elseif i <= 6 then 85 else 10
    table.insert(many, acc(string.format("a%02d", i), weekly, nil, i == 9))
  end
  writeState(many)
  refresh()
  check(count(rendered) == nodes6, "the tree does not grow with the account count")
  check(find(rendered, "count").props.text == "6/14", "N=14 pill reads 6/14, got " .. find(rendered, "count").props.text)
  local pill14 = find(rendered, "pill")
  check(pill14.props.fill == "error" and find(rendered, "count").props.color == "on_error", "a blocked account makes the pill solid")
  check(find(rendered, "stale").props.visible == true, "stale dot when an account is stale")
  check(find(rendered, "pool").props.opacity == 1, "pool bar not dimmed while some data is fresh")

  -- Plenty left, nothing hot: green, muted pill; all stale dims the pool bar.
  writeState({ acc("a", 10, 5, true), acc("b", 20, nil, true) })
  refresh()
  local fill2 = find(rendered, "fill")
  check(fill2.props.fill == "tertiary", "85 % left is green, got " .. tostring(fill2.props.fill))
  check(fill2.props.width == 19, "85 % of 22 px is 19, got " .. tostring(fill2.props.width))
  check(find(rendered, "pill").props.fill == "on_surface_variant/0.22", "nothing hot: muted pill")
  check(find(rendered, "count").props.text == "0/2", "N=2 pill reads 0/2")
  check(find(rendered, "pool").props.opacity == 0.4, "all stale dims the pool bar")

  -- Nearly exhausted: red; nothing left or nothing known: empty track.
  writeState({ acc("a", 95, nil), acc("b", 90, 99) })
  refresh()
  check(find(rendered, "fill").props.fill == "error", "3 % left is red")
  writeState({ acc("a", 100, nil), acc("b", nil, 100) })
  refresh()
  check(find(rendered, "fill").props.visible == false, "nothing left: empty track")
  writeState({ acc("a", nil, nil) })
  refresh()
  check(find(rendered, "fill").props.visible == false, "nothing known: empty track")
  check(tip("Pool left") == "?", "nothing known: pool left ?")

  -- Thresholds: exactly 80 % is hot; Fable above weekly is what counts.
  writeState({ acc("a", 80, nil), acc("b", 10, 90), acc("c", 79, 20) })
  refresh()
  check(find(rendered, "count").props.text == "2/3", "80 % and a Fable-bound 90 % are hot, got " .. find(rendered, "count").props.text)
  check(tip("Pool left") == "17%", "pool left uses max(weekly, fable), got " .. tostring(tip("Pool left")))

  -- Vertical bar: a column, the pill shows only the hot count.
  vertical = true
  writeState({ acc("a", 90, nil), acc("b", 10, nil), acc("c", 10, nil) })
  refresh()
  check(rendered.kind == "column", "vertical bar stacks a column")
  check(find(rendered, "count").props.text == "1", "vertical pill shows only the hot count")
  local pool = find(rendered, "pool")
  check(pool.props.width == 6 and pool.props.height == 22, "vertical pool bar is 6x22")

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
