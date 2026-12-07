--!nonstrict
-- Restart Needed badge: polls `command` (through /bin/sh); exit 0 shows a
-- red capsule with white bold "Restart Needed", any other result hides it.

local command: string = noctalia.getConfig("command") or "restart-needed --check"
local intervalMs: number = noctalia.getConfig("interval_ms") or 60000

local shownApplied: boolean? = nil
local rendered = false
local inFlight = false

local function show(owed: boolean)
  if owed and not rendered then
    rendered = true
    barWidget.setTooltip("A new kernel is installed: restart to use it")
    barWidget.render(ui.row({ fill = "#d40000", radius = 6, paddingH = 8, paddingV = 1, align = "center" }, {
      ui.glyph({ name = "refresh-alert", color = "#ffffff" }),
      ui.label({ text = "Restart Needed", color = "#ffffff", fontWeight = "bold" }),
    }))
  end
  if shownApplied ~= owed then
    shownApplied = owed
    barWidget.setVisible(owed)
  end
end

local function poll()
  if inFlight then
    return
  end
  inFlight = true
  local started = noctalia.runAsync(command, function(result)
    inFlight = false
    if result.timedOut then
      return
    end
    show(result.exitCode == 0)
  end)
  if not started then
    inFlight = false
  end
end

function update()
  poll()
end

barWidget.setVisible(false)
noctalia.setUpdateInterval(intervalMs)
poll()
