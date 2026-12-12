--!nonstrict
-- Smoke test for noctalia-plugin/widget.luau under the plain `luau` CLI:
-- this prelude stubs the noctalia host (noctalia, ui, barWidget) with an
-- in-memory state file and a settable clock; the widget's source follows
-- and a final `runTests()` checks what it rendered (./test-desk.nix):
-- hidden without a file / request / after expiry, "407 219" with the
-- seconds left, the newest request wins, red under 10 s, garbage ignored.

local files: { [string]: string } = {}
local now = 1000000
local rendered, tooltip, visible = nil, nil, nil
local pendingRead = nil

failures = 0
local function check(cond: boolean, msg: string)
  if not cond then
    failures += 1
    print("FAIL: " .. msg)
  end
end

-- Tiny decoder for the flat JSON this test writes (objects, arrays,
-- strings, integers, booleans).
local function decode(s: string)
  local i = 1
  local value
  local function ws()
    i = string.find(s, "[^%s]", i) or #s + 1
  end
  local function str()
    local j = string.find(s, '"', i + 1, true)
    local out = string.sub(s, i + 1, j - 1)
    i = j + 1
    return out
  end
  function value()
    ws()
    local c = string.sub(s, i, i)
    if c == "{" or c == "[" then
      local obj = c == "{"
      local t = {}
      i += 1
      ws()
      if string.sub(s, i, i) == (if obj then "}" else "]") then
        i += 1
        return t
      end
      while true do
        ws()
        if obj then
          local k = str()
          ws()
          i += 1
          t[k] = value()
        else
          table.insert(t, value())
        end
        ws()
        local d = string.sub(s, i, i)
        i += 1
        if d == "}" or d == "]" then
          return t
        end
      end
    elseif c == '"' then
      return str()
    elseif string.sub(s, i, i + 3) == "true" then
      i += 4
      return true
    elseif string.sub(s, i, i + 4) == "false" then
      i += 5
      return false
    end
    local num = string.match(s, "^-?%d+", i)
    if num == nil then
      error("bad json")
    end
    i += #num
    return tonumber(num)
  end
  return value()
end

local function node(kind)
  return function(props, children)
    return { kind = kind, props = props or {}, children = children or {} }
  end
end
ui = { row = node("row"), label = node("label"), glyph = node("glyph") }
barWidget = {
  render = function(t) rendered = t end,
  setTooltip = function(t) tooltip = t end,
  clearTooltip = function() tooltip = nil end,
  setVisible = function(v) visible = v end,
}
noctalia = {
  getenv = function(n) return if n == "XDG_RUNTIME_DIR" then "/run/user/1000" else nil end,
  nowMs = function() return now * 1000 end,
  json = { decode = decode },
  setUpdateInterval = function() end,
  readFileAsync = function(path, cb)
    pendingRead = function() cb(files[path], nil) end
    return true
  end,
}
local PATH = "/run/user/1000/voice-unlock.json"

local function find(t, key)
  if t == nil then
    return nil
  end
  if t.props.key == key then
    return t
  end
  for _, c in ipairs(t.children) do
    local h = find(c, key)
    if h then
      return h
    end
  end
  return nil
end

local function tick()
  update()
  if pendingRead then
    local f = pendingRead
    pendingRead = nil
    f()
  end
end

function runTests()
  tick()
  check(visible == false, "hidden without a state file")

  files[PATH] = '{"ok":true,"requests":[]}'
  tick()
  check(visible == false, "hidden without a request")

  files[PATH] = string.format(
    '{"ok":true,"requests":[{"device":"Kitchen","code":"111111","codeExpires":%d},{"device":"Living room","code":"407219","codeExpires":%d}]}',
    now + 20, now + 42)
  tick()
  check(visible == true, "shown with a request")
  check(find(rendered, "c").props.text == "407 219", "newest code, grouped: " .. tostring(find(rendered, "c").props.text))
  check(find(rendered, "t").props.text == "42s", "seconds left: " .. find(rendered, "t").props.text)
  check(find(rendered, "g").props.color == "primary", "calm colour above 10 s")
  check(tooltip ~= nil and string.find(tooltip[1][2], "Living room", 1, true) ~= nil, "tooltip names the device")

  now += 35
  tick()
  check(find(rendered, "t").props.text == "7s", "countdown on the bar's clock")
  check(find(rendered, "g").props.color == "error", "urgent under 10 s")

  now += 10
  tick()
  check(visible == false, "hidden once expired even if the file still lists it")

  files[PATH] = "{not json"
  tick()
  check(visible == false, "garbage ignored")

  if failures > 0 then
    error(tostring(failures) .. " failure(s)")
  end
  print("desk widget: all ok")
end
