--[[
OpenUI canvas tilted cards (plan §19, phase P9) end to end, on a 1264x1680
screen, on a fresh canvas of the fixture pages. Run it with
scenario.sh canvas-tilt (SCENARIO_PORT=8794).

Four cards in view are tilted (small angles like a model's `rotate` hint,
and one at 37 degrees, as the user's rotate handle allows) and moved off
the cards they would cover (eink.canvas.place unstack). The view is then
panned across them and back; after each pan app:check() must report 0
pixels between the view and a fresh compose, and between the screen and
the view. Then the rotate handle by real touch frames: a finger held on a
tilted card picks it up (the turned outline and the knob show), a finger
on the knob turns it by an arc round its centre, and a double tap puts it
down. Last, one card is turned in steps as the knob turns it, timing each
new turned bitmap (one openui_clay.rotate call, no layout).
]]
local here = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or "."
local H = dofile(here .. "/lib/steps.lua")
local S = require("eink.canvas.scene")
local C = require("eink.canvas.camera")
local G = require("eink.canvas.geom")
local P = require("eink.canvas.place")
local Tl = require("eink.canvas.tilt")
local time = require("ui/time")

local ANGLES = { 6, -10, 15, 37 }
local KNOB_PAN = 300 -- px the content moves down while a card is selected
local tilted = {}

local check = H.check

local function setup(app)
  local scene = app.store.scene
  local view = C.view(app.cam)
  local ids = {}
  for _, c in ipairs(S.query(scene, view)) do
    -- cards whose top left shows (the fixture cards can be taller than the view)
    if G.contains(view, c.pb.x, c.pb.y) and #ids < #ANGLES then ids[#ids + 1] = c.id end
  end
  local out = {}
  for i, id in ipairs(ids) do
    S.rotate(scene, id, ANGLES[i])
    local nx, ny = P.unstack(scene, { id }, { view = view })
    if nx ~= 0 or ny ~= 0 then S.shift(scene, { id }, nx, ny) end
    tilted[#tilted + 1] = id
    local c = S.get(scene, id)
    out[#out + 1] = string.format("%s %+g deg at %d,%d (paint box %dx%d)", id, c.rot, c.x, c.y, c.pb.w, c.pb.h)
  end
  app.store:changed(nil)
  app.viewer:recompose()
  app:dirty("full")
  return "tilted: " .. table.concat(out, "; ")
end

local function stats(app)
  local s = app.cache:stats()
  local errs = {}
  for _, id in ipairs(tilted) do
    local why = app.cache:tiltError(id)
    if why then errs[#errs + 1] = id .. ": " .. why end
  end
  return string.format("cache: %d bitmaps, %d turned, %d turns failed%s", s.count, s.tilts, s.tilt_failed,
    #errs > 0 and (" (" .. table.concat(errs, "; ") .. ")") or "")
end

-- The card the handle steps use, and screen points on it.
local function handled(app) return S.get(app.store.scene, tilted[1]) end
local function screen(app, x, y)
  local sx, sy = C.to_screen(app.cam, x, y)
  return math.floor(sx + 0.5), math.floor(sy + 0.5)
end

-- Its top edge and knob into view.
local function show_top(app)
  app.viewer:panBy(0, KNOB_PAN)
  return string.format("camera %d,%d", app.cam.x, app.cam.y)
end

-- A held finger on the card, below its top edge: it is picked up.
local function hold_point(app)
  local c = handled(app)
  local x, y = screen(app, G.to_canvas(c, c.w / 2, 200))
  return { { x, y }, { x, y } }
end

-- A finger on the knob, round the card's centre by DEG degrees clockwise.
local TURN_DEG = 24
local function knob_arc(app)
  local c = handled(app)
  local d = app.viewer.drag
  local dx, dy = d and d.dx or 0, d and d.dy or 0
  local kx, ky = Tl.knob(c)
  local f = G.frame(c)
  local pts = {}
  for k = 0, 6 do
    local a = math.rad(TURN_DEG * k / 6)
    local rx, ry = kx - f.cx, ky - f.cy
    pts[#pts + 1] = { screen(app, f.cx + dx + rx * math.cos(a) - ry * math.sin(a), f.cy + dy + rx * math.sin(a) + ry * math.cos(a)) }
  end
  return pts
end

local function state(app)
  local c = handled(app)
  return string.format("%s: %+g deg, carried %s, selected %s", c.id, c.rot, tostring(app.viewer:carrying()),
    tostring(app.viewer.selected))
end

-- Where the double tap goes (anywhere in the view puts a carried card down).
local DOUBLE_AT = { 640, 1500 }

-- Turns one card in steps of 7 degrees, as the knob would: each step makes a
-- new turned bitmap from the cached upright one.
local function turn_steps(app)
  local id = tilted[1]
  local c = id and S.get(app.store.scene, id)
  if not c then return "no tilted card" end
  if not app.cache:get(c) then app.cache:render(c) end
  local ms = {}
  for k = 1, 8 do
    S.rotate(app.store.scene, id, c.rot + 7)
    local t0 = time.now()
    local bb, turned = app.cache:get(c)
    ms[#ms + 1] = string.format("%.1f", time.to_ms(time.since(t0)))
    if not turned then return "step " .. k .. ": not turned (" .. tostring(app.cache:tiltError(id)) .. ")" end
  end
  local nx, ny = P.unstack(app.store.scene, { id }, { view = C.view(app.cam) })
  if nx ~= 0 or ny ~= 0 then S.shift(app.store.scene, { id }, nx, ny) end
  app.store:changed(nil)
  app.viewer:recompose()
  app:dirty("full")
  return string.format("turned %s to %+g deg in 8 steps; new turned bitmap %dx%d: %s ms", id, c.rot,
    c.pb.w, c.pb.h, table.concat(ms, " "))
end

local pans = {
  { label = "up", drag = { { 640, 1400 }, { 640, 700 } } },
  { label = "left", drag = { { 1100, 900 }, { 400, 900 } } },
  { label = "down-right", drag = { { 300, 500 }, { 1000, 1300 } } },
}

local steps = {
  { t = 6, fn = setup, label = "tilt four cards" },
  { t = 10, fn = check, label = "tilted" },
  { t = 10.5, fn = stats },
  { t = 11, shot = "01-tilted" },
}
local t = 12
for i, p in ipairs(pans) do
  steps[#steps + 1] = { t = t, drag = p.drag, frame = 0.016, label = p.label }
  steps[#steps + 1] = { t = t + 4, fn = check, label = "after " .. p.label }
  steps[#steps + 1] = { t = t + 5, shot = string.format("%02d-%s", i + 1, p.label) }
  t = t + 6
end
for i = #pans, 1, -1 do
  local back = {}
  for k = #pans[i].drag, 1, -1 do back[#back + 1] = pans[i].drag[k] end
  steps[#steps + 1] = { t = t, drag = back, frame = 0.016, label = "undo " .. pans[i].label }
  t = t + 4
end
steps[#steps + 1] = { t = t, fn = check, label = "back" }
steps[#steps + 1] = { t = t + 0.5, shot = "05-back" }
steps[#steps + 1] = { t = t + 1, fn = show_top, label = "the card's top edge into view" }
steps[#steps + 1] = { t = t + 4, drag = hold_point, still = 0.8, frame = 0.02, label = "hold on the tilted card" }
steps[#steps + 1] = { t = t + 7, fn = state }
steps[#steps + 1] = { t = t + 7.5, fn = check, label = "carried, knob shown" }
steps[#steps + 1] = { t = t + 8, shot = "06-carried-knob" }
steps[#steps + 1] = { t = t + 9, drag = knob_arc, frame = 0.03, label = "finger on the knob, an arc" }
steps[#steps + 1] = { t = t + 13, fn = state }
steps[#steps + 1] = { t = t + 13.5, fn = check, label = "turned by the knob" }
steps[#steps + 1] = { t = t + 14, shot = "07-knob-turned" }
steps[#steps + 1] = { t = t + 15, tap = DOUBLE_AT, label = "double tap: put down" }
steps[#steps + 1] = { t = t + 15.2, tap = DOUBLE_AT }
steps[#steps + 1] = { t = t + 18, fn = state }
steps[#steps + 1] = { t = t + 18.5, fn = check, label = "dropped" }
steps[#steps + 1] = { t = t + 19, shot = "08-dropped" }
steps[#steps + 1] = { t = t + 19.5, fn = function(app) app.viewer:panBy(0, -KNOB_PAN); return "camera back" end }
steps[#steps + 1] = { t = t + 22, fn = turn_steps }
steps[#steps + 1] = { t = t + 26, fn = check, label = "after the turn" }
steps[#steps + 1] = { t = t + 26.5, fn = stats }
steps[#steps + 1] = { t = t + 27, shot = "09-turned" }
steps[#steps + 1] = { t = t + 28, quit = true }
return steps
