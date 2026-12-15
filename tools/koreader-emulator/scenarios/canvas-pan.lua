--[[
OpenUI canvas (phase P3, the pan viewer) end to end, on a 1264x1680 screen,
on a fresh canvas of 30 fixture pages (tests/fixtures/pages, in columns).
Run it with scenario.sh canvas-pan.

Fingers go in as raw touch frames through KOReader's GestureDetector (the
drag step), so touch, pan, hold, swipe and the releases come from KOReader
itself. After each pan has settled, app:check() compares the screen with
the view bitmap and the view bitmap with a fresh compose of the same camera
(seams or leftovers would differ) and logs the pixel counts. The pans are
then undone in reverse order, and the view must equal the first one.
Every refresh call to the framebuffer is logged (A2 frames and settles go
straight to the framebuffer, not through UIManager) through its public
methods (refreshA2, refreshFast, ...; their ...Imp versions call each other
in the emulator, so they are not counted): the report gives the count per
mode, the closest two A2 frames (the planner keeps them PAN_FRAME_MS apart),
and whether every A2 frame stayed inside the canvas view on whole 16 px
rows (it must never touch the header or the status line).

  OPENUI_CANVAS_SETTLE=ui scenario.sh canvas-pan   the same with the ui settle
]]
local here = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or "."
local H = dofile(here .. "/lib/steps.lua")
local Device = require("device")
local Screen = Device.screen

local time = require("ui/time")
local counts, start_view, start_cam = {}, nil, nil
local HELD -- the corners of the held-still pan, set when it runs
local a2 = { n = 0, gap = nil, last = nil, outside = 0, unaligned = 0 }
local vrect
local function count_refreshes(app)
  vrect = app.vrect
  for _, name in ipairs({ "refreshA2", "refreshFast", "refreshUI", "refreshPartial", "refreshFlashUI", "refreshFull",
    "refreshFlashPartial", "refreshNoMergePartial", "refreshNoMergeUI" }) do
    local orig = Screen[name]
    Screen[name] = function(self, x, y, w, h, ...)
      counts[name] = (counts[name] or 0) + 1
      if name == "refreshA2" then
        local t = time.to_ms(time.now())
        if a2.last and (not a2.gap or t - a2.last < a2.gap) then a2.gap = t - a2.last end
        a2.last, a2.n = t, a2.n + 1
        local v = vrect
        if y < v.y or y + h > v.y + v.h or x < v.x or x + w > v.x + v.w then a2.outside = a2.outside + 1 end
        if y % 16 ~= 0 or h % 16 ~= 0 then a2.unaligned = a2.unaligned + 1 end
      end
      return orig(self, x, y, w, h, ...)
    end
  end
  return string.format("counting framebuffer refreshes; view %d,%d %dx%d", vrect.x, vrect.y, vrect.w, vrect.h)
end
local function report()
  local t = {}
  for k, v in pairs(counts) do t[#t + 1] = k .. "=" .. v end
  table.sort(t)
  return string.format("framebuffer refreshes: %s; A2 frames %d, closest two %.0f ms apart, %d outside the view, "
    .. "%d not on 16 px rows", table.concat(t, " "), a2.n, a2.gap or -1, a2.outside, a2.unaligned)
end
local check = H.check
local function remember(app)
  start_view = app.view.bb:copy()
  start_cam = { x = app.cam.x, y = app.cam.y }
  return string.format("start camera %d,%d, %d cards, settle %s", app.cam.x, app.cam.y, #app.store.scene.cards,
    app.viewer.settle)
end
local function same_as_start(app)
  local a, b = app.view.bb, start_view
  local n = 0
  for y = 0, a:getHeight() - 1 do
    for x = 0, a:getWidth() - 1 do
      local p, q = a:getPixel(x, y):getColorRGB32(), b:getPixel(x, y):getColorRGB32()
      if p.r ~= q.r or p.g ~= q.g or p.b ~= q.b then n = n + 1 end
    end
  end
  return string.format("back at start: camera %d,%d (start %d,%d); view vs the first view: %d pixels differ",
    app.cam.x, app.cam.y, start_cam.x, start_cam.y, n)
end

-- Each pan, then its reverse at the end.
local pans = {
  { label = "up", drag = { { 640, 1400 }, { 640, 500 } }, frame = 0.016 },
  { label = "left", drag = { { 1100, 900 }, { 250, 900 } }, frame = 0.016 },
  { label = "up-left, long and wandering", drag = { { 1000, 1450 }, { 800, 1000 }, { 400, 700 }, { 300, 300 } }, frame = 0.02 },
  { label = "fast swipe (under 900 ms)", drag = { { 900, 1300 }, { 500, 700 } }, frame = 0.01, step = 30 },
  -- Since P4 a finger held still on a card selects it (and then drags it),
  -- so the hold starts on empty canvas: found when the step runs, kept for its undo.
  { label = "held still first on empty canvas, then a pan (hold, hold_pan)", still = 0.7,
    drag = function(app)
      local v = app.vrect
      for y = v.y + 60, v.y + 400, 20 do
        for x = v.x + 60, v.x + v.w - 60, 20 do
          if not app:cardAt(x, y) then
            HELD = { { x, y }, { x, y + 700 } }
            return HELD
          end
        end
      end
      HELD = { { 700, 600 }, { 700, 1300 } }
      return HELD
    end },
}
local steps = {
  { t = 6, fn = count_refreshes },
  { t = 6.5, fn = remember, label = "first view" },
  { t = 7, fn = check, label = "first view" },
  { t = 9, shot = "01-open" },
}
local t = 10
for i, p in ipairs(pans) do
  steps[#steps + 1] = { t = t, drag = p.drag, frame = p.frame, step = p.step, still = p.still, label = p.label }
  steps[#steps + 1] = { t = t + 4, fn = check, label = "after " .. p.label }
  steps[#steps + 1] = { t = t + 5, shot = string.format("%02d-%s", i + 1, p.label:match("^%S+")) }
  t = t + 6
end
-- A long trip down the canvas, a screen at a time (cards scroll in that were
-- never drawn: outlines first, drawn when nothing moves), then back up.
local trip = {}
for k = 1, 4 do
  trip[#trip + 1] = { t = t, drag = { { 640, 1450 }, { 640, 350 } }, frame = 0.016, label = "trip down " .. k }
  trip[#trip + 1] = { t = t + 4, fn = check, label = "after trip down " .. k }
  t = t + 5
end
trip[#trip + 1] = { t = t - 0.5, shot = "06b-trip-far" }
for k = 1, 4 do
  trip[#trip + 1] = { t = t, drag = { { 640, 350 }, { 640, 1450 } }, frame = 0.016, label = "trip up " .. k }
  trip[#trip + 1] = { t = t + 4, fn = check, label = "after trip up " .. k }
  t = t + 5
end
for _, s in ipairs(trip) do steps[#steps + 1] = s end
-- A palm: a finger lands while the pen writes; nothing pans.
steps[#steps + 1] = { t = t, fn = function(app) return string.format("before the palm: camera %d,%d", app.cam.x, app.cam.y) end }
steps[#steps + 1] = { t = t + 0.2, pen = { { 200, 400 }, { 600, 420 }, { 200, 440 }, { 600, 460 }, { 200, 480 }, { 600, 500 } }, step = 20, label = "pen writing (about 1.5 s)" }
steps[#steps + 1] = { t = t + 0.4, drag = { { 900, 1300 }, { 900, 600 } }, label = "palm while the pen writes" }
steps[#steps + 1] = { t = t + 5, fn = function(app) return string.format("after the palm: camera %d,%d", app.cam.x, app.cam.y) end }
steps[#steps + 1] = { t = t + 5.5, fn = check, label = "after the palm" }
t = t + 7
-- The page buttons.
steps[#steps + 1] = { t = t, fn = function(app) app:onCanvasDown(); return "page button down" end }
steps[#steps + 1] = { t = t + 3, fn = check, label = "after page down" }
steps[#steps + 1] = { t = t + 3.5, shot = "07-page-down" }
steps[#steps + 1] = { t = t + 4, fn = function(app) app:onCanvasUp(); return "page button up" end }
steps[#steps + 1] = { t = t + 7, fn = check, label = "after page up" }
t = t + 8
-- Every pan undone, in reverse order: the view must equal the first one
-- (the same cards, drawn from the cache or drawn again, at the same place).
for i = #pans, 1, -1 do
  local p = pans[i]
  local back = {}
  if type(p.drag) == "function" then
    back = function()
      local r = {}
      for k = #HELD, 1, -1 do r[#r + 1] = HELD[k] end
      return r
    end
  else
    for k = #p.drag, 1, -1 do back[#back + 1] = p.drag[k] end
  end
  steps[#steps + 1] = { t = t, drag = back, frame = p.frame, step = p.step, still = p.still, label = "undo " .. p.label }
  t = t + 4
end
steps[#steps + 1] = { t = t + 1, fn = check, label = "back at start" }
steps[#steps + 1] = { t = t + 1.5, fn = same_as_start }
steps[#steps + 1] = { t = t + 2, shot = "08-back-at-start" }
steps[#steps + 1] = { t = t + 2.5, fn = report }
t = t + 3
-- Close and open again: the camera and the canvas come back. (Last, because
-- the reopen loads the modules fresh: a layout change made meanwhile in the
-- repository would show in the cards drawn after it.)
steps[#steps + 1] = { t = t, fn = function(app) return string.format("before reopen: camera %d,%d", app.cam.x, app.cam.y) end }
steps[#steps + 1] = { t = t + 0.5, reopen = true }
steps[#steps + 1] = { t = t + 6, fn = function(app)
  return string.format("after reopen: camera %d,%d, %d cards", app.cam.x, app.cam.y, #app.store.scene.cards)
end }
steps[#steps + 1] = { t = t + 6.5, fn = check, label = "after reopen" }
steps[#steps + 1] = { t = t + 7, shot = "09-reopened" }
steps[#steps + 1] = { t = t + 8, quit = true }
return steps
