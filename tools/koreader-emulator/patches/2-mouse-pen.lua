--[[
Emulator-only: the right mouse button (KOReader's slot 1) draws as the pen.
One event adjust hook marks that slot as a pen tool (1), so KOReader routes
it to the stylus callback (hosts/koreader/pen.lua). Turn it off with
OPENUI_MOUSE_PEN=0.
]]

local Device = require("device")
if not Device:isEmulator() then return end
if os.getenv("OPENUI_MOUSE_PEN") == "0" then return end

local logger = require("logger")

local input = Device.input
if not input or input.openui_mouse_pen or type(input.registerEventAdjustHook) ~= "function" then return end
input.openui_mouse_pen = true
local EV_ABS, ABS_MT_SLOT, ABS_MT_POSITION_X = 3, 0x2f, 0x35
local slot_now
input:registerEventAdjustHook(function(this, ev)
  if ev.type ~= EV_ABS then return end
  if ev.code == ABS_MT_SLOT then
    slot_now = ev.value
  elseif ev.code == ABS_MT_POSITION_X and slot_now == 1 then
    local slot = this.ev_slots and this.ev_slots[1]
    if slot then slot.tool = 1 end
  end
end)
logger.info("mouse-pen: the right mouse button draws as the pen")
