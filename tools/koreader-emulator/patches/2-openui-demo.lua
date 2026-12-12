--[[
Emulator-only loader for the OpenUI demo screen, with hot reload: it checks
the demo file (tools/koreader-emulator/demo/hand.lua) once a second and, when the file changes, closes the old
demo and shows the new one. No emulator restart needed for demo changes.
Turn it off with OPENUI_DEMO=0.
]]

local Device = require("device")
if not Device:isEmulator() then return end
if os.getenv("OPENUI_DEMO") == "0" then return end

local lfs = require("libs/libkoreader-lfs")
local UIManager = require("ui/uimanager")
local logger = require("logger")

-- Which demo to show: OPENUI_DEMO_FILE, or the hand-drawn demo in this repo.
local IMPL = os.getenv("OPENUI_DEMO_FILE")
    or (os.getenv("HOME") .. "/source/openui-lua/tools/koreader-emulator/demo/hand.lua")
local current, last_mtime

local function reload()
    local ok, mod = pcall(dofile, IMPL)
    if not ok or type(mod) ~= "table" then
        logger.warn("openui-demo: reload failed, keeping the old demo:", mod)
        return
    end
    local ok2, widget = pcall(mod.new)
    if not ok2 then
        logger.warn("openui-demo: building the demo failed:", widget)
        return
    end
    if current then UIManager:close(current) end
    current = widget
    UIManager:show(widget)
    UIManager:setDirty(nil, "full")
    logger.info("openui-demo: demo (re)loaded")
end

local function poll()
    local mtime = lfs.attributes(IMPL, "modification")
    if mtime and mtime ~= last_mtime then
        last_mtime = mtime
        reload()
    end
    UIManager:scheduleIn(1, poll)
end

UIManager:nextTick(poll)
logger.info("openui-demo: loader on, watching", IMPL)
