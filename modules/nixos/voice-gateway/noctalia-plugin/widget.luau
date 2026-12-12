--!nonstrict
-- Voice unlock code (plugin.toml): polls the state file every 500 ms (the
-- bar has no file watcher) and renders the newest open request's code as
-- "407 219" with the seconds left; hidden when nothing is open, the file is
-- missing, or every code has expired (the countdown runs on the bar's
-- clock, so an expired code disappears even if the poller is stuck).

local POLL_MS = 500

local statePath: string? = nil
local requests = {}
local reading = false

local function resolve()
  local dir = noctalia.getenv("XDG_RUNTIME_DIR")
  if type(dir) == "string" and dir ~= "" then
    statePath = dir .. "/voice-unlock.json"
  end
end

local function current()
  local now = noctalia.nowMs() / 1000
  local best = nil
  for _, r in ipairs(requests) do
    if type(r) == "table" and type(r.code) == "string" and type(r.codeExpires) == "number" and r.codeExpires > now then
      if best == nil or r.codeExpires > best.codeExpires then
        best = r
      end
    end
  end
  return best, now
end

local function render()
  local r, now = current()
  if r == nil then
    barWidget.clearTooltip()
    barWidget.setVisible(false)
    return
  end
  local left = math.max(0, math.floor(r.codeExpires - now))
  local code = string.sub(r.code, 1, 3) .. " " .. string.sub(r.code, 4, 6)
  local urgent = left <= 10
  barWidget.render(ui.row({ gap = 6, align = "center" }, {
    ui.glyph({ key = "g", name = "lock-open", size = 16, color = if urgent then "error" else "primary" }),
    ui.label({ key = "c", text = code, fontSize = 18, fontWeight = "bold", color = "on_surface" }),
    ui.label({ key = "t", text = tostring(left) .. "s", color = if urgent then "error" else "on_surface_variant" }),
  }))
  local device = if type(r.device) == "string" then r.device else "voice satellite"
  barWidget.setTooltip({ { "Voice unlock", "Say this code to " .. device }, { "Expires in", tostring(left) .. " s" } })
  barWidget.setVisible(true)
end

local function apply(contents: string?)
  if contents == nil then
    requests = {}
    return
  end
  local ok, data = pcall(noctalia.json.decode, contents)
  if ok and type(data) == "table" and type(data.requests) == "table" then
    requests = data.requests
  end
end

function update()
  if statePath == nil then
    resolve()
  end
  if statePath ~= nil and not reading then
    reading = noctalia.readFileAsync(statePath, function(contents, _err)
      reading = false
      apply(contents)
      render()
    end)
  end
  render()
end

noctalia.setUpdateInterval(POLL_MS)
render()
update()
