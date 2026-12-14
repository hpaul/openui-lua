--[[
Emulator-only loader for the OpenUI plugin's apps, with hot reload and
scenarios.

  - At start it opens the app OPENUI_APP (paper, the default; canvas; none:
    no app) through the plugin itself (hosts/koreader/openui.koplugin/main.lua,
    OpenUI.open), as Tools > OpenUI paper (or canvas) does on the device.
  - Once a second it looks at the .lua files under core/, adapters/ and
    hosts/; when one changed it closes the app and opens it again, loaded
    fresh. No emulator restart for app changes (patches need one).
  - OPENUI_SCENARIO=<file> plays a scenario (tools/koreader-emulator/
    scenarios/*.lua) through KOReader's own input paths: pen frames go to the
    stylus callback (as the pen's would), finger gestures to UIManager as
    Gesture events. Screenshots use KOReader's Screen:shot (its framebuffer,
    not the window), into OPENUI_SCENARIO_OUT (default: .local/scenarios/<name>/),
    with steps.log, the time of every step. A scenario file returns a list
    of steps, each { t = seconds after start, <one action> }:
        shot = "name"          Screen:shot to <out>/name.png
        pen = { {x, y}, ... }  a pen stroke along the corners, a frame every
                               PEN_FRAME s, every `step` px (default 6), then a lift
                               (eraser = true: with the pen's eraser end)
        drag = { {x, y}, ... } a finger along the corners as raw touch frames
                               through KOReader's own GestureDetector (touch,
                               pan, hold, release, swipe come from it): a frame
                               every `frame` s (default TOUCH_FRAME), every
                               `step` px (default 12), then a lift unless
                               `rest = true`; `still` s held before moving
        fn = function(app) ... end  called with the app's widget; what it
                               returns goes to steps.log
        reopen = true          the app is closed and opened again (what it saved
                               comes back)
        tap = {x, y}           a finger tap
        hold = {x, y}          a finger hold
        swipe = "east"         a finger swipe (east, west, north, south)
        sh = "command"         a shell command, in the background (its output
                               goes to <out>/sh.log)
        quit = true            KOReader quits
    pen, drag and tap may also be a function(app) that returns the corners when
    the step runs (a place that depends on the canvas).
    Scenarios run only here, never on the device. While one plays there is
    no hot reload.

The repository: OPENUI_REPO (run.sh sets it), else ~/source/openui-lua.
OPENUI_PLUGIN=<folder> opens the apps from another plugin folder, for
example an install staged by tools/kobo/install.sh into a scratch folder,
to check the device's layout (repo/ inside the plugin).
]]

local Device = require("device")
if not Device:isEmulator() then return end

local lfs = require("libs/libkoreader-lfs")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local time = require("ui/time")

local REPO = os.getenv("OPENUI_REPO") or (os.getenv("HOME") .. "/source/openui-lua")
local PLUGIN = os.getenv("OPENUI_PLUGIN") or (REPO .. "/hosts/koreader/openui.koplugin")
local APP = os.getenv("OPENUI_APP") or "paper"
local WATCH = { "core", "adapters", "hosts" }
local PEN_FRAME = 0.012 -- s between pen frames of a scenario stroke
local TOUCH_FRAME = 0.016 -- s between raw finger frames of a scenario drag

local OpenUI
local current

local function open()
  if APP == "none" then return end
  local ok, plugin = pcall(dofile, PLUGIN .. "/main.lua")
  if not ok then
    logger.warn("openui-reload: the plugin failed to load:", plugin)
    return
  end
  OpenUI = plugin
  if current and not current.closed then UIManager:close(current) end
  current = OpenUI.open({ path = PLUGIN }, APP)
  UIManager:setDirty(nil, "full")
  logger.info("openui-reload: app", APP, "(re)opened")
end

-- Hot reload ------------------------------------------------------------------------------

--- The newest modification time of the .lua files under the watched folders.
local function newest()
  local best = 0
  local function walk(dir)
    for entry in lfs.dir(dir) do
      if entry ~= "." and entry ~= ".." then
        local path = dir .. "/" .. entry
        local attr = lfs.attributes(path)
        if attr and attr.mode == "directory" then
          walk(path)
        elseif attr and entry:sub(-4) == ".lua" and attr.modification > best then
          best = attr.modification
        end
      end
    end
  end
  for _, d in ipairs(WATCH) do
    if lfs.attributes(REPO .. "/" .. d, "mode") == "directory" then walk(REPO .. "/" .. d) end
  end
  return best
end

local seen
local function poll()
  local t = newest()
  if seen and t ~= seen then open() end
  seen = t
  UIManager:scheduleIn(1, poll)
end

-- Scenarios ------------------------------------------------------------------------------------

local function scenario(file)
  local ok, steps = pcall(dofile, file)
  if not ok or type(steps) ~= "table" then
    logger.warn("openui-reload: scenario failed to load:", steps)
    return
  end
  local name = file:match("([^/]+)%.lua$") or "scenario"
  local out = os.getenv("OPENUI_SCENARIO_OUT") or (REPO .. "/.local/scenarios/" .. name)
  os.execute("mkdir -p '" .. out .. "'")
  local log = io.open(out .. "/steps.log", "w")
  local t0 = time.to_s(time.monotonic())
  local function note(...)
    local parts = {}
    for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
    local line = string.format("%7.2f %s", time.to_s(time.monotonic()) - t0, table.concat(parts, " "))
    logger.info("openui-scenario:", line)
    if log then log:write(line, "\n"); log:flush() end
  end
  local function gesture(ges, x, y, extra)
    local g = { ges = ges, pos = Geom:new{ x = x, y = y, w = 0, h = 0 }, time = time.now() }
    for k, v in pairs(extra or {}) do g[k] = v end
    UIManager:sendEvent(Event:new("Gesture", g))
  end
  local function path(corners, step)
    step = step or 6
    local pts = { { corners[1][1], corners[1][2] } }
    for k = 2, #corners do
      local a, b = corners[k - 1], corners[k]
      local dx, dy = b[1] - a[1], b[2] - a[2]
      local n = math.max(1, math.floor(math.sqrt(dx * dx + dy * dy) / step))
      for j = 1, n do pts[#pts + 1] = { a[1] + dx * j / n, a[2] + dy * j / n } end
    end
    return pts
  end
  -- eraser: the pen's eraser end (KOReader's latch, as the Kobo sets it).
  local function stroke(points, eraser)
    local input = Device.input
    local i = 0
    local function frame()
      i = i + 1
      local cb = input.stylus_callback
      if not cb then note("no stylus callback"); return end
      local p = points[math.min(i, #points)]
      input.stylus_eraser_active = eraser == true and i <= #points
      -- id -1 after the last point: the pen lifted.
      cb(input, { id = i <= #points and 0 or -1, x = p[1], y = p[2], tool = 1, timev = time.now() })
      if i <= #points then UIManager:scheduleIn(PEN_FRAME, frame) end
    end
    frame()
  end
  -- Raw finger frames (Linux input events) through Input:handleTouchEv, so
  -- the GestureDetector makes the gestures, as on the device.
  local EV_SYN, EV_ABS, SYN_REPORT = 0, 3, 0
  local ABS_MT_SLOT, ABS_MT_TOOL_TYPE, ABS_MT_POSITION_X, ABS_MT_POSITION_Y, ABS_MT_TRACKING_ID = 0x2f, 0x37, 0x35, 0x36, 0x39
  local tracking = 100
  local function touch_frame(id, x, y, tv)
    local input = Device.input
    local sec, usec = time.split_s_us(tv or time.now())
    local function ev(ty, code, value)
      return input:handleTouchEv({ type = ty, code = code, value = value, time = { sec = sec, usec = usec } })
    end
    ev(EV_ABS, ABS_MT_SLOT, 0)
    if id then
      ev(EV_ABS, ABS_MT_TRACKING_ID, id)
      if id >= 0 then ev(EV_ABS, ABS_MT_TOOL_TYPE, 0) end
    end
    ev(EV_ABS, ABS_MT_POSITION_X, math.floor(x + 0.5))
    ev(EV_ABS, ABS_MT_POSITION_Y, math.floor(y + 0.5))
    for _, g in ipairs(ev(EV_SYN, SYN_REPORT, 0) or {}) do UIManager:sendEvent(g) end
  end
  -- Frames are stamped with their planned times (touch at t0, then one per
  -- `frame` s after `still`), and every frame whose time has come is sent
  -- at once: KOReader's input loop does not run UIManager's tasks while a
  -- gesture timer (the hold) waits and no input arrives, which a real
  -- finger's frames would break; so frames held up behind that wait arrive
  -- together, in order, with the times a real finger would have given them.
  local function drag(s)
    local points = path(s.drag, s.step or 12)
    local dt = s.frame or TOUCH_FRAME
    local still = s.still or 0
    tracking = tracking + 1
    local id = tracking
    local i, t0 = 0, nil
    local function planned(k) return t0 + time.s(still) + time.s((k - 1) * dt) end
    local function frame()
      if i == 0 then
        i = 1
        t0 = time.now()
        local p = points[1]
        touch_frame(id, p[1], p[2], t0)
        UIManager:scheduleIn(still > 0 and still or dt, frame)
        return
      end
      local now = time.now()
      repeat
        i = i + 1
        local p = points[math.min(i, #points)]
        local tv = math.min(planned(i), now)
        if i <= #points then
          touch_frame(nil, p[1], p[2], tv)
        elseif not s.rest then
          touch_frame(-1, p[1], p[2], tv)
        end
      until i > #points or planned(i + 1) > now
      if i <= #points then UIManager:scheduleIn(dt, frame) end
    end
    frame()
  end
  local function run(s)
    local key = (type(s.drag) == "function" and "drag") or (type(s.pen) == "function" and "pen")
      or (type(s.tap) == "function" and "tap") or nil
    if key then
      local ok, corners = pcall(s[key], current)
      if not ok or type(corners) ~= "table" or #corners == 0 then
        note(key, s.label or "", "ERROR", tostring(corners))
        return
      end
      local copy = {}
      for k, v in pairs(s) do copy[k] = v end
      copy[key] = corners
      s = copy
    end
    if s.drag then
      note("drag", s.label or "", #s.drag, "corners")
      drag(s)
    elseif s.fn then
      local ok, res = pcall(s.fn, current)
      note("fn", s.label or "", ok and tostring(res) or ("ERROR " .. tostring(res)))
    elseif s.reopen then
      note("reopen")
      open()
    elseif s.shot then
      local f = out .. "/" .. s.shot .. ".png"
      Device.screen:shot(f)
      note("shot", f)
    elseif s.pen then
      note(s.eraser and "eraser" or "pen", s.label or "", #s.pen, "corners")
      stroke(path(s.pen, s.step), s.eraser)
    elseif s.tap then
      note("tap", s.tap[1], s.tap[2])
      gesture("tap", s.tap[1], s.tap[2])
    elseif s.hold then
      note("hold", s.hold[1], s.hold[2])
      gesture("hold", s.hold[1], s.hold[2])
    elseif s.swipe then
      note("swipe", s.swipe)
      gesture("swipe", 600, 800, { direction = s.swipe, distance = 400 })
    elseif s.sh then
      note("sh", s.sh)
      os.execute("(" .. s.sh .. ") >>'" .. out .. "/sh.log' 2>&1 &")
    elseif s.quit then
      note("quit")
      if log then log:close() end
      UIManager:quit()
    end
  end
  for _, s in ipairs(steps) do UIManager:scheduleIn(s.t, function() run(s) end) end
  note("scenario", file, #steps, "steps, out", out)
end

UIManager:nextTick(function()
  open()
  local file = os.getenv("OPENUI_SCENARIO")
  if file and file ~= "" then
    -- No hot reload while a scenario plays: an edit elsewhere in the
    -- repository would reopen the app halfway through.
    scenario(file)
  else
    poll()
  end
end)
logger.info("openui-reload: loader on, app", APP, "watching", REPO)
