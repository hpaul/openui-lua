-- Checks the canvas options and the palm fix of hosts/koreader/pen.lua (the
-- pen on KOReader) without KOReader: stubs for the device, the screen and
-- the bitmaps, fake time and scheduler (tests/fake_koreader.lua), the real
-- recognizer (adapters/eink/pen.lua). Stylus slots go to Pen:onSlot as
-- Input:routeStylusEvents hands them over.
--
--   - palm (plan §4.4 point 2): a contact with tool 2 or 3 and no eraser or
--     side-button latch never erases or draws; its gesture contact is
--     dropped; the pen counts as near; frames of another slot while the pen
--     is down are ignored; the eraser with its latch still erases;
--   - origin: the pen's coordinates are the card's (opts.origin), screen
--     coordinates go to before_down and on_tip;
--   - takeStroke: the stroke in progress is dropped and nothing more is
--     drawn until the pen lifts (a card lifted by the pen tip);
--   - sink: kept free ink goes to the host, not to the pen's own list;
--   - paint_kept = false: paintTo draws only ink not decided yet.
--
-- Usage: luajit tests/canvas_pen.lua   or   lua tests/canvas_pen.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/canvas_lib.lua")
package.path = L.ROOT .. "/hosts/?.lua;" .. L.ROOT .. "/tests/?.lua;" .. package.path

local K = require("fake_koreader").install()
local painted = 0
package.preload["ffi/blitbuffer"] = function()
  return { TYPE_BB8 = 8, COLOR_WHITE = 0xFF, new = function() return { paintRect = function() end, free = function() end } end }
end
package.preload["datastorage"] = function() return { getDataDir = function() return "/tmp" end } end
package.preload["logger"] = function() return { info = function() end, dbg = function() end, warn = function() end } end
package.preload["ui/geometry"] = function()
  return { new = function(_, t) return t end }
end
local screen = { DEVICE_ROTATED_UPRIGHT = 0, getTouchRotation = function() return 0 end,
  bb = { paintRect = function() painted = painted + 1 end } }
package.preload["device"] = function() return { screen = screen, input = nil } end
-- paint.stroke counts what the pen draws.
local strokes_drawn = 0
local P = require("koreader.paint")
P.stroke = function() strokes_drawn = strokes_drawn + 1 end
P.INK = 0

local kpen = require("koreader.pen")

local T = L.suite("canvas_pen")
local ok = T.ok

-- A fake KOReader Input with a gesture detector that records drops.
local function new_input()
  local dropped = {}
  local gd = { contacts = {} }
  function gd:getContact(slot) return self.contacts[slot] end
  function gd:dropContact(c) dropped[#dropped + 1] = c; self.contacts[c.slot] = nil end
  local input = { gesture_detector = gd, dropped = dropped }
  function input:registerStylusCallback(cb) self.stylus_callback = cb end
  function input:unregisterStylusCallback() self.stylus_callback = nil end
  return input
end

local function make(o)
  o = o or {}
  local log = { actions = {}, downs = {}, tips = {}, sunk = {} }
  local widget = { dimen = { x = 0, y = 0, w = 1264, h = 1680 } }
  local opts = {
    widget = widget,
    items = function() return {} end,
    boxes = function() return {} end,
    on_action = function(a, g) log.actions[#log.actions + 1] = { a = a, g = g } end,
    keep = function() return true end,
    origin = o.origin,
    before_down = function(x, y, mode) log.downs[#log.downs + 1] = { x = x, y = y, mode = mode } end,
    on_tip = function(phase, x, y, mode) log.tips[#log.tips + 1] = { phase = phase, x = x, y = y, mode = mode } end,
    paint_kept = o.paint_kept,
  }
  if o.sink then opts.sink = function(strokes) for _, s in ipairs(strokes) do log.sunk[#log.sunk + 1] = s end end end
  local p = kpen.new(opts)
  local input = new_input()
  package.loaded["device"].input = input
  p:start()
  return p, input, log
end

local function frame(p, input, slot, id, x, y, tool)
  K.t = K.t + 0.012
  return p:onSlot(input, { slot = slot, id = id, x = x, y = y, tool = tool or 1, timev = K.t })
end

local function stroke(p, input, pts, tool, slot)
  for _, q in ipairs(pts) do frame(p, input, slot or 0, 0, q[1], q[2], tool) end
  frame(p, input, slot or 0, -1, pts[#pts][1], pts[#pts][2], tool)
end

local function line(x0, y0, x1, y1, n)
  local out = {}
  for i = 0, n do out[#out + 1] = { x0 + (x1 - x0) * i / n, y0 + (y1 - y0) * i / n } end
  return out
end

do -- a palm flagged as tool 2 (MT_TOOL_PALM == the eraser's value)
  local p, input, log = make()
  input.gesture_detector.contacts[3] = { slot = 3 }
  local taken = frame(p, input, 3, 7, 500, 900, 2)
  ok("palm: kept away from gesture detection", taken == true)
  ok("palm: its gesture contact is dropped", #input.dropped == 1 and input.dropped[1].slot == 3)
  ok("palm: no pen down, no erase", p.down == nil and #log.downs == 0 and #log.tips == 0)
  for i = 1, 5 do frame(p, input, 3, 7, 500 + i * 20, 900, 2) end
  ok("palm: never draws or erases", p.down == nil and #p.group == 0 and #log.actions == 0)
  ok("palm: the pen counts as near (fingers are a hand)", p:near() == true)
  K.advance(1.5)
  ok("palm: near ends PALM_WINDOW after it", p:near() == false)
  ok("palm rule: tool 3 without the button is a palm too", kpen.palm(3, false, false, false))
  ok("palm rule: tool 2 with the eraser latch is the eraser", not kpen.palm(2, true, false, false))
  ok("palm rule: the pen's own contact is not", not kpen.palm(2, false, false, true))
  ok("palm rule: the pen tip (tool 1) is not", not kpen.palm(1, false, false, false))
end

do -- the eraser with its latch still erases; another slot while the pen is down is ignored
  local p, input = make()
  input.stylus_eraser_active = true
  frame(p, input, 0, 0, 100, 100, 2)
  ok("eraser latch: erase mode", p.down == "erase")
  frame(p, input, 0, -1, 100, 100, 2)
  input.stylus_eraser_active = false
  frame(p, input, 0, 0, 100, 100, 1)
  ok("pen tip: ink mode", p.down == "ink")
  input.gesture_detector.contacts[4] = { slot = 4 }
  frame(p, input, 4, 9, 800, 800, 2)
  frame(p, input, 4, 9, 820, 800, 1)
  ok("another slot while down: ignored, the palm's contact dropped", p.down == "ink" and #p.stroke == 1
    and #input.dropped == 1)
  frame(p, input, 0, -1, 100, 100, 1)
end

do -- origin: card coordinates; screen coordinates for the host
  local p, input, log = make({ origin = function() return 300, 400 end })
  stroke(p, input, line(350, 450, 450, 470, 10))
  ok("before_down gets the screen point and the mode", log.downs[1] and log.downs[1].x == 350 and log.downs[1].y == 450
    and log.downs[1].mode == "ink")
  local first = p.group[1] and p.group[1][1]
  ok("the stroke is in card coordinates", first and first.x == 50 and first.y == 50, first and (first.x .. "," .. first.y))
  local phases = {}
  for _, e in ipairs(log.tips) do phases[#phases + 1] = e.phase end
  ok("on_tip sees down, moves, up in screen coordinates", phases[1] == "down" and phases[#phases] == "up"
    and log.tips[1].x == 350 and log.tips[#log.tips].x == 450, table.concat(phases, ","))
end

do -- takeStroke: a card lifted by the pen tip
  local p, input, log = make()
  frame(p, input, 0, 0, 100, 100)
  frame(p, input, 0, 0, 110, 100)
  local before = strokes_drawn
  p:takeStroke()
  ok("takeStroke: the stroke is dropped, the pen holds", p.down == "held" and #p.group == 0)
  for i = 1, 10 do frame(p, input, 0, 0, 110 + i * 10, 100) end
  ok("takeStroke: nothing more is drawn", strokes_drawn == before)
  ok("takeStroke: on_tip still sees the moves (the drag)", log.tips[#log.tips].phase == "move")
  frame(p, input, 0, -1, 210, 100)
  ok("takeStroke: the lift ends it", p.down == nil and log.tips[#log.tips].phase == "up")
  K.advance(2)
  ok("takeStroke: no action for the dropped stroke", #log.actions == 0)
end

do -- sink and paint_kept
  local p, input, log = make({ sink = true, paint_kept = false })
  stroke(p, input, line(100, 100, 300, 140, 20))
  K.advance(3)
  ok("sink: kept writing goes to the host", #log.sunk == 1 and #p.free == 0 and log.actions[1]
    and log.actions[1].a and log.actions[1].a.kind == "keep", #log.sunk)
  local p2, input2 = make({ paint_kept = false })
  stroke(p2, input2, line(100, 100, 300, 140, 20))
  K.advance(3)
  ok("without sink: kept in the pen", #p2.free == 1)
  strokes_drawn = 0
  p2:paintTo({ paintRect = function() end }, 0, 0)
  ok("paint_kept = false: kept ink is not drawn by the pen", strokes_drawn == 0)
  frame(p2, input2, 0, 0, 500, 500)
  frame(p2, input2, 0, 0, 520, 510)
  strokes_drawn = 0
  p2:paintTo({ paintRect = function() end }, 0, 0)
  ok("paint_kept = false: ink not decided yet is drawn", strokes_drawn > 0)
end

T.done()
