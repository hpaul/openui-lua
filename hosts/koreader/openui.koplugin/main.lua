--[[
KOReader plugin for the device: adds "OpenUI demo" and "OpenUI pen probe" to
the Tools menu.

It runs the same demo as the emulator (tools/koreader-emulator/demo/hand.lua).
tools/kobo/install.sh copies that demo here under repo/, together with the
core, the e-ink adapter, the KOReader painter and the examples, in the same
folder layout as the repository, so the demo finds them as it does at home.
Development tooling, like the demo.

The pen probe records the raw events of every input device for PROBE_SECONDS
into PROBE_DIR (KOReader's folder, .adds/koreader on a Kobo), with
/proc/bus/input/devices, so a computer can read over USB what the stylus
really reports: pressure, hover, tilt, eraser and button.
]]

local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")

local DEMO = "/repo/tools/koreader-emulator/demo/hand.lua"
local PROBE_SECONDS = 20
local PROBE_DIR = "openui-pen-probe"

local OpenUI = WidgetContainer:extend{
  name = "openui",
  is_doc_only = false,
}

function OpenUI:init()
  self.ui.menu:registerToMainMenu(self)
end

function OpenUI:addToMainMenu(menu_items)
  menu_items.openui_demo = {
    text = _("OpenUI demo"),
    sorting_hint = "tools",
    callback = function() self:show() end,
  }
  menu_items.openui_pen_probe = {
    text = _("OpenUI pen probe"),
    sorting_hint = "tools",
    callback = function() self:probe() end,
  }
end

--- Loads the demo fresh each time, so a new install needs no restart.
function OpenUI:show()
  local ok, demo = pcall(dofile, self.path .. DEMO)
  if ok then ok, demo = pcall(demo.new) end
  if not ok then
    logger.warn("openui: the demo failed to start:", demo)
    UIManager:show(InfoMessage:new{ text = _("OpenUI demo failed to start:") .. "\n" .. tostring(demo) })
    return
  end
  logger.info("openui: demo started")
  UIManager:show(demo)
end

--- Records raw input events in the background while a message that taps
--- cannot close covers the screen. One file per device: <name>.bin.
function OpenUI:probe()
  local script = table.concat({
    "rm -rf " .. PROBE_DIR,
    "mkdir -p " .. PROBE_DIR,
    "cat /proc/bus/input/devices > " .. PROBE_DIR .. "/devices.txt",
    "pids=",
    "for d in /dev/input/event*; do cat $d > " .. PROBE_DIR .. "/${d##*/}.bin & pids=\"$pids $!\"; done",
    "sleep " .. PROBE_SECONDS,
    "kill $pids",
    "sync",
  }, "; ")
  os.execute("sh -c '" .. script .. "' >/dev/null 2>&1 &")
  logger.info("openui: pen probe started for", PROBE_SECONDS, "s")
  UIManager:show(InfoMessage:new{
    text = string.format(_("Pen probe: for %d seconds, write, tap, hold the pen just above the screen, tilt it, use the eraser end and press the button."), PROBE_SECONDS),
    dismissable = false,
    timeout = PROBE_SECONDS,
  })
end

return OpenUI
