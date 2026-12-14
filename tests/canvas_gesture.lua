-- Checks for the canvas gesture state machine (adapters/eink/canvas/gesture.lua):
-- the rows of plan §4.3 under decisions D3 (one-finger pan only), D4 (pen-tip
-- long press) and D15 (linked cards), with a fake clock; palm cases; and a
-- property test on random event streams: never two lifted cards, never a
-- drag without a lift, never a pan during a lift, every pan closed.
--
-- Usage: luajit tests/canvas_gesture.lua   or   lua tests/canvas_gesture.lua

local function script_dir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return path:match("^(.*)/[^/]*$") or "."
end
package.path = script_dir() .. "/?.lua;" .. package.path

local L = require("canvas_lib")
local Gs = require("eink.canvas.gesture")

local S = L.suite("canvas_gesture")
local ok = S.ok
local T = Gs.T

local VIEW = { x = 0, y = 0, w = 1264, h = 1600 }

-- A fake canvas: card A at (100..700, 100..500) with a field at (150..650,
-- 300..380); card B at (800..1200, 900..1300), answer card A2 linked to A.
local function ctx(over)
  local c = {
    near = false, ink_t = nil,
    carrying = nil, -- the card the host shows carried (its hit part is then "carried")
    hit = nil,
  }
  c.hit = function(x, y)
      -- the selected card's rotate handle, above A's top edge (the host checks the selection)
      if x >= 380 and x <= 420 and y >= 40 and y <= 80 then return "A", "turn" end
      if x >= 100 and x <= 700 and y >= 100 and y <= 500 then
        if x >= 680 and y <= 120 then return "A", "delete" end
        if c.carrying == "A" then return "A", "carried" end
        return "A"
      end
      if x >= 800 and x <= 1200 and y >= 900 and y <= 1300 then return "B" end
      return nil
    end
  local more = {
    in_field = function(id, x, y) return id == "A" and x >= 150 and x <= 650 and y >= 300 and y <= 380 end,
    linked = function(id) if id == "A" then return { "A2" } end return {} end,
  }
  for k, v in pairs(more) do c[k] = v end
  c.recent_ink_t = function() return c.ink_t end
  c.pen_near = function() return c.near end
  for k, v in pairs(over or {}) do c[k] = v end
  return c
end

local function kinds(list)
  local out = {}
  for _, i in ipairs(list) do if i.kind ~= "timer" then out[#out + 1] = i.kind end end
  return table.concat(out, " ")
end

-- Feeds events, running timers in between like a host. Returns the intents.
local function run(m, c, events)
  local all = {}
  local function add(list) for _, i in ipairs(list) do if i.kind ~= "timer" then all[#all + 1] = i end end end
  for _, ev in ipairs(events) do
    local at = Gs.next_timer(m)
    while at and at <= ev.t do
      add(Gs.step(m, at, c))
      at = Gs.next_timer(m)
    end
    add(Gs.input(m, ev, c))
  end
  return all
end

local function ev(src, phase, x, y, t, slot) return { src = src, phase = phase, x = x, y = y, t = t, slot = slot } end

-- A finger moving from (x0, y0) by (dx, dy) in n steps over `secs`, from t0.
local function swipe(list, x0, y0, dx, dy, t0, secs, n, slot)
  list[#list + 1] = ev("finger", "down", x0, y0, t0, slot)
  for i = 1, n do
    list[#list + 1] = ev("finger", "move", x0 + dx * i / n, y0 + dy * i / n, t0 + secs * i / n, slot)
  end
  list[#list + 1] = ev("finger", "up", x0 + dx, y0 + dy, t0 + secs + 0.01, slot)
  return list
end

do -- one-finger pan on empty canvas
  local m, c = Gs.new{ view = VIEW }, ctx()
  local out = run(m, c, swipe({}, 50, 700, 300, 0, 0, 0.3, 6))
  ok("drag on empty canvas pans", kinds(out):match("^pan pan") and kinds(out):match("pan_end$"), kinds(out))
  local first
  for _, i in ipairs(out) do if i.kind == "pan" then first = first or i end end
  ok("the first pan starts at the threshold and is cumulative from the touch point", first.dx >= T.PAN_THRESHOLD and first.dy == 0)
  ok("pan_end has the whole move", out[#out].dx == 300)
  local m2 = Gs.new{ view = VIEW }
  local out2 = run(m2, c, { ev("finger", "down", 50, 700, 0), ev("finger", "move", 50 + T.PAN_THRESHOLD - 1, 700, 0.1),
    ev("finger", "up", 50 + T.PAN_THRESHOLD - 1, 700, 0.2) })
  ok("under the threshold: no pan", not kinds(out2):match("pan"))
  local m3 = Gs.new{ view = VIEW }
  local out3 = run(m3, c, swipe({}, 300, 200, 0, 400, 0, 0.3, 6))
  ok("a quick drag that lands on an unselected card pans too", kinds(out3):match("pan_end$") and not kinds(out3):match("lift"))
end

do -- carry mode: a finger hold picks the card up; it stays up; drags, pans, taps; a double tap drops
  local m, c = Gs.new{ view = VIEW }, ctx()
  local out = run(m, c, { ev("finger", "down", 300, 200, 0), ev("finger", "move", 305, 203, 0.3) })
  ok("before FINGER_HOLD nothing", kinds(out) == "")
  out = run(m, c, { ev("finger", "move", 306, 204, 0.6) })
  ok("held still (under 66 px) for 0.5 s picks the card up", kinds(out) == "select lift drag" and m.selected == "A"
    and m.lifted ~= nil, kinds(out))
  ok("linked answer cards come along (D15)", out[2].ids[1] == "A" and out[2].ids[2] == "A2")
  c.carrying = "A"
  out = run(m, c, { ev("finger", "move", 360, 250, 0.8), ev("finger", "move", 500, 400, 1.0), ev("finger", "up", 520, 410, 1.1) })
  ok("the same finger drags it; its lift does not drop it", kinds(out) == "drag drag drag" and m.lifted ~= nil, kinds(out))
  ok("drag offset: the hand's move", out[#out].dx == 520 - 300 and out[#out].dy == 410 - 200)
  -- A finger on the carried card drags it further, from where it is.
  out = run(m, c, swipe({}, 300, 200, 100, 0, 2, 0.3, 4))
  ok("a finger on the carried card drags it on from its offset", kinds(out) == "drag drag drag"
    and out[#out].dx == 220 + 100 and out[#out].dy == 210, kinds(out) .. " " .. tostring(out[#out] and out[#out].dx))
  -- A finger on empty canvas pans (the host carries the card along).
  out = run(m, c, swipe({}, 50, 800, 0, -300, 4, 0.3, 5))
  ok("a finger elsewhere pans while carrying", kinds(out):match("^pan") and kinds(out):match("pan_end$")
    and not kinds(out):match("drop") and m.lifted ~= nil, kinds(out))
  -- Single taps do nothing: on empty canvas, on the carried card, on another card.
  out = run(m, c, { ev("finger", "down", 40, 40, 6), ev("finger", "up", 41, 40, 6.05), ev("tip", "move", 0, 0, 7) })
  ok("a single tap on empty canvas does nothing while carrying", kinds(out) == "" and m.lifted ~= nil, kinds(out))
  out = run(m, c, { ev("finger", "down", 300, 300, 8), ev("finger", "up", 300, 300, 8.05) })
  out = run(m, c, { ev("finger", "down", 900, 1000, 9), ev("finger", "up", 900, 1000, 9.05) })
  local K_wait = run(m, c, { ev("finger", "move", 0, 0, 10) })
  ok("single taps on cards do nothing while carrying (no tap, no drop)", kinds(out) == "" and kinds(K_wait) == ""
    and m.lifted ~= nil, kinds(out) .. "|" .. kinds(K_wait))
  -- Two taps too far apart in time or place: no drop.
  out = run(m, c, { ev("finger", "down", 40, 40, 11), ev("finger", "up", 40, 40, 11.05),
    ev("finger", "down", 40, 40, 11.05 + T.DOUBLE_TAP_TIME + 0.1), ev("finger", "up", 40, 40, 11.6), ev("finger", "move", 0, 0, 13) })
  ok("two slow taps do not drop", not kinds(out):match("drop"), kinds(out))
  out = run(m, c, { ev("finger", "down", 40, 40, 14), ev("finger", "up", 40, 40, 14.05),
    ev("finger", "down", 40 + T.DOUBLE_TAP_DIST + 5, 40, 14.2), ev("finger", "up", 40 + T.DOUBLE_TAP_DIST + 5, 40, 14.25),
    ev("finger", "move", 0, 0, 16) })
  ok("two taps far apart do not drop", not kinds(out):match("drop"), kinds(out))
  -- A finger double tap drops (after TAP_DELAY, so a palm can still cancel it) and deselects.
  out = run(m, c, { ev("finger", "down", 600, 900, 17), ev("finger", "up", 600, 900, 17.05),
    ev("finger", "down", 605, 902, 17.25), ev("finger", "up", 605, 902, 17.3) })
  ok("double tap: nothing before TAP_DELAY", kinds(out) == "", kinds(out))
  out = run(m, c, { ev("finger", "move", 0, 0, 18) })
  ok("a finger double tap drops the card where it shows and deselects", kinds(out) == "drop deselect"
    and out[1].dx == 320 and out[1].dy == 210 and out[1].by == "double_tap" and m.lifted == nil and m.selected == nil,
    kinds(out))
  -- Not carrying any more: a hold on empty canvas then a move pans.
  c.carrying = nil
  out = run(m, c, { ev("finger", "down", 50, 800, 20), ev("finger", "move", 52, 801, 20.6), ev("finger", "move", 90, 801, 20.8),
    ev("finger", "up", 120, 800, 21) })
  ok("hold on empty canvas then move pans", kinds(out) == "pan pan pan_end", kinds(out))
  -- No selection without carry: a quick drag on a card pans.
  out = run(m, c, swipe({}, 300, 200, 200, 0, 22, 0.3, 4))
  ok("a quick drag on a card that is not carried pans", kinds(out):match("^pan") and not kinds(out):match("lift"), kinds(out))
end

do -- carry mode: a pen double tap drops; the tip writes nothing while carrying; the delete mark
  local m, c = Gs.new{ view = VIEW }, ctx()
  local out = run(m, c, { ev("finger", "down", 300, 200, 1), ev("finger", "move", 300, 200, 1.6), ev("finger", "up", 300, 200, 1.7) })
  c.carrying = "A"
  ok("picked up", m.lifted ~= nil and kinds(out) == "select lift drag drag", kinds(out))
  out = run(m, c, { ev("tip", "down", 40, 900, 5), ev("tip", "move", 45, 905, 5.05), ev("tip", "up", 45, 905, 5.1) })
  ok("while carrying the tip writes nothing and a single pen tap does nothing", kinds(out) == "", kinds(out))
  out = run(m, c, { ev("tip", "down", 300, 200, 6), ev("tip", "move", 340, 260, 6.2), ev("tip", "up", 350, 270, 6.3) })
  ok("the tip on the carried card drags it", kinds(out) == "drag drag" and out[2].dx == 50 and out[2].dy == 70, kinds(out))
  out = run(m, c, { ev("tip", "down", 40, 900, 8), ev("tip", "up", 40, 900, 8.05), ev("tip", "down", 42, 903, 8.3),
    ev("tip", "up", 42, 903, 8.35) })
  ok("a pen double tap drops at once and deselects", kinds(out) == "drop deselect" and out[1].dx == 50
    and m.lifted == nil and m.selected == nil, kinds(out))
  -- A finger tap on the delete mark while carrying: delete (after TAP_DELAY); the card stays up.
  run(m, c, { ev("finger", "down", 300, 200, 10), ev("finger", "move", 300, 200, 10.6), ev("finger", "up", 300, 200, 10.7) })
  out = run(m, c, { ev("finger", "down", 690, 110, 12), ev("finger", "up", 690, 110, 12.05), ev("finger", "move", 0, 0, 13) })
  ok("a finger tap on the delete mark asks to delete", kinds(out) == "delete" and out[1].id == "A" and m.lifted ~= nil,
    kinds(out))
  -- The host deleted it: release.
  Gs.release(m, { "A", "A2" })
  ok("release: carry mode and the selection end", m.lifted == nil and m.selected == nil)
  out = run(m, c, { ev("tip", "down", 40, 900, 15), ev("tip", "up", 40, 900, 15.05) })
  ok("after release the tip writes again", kinds(out) == "ink ink", kinds(out))
end

do -- KOReader's own hold event works too
  local m, c = Gs.new{ view = VIEW }, ctx()
  local out = Gs.input(m, ev("finger", "down", 900, 1000, 0), c)
  out = Gs.input(m, ev("finger", "hold", 900, 1000, 0.5), c)
  ok("a KOReader hold picks the card up", kinds(out) == "select lift" and m.selected == "B", kinds(out))
end

do -- taps: deselect on empty canvas, a tap on a card, both after TAP_DELAY
  local m, c = Gs.new{ view = VIEW }, ctx()
  m.selected = "B"
  local out = run(m, c, { ev("finger", "down", 40, 40, 0), ev("finger", "up", 41, 40, 0.1) })
  ok("tap waits TAP_DELAY", kinds(out) == "")
  out = run(m, c, { ev("tip", "move", 0, 0, 1) }) -- (any later event lets timers run)
  ok("then a finger tap on empty canvas deselects", kinds(out):match("deselect") and m.selected == nil, kinds(out))
  out = run(m, c, { ev("finger", "down", 300, 200, 2), ev("finger", "up", 300, 200, 2.1), ev("finger", "move", 0, 0, 3) })
  ok("a finger tap on a card is a tap", kinds(out) == "tap" and out[1].id == "A", kinds(out))
  m.selected = "B"
  out = run(m, c, { ev("finger", "down", 40, 40, 4), ev("finger", "up", 41, 40, 4.1), ev("tip", "down", 900, 1000, 4.2),
    ev("tip", "up", 900, 1000, 4.3), ev("finger", "move", 0, 0, 6) })
  ok("a pen right after a finger tap cancels the tap (a palm)", not kinds(out):match("deselect"), kinds(out))
end

do -- pen tip: always writes; long press on a card lifts (D4)
  local m, c = Gs.new{ view = VIEW }, ctx()
  local out = run(m, c, { ev("tip", "down", 300, 200, 0), ev("tip", "move", 301, 200, 0.4) })
  ok("tip writes", kinds(out) == "ink ink")
  out = run(m, c, { ev("tip", "move", 301, 201, 0.85) })
  ok("held still 0.8 s on a card: drop the dot, pick it up", kinds(out) == "cancel_ink select lift drag", kinds(out))
  out = run(m, c, { ev("tip", "move", 400, 300, 1.0), ev("tip", "up", 420, 300, 1.2) })
  ok("tip drag; its lift keeps the card up (carry mode)", kinds(out) == "drag drag" and m.lifted ~= nil
    and out[2].dx == 120 and out[2].dy == 100, kinds(out))
  -- Inside a field: no lift.
  local m2 = Gs.new{ view = VIEW }
  out = run(m2, c, { ev("tip", "down", 300, 340, 0), ev("tip", "move", 300, 340, 1.0), ev("tip", "up", 300, 340, 1.1) })
  ok("a pen-tip hold inside a field does not lift", not kinds(out):match("lift"), kinds(out))
  -- Right after writing (DOT_TIME): no lift.
  local m3 = Gs.new{ view = VIEW }
  local c3 = ctx()
  c3.ink_t = 4.6
  out = run(m3, c3, { ev("tip", "down", 300, 200, 5), ev("tip", "move", 300, 200, 6), ev("tip", "up", 300, 200, 6.1) })
  ok("a hold within DOT_TIME of writing does not lift", not kinds(out):match("lift"), kinds(out))
  -- Moving more than STILL: no lift.
  local m4 = Gs.new{ view = VIEW }
  out = run(m4, c, { ev("tip", "down", 300, 200, 0), ev("tip", "move", 300 + T.STILL + 1, 200, 0.2),
    ev("tip", "move", 300 + T.STILL + 1, 200, 1.0), ev("tip", "up", 300, 200, 1.1) })
  ok("a tip that moved is writing, not a hold", not kinds(out):match("lift"))
  -- Empty canvas: no lift.
  local m5 = Gs.new{ view = VIEW }
  out = run(m5, c, { ev("tip", "down", 40, 40, 0), ev("tip", "move", 40, 40, 1.0), ev("tip", "up", 40, 40, 1.1) })
  ok("a tip hold on empty canvas does not lift", not kinds(out):match("lift"))
  -- The setting turns it off.
  local m6 = Gs.new{ view = VIEW, pen_tip_hold = false }
  out = run(m6, c, { ev("tip", "down", 300, 200, 0), ev("tip", "move", 300, 200, 1.0), ev("tip", "up", 300, 200, 1.1) })
  ok("pen_tip_hold = false: no lift", not kinds(out):match("lift"))
  -- A tip tap on empty canvas deselects.
  m6.selected = "A"
  out = run(m6, c, { ev("tip", "down", 40, 40, 3), ev("tip", "up", 41, 40, 3.1) })
  ok("a tip tap on empty canvas deselects", kinds(out) == "ink ink deselect", kinds(out))
  -- The delete mark of the selected card.
  m6.selected = "A"
  out = run(m6, c, { ev("tip", "down", 690, 110, 5), ev("tip", "up", 690, 110, 5.1) })
  ok("tip on the selection's delete mark asks to delete, writes nothing", kinds(out) == "delete" and out[1].id == "A", kinds(out))
  -- Review bug 1: the delete went out on tip down, so a host that stopped
  -- the pen then never sent the up, and every finger after was a palm.
  m6.selected = "A"
  out = run(m6, c, { ev("tip", "down", 690, 110, 7) })
  ok("the delete mark acts on the tip's lift, not its landing", kinds(out) == "" and m6.pen ~= nil, kinds(out))
  out = run(m6, c, { ev("tip", "up", 690, 110, 7.05) })
  ok("tip up on the delete mark: delete, and the pen contact is over", kinds(out) == "delete" and m6.pen == nil, kinds(out))
  out = run(m6, c, swipe({}, 900, 600, 300, 0, 12, 0.3, 5, 3))
  ok("a finger after the pen's tap on the delete mark pans (no palm left)", kinds(out):match("^pan") ~= nil, kinds(out))
  m6.selected = "A"
  out = run(m6, c, { ev("tip", "down", 690, 110, 20), ev("tip", "move", 500, 300, 20.05), ev("tip", "up", 500, 300, 20.1) })
  ok("a tip that slides off the delete mark deletes nothing", kinds(out) == "", kinds(out))
  m6.selected = "A"
  run(m6, c, { ev("tip", "down", 690, 110, 22) })
  Gs.release(m6, { "B", "A" })
  out = run(m6, c, { ev("tip", "up", 690, 110, 22.05) })
  ok("a card released while the tip is on its delete mark: no delete at the lift", kinds(out) == "", kinds(out))
end

do -- Gs.release checks every id, not only the first (the carried card need not lead the list)
  local m, c = Gs.new{ view = VIEW }, ctx()
  run(m, c, { ev("finger", "down", 300, 200, 1), ev("finger", "move", 300, 200, 1.6), ev("finger", "up", 300, 200, 1.7) })
  ok("carrying A with its answer A2", m.lifted ~= nil and m.lifted.ids[2] == "A2")
  Gs.release(m, { "B", "A2" })
  ok("release of a list whose carried id is not first ends the carry", m.lifted == nil)
end

do -- side button and eraser pass through; no button pan (D3)
  local m, c = Gs.new{ view = VIEW }, ctx()
  local out = run(m, c, { ev("button", "down", 300, 200, 0), ev("button", "up", 300, 200, 0.05) })
  ok("side button: today's tap at once", kinds(out) == "button button")
  out = run(m, c, { ev("eraser", "down", 300, 200, 1), ev("eraser", "move", 320, 200, 1.1), ev("eraser", "up", 330, 200, 1.2) })
  ok("eraser rubs out", kinds(out) == "erase erase erase")
end

do -- palms
  local m, c = Gs.new{ view = VIEW }, ctx()
  -- Writing, then a hand comes down within PALM_WINDOW: no pan.
  local out = run(m, c, { ev("tip", "down", 300, 600, 0), ev("tip", "up", 320, 600, 0.3) })
  out = run(m, c, swipe({}, 900, 600, 300, 0, 0.8, 0.3, 5, 2))
  ok("a finger right after the pen is a palm: no pan", kinds(out) == "", kinds(out))
  -- While the pen is down: a palm, latched until it lifts.
  out = run(m, c, { ev("tip", "down", 300, 600, 3), ev("finger", "down", 900, 600, 3.1, 4), ev("tip", "up", 300, 600, 3.2),
    ev("finger", "move", 1100, 600, 5, 4), ev("finger", "up", 1100, 600, 5.1, 4) })
  ok("a palm stays a palm until it lifts (PALM_LATCH)", kinds(out) == "ink ink", kinds(out))
  -- Hover: ctx.pen_near.
  local c2 = ctx()
  c2.near = true
  local m2 = Gs.new{ view = VIEW }
  out = run(m2, c2, swipe({}, 900, 600, 300, 0, 0, 0.3, 5))
  ok("pen hovering: a finger is a palm", kinds(out) == "")
  -- The pen comes near during a pan: undo it.
  local c3 = ctx()
  local m3 = Gs.new{ view = VIEW }
  out = run(m3, c3, { ev("finger", "down", 50, 700, 0), ev("finger", "move", 200, 700, 0.1) })
  c3.near = true
  out = run(m3, c3, { ev("finger", "move", 300, 700, 0.2), ev("finger", "move", 400, 700, 0.3), ev("finger", "up", 400, 700, 0.4) })
  ok("pen near during a pan: pan_cancel, then nothing", kinds(out) == "pan_cancel", kinds(out))
  -- The tip lands during a finger drag of a carried card: the card goes back to where that finger found it.
  local m4 = Gs.new{ view = VIEW }
  local c4 = ctx()
  run(m4, c4, { ev("finger", "down", 300, 200, 0), ev("finger", "move", 300, 200, 0.6), ev("finger", "up", 300, 200, 0.7) })
  c4.carrying = "A"
  out = run(m4, c4, { ev("finger", "down", 300, 200, 3), ev("finger", "move", 450, 200, 3.1), ev("tip", "down", 900, 1500, 3.2) })
  ok("tip during a finger drag: the card goes back, stays carried, the tip writes nothing", kinds(out) == "drag drag"
    and out[2].dx == 0 and m4.lifted ~= nil, kinds(out))
  -- A second finger is ignored (no two-finger gestures, D3).
  local m5 = Gs.new{ view = VIEW }
  out = run(m5, c, { ev("finger", "down", 50, 700, 10, 1), ev("finger", "down", 600, 700, 10.05, 2),
    ev("finger", "move", 900, 700, 10.2, 2), ev("finger", "up", 900, 700, 10.3, 2), ev("finger", "up", 50, 700, 10.4, 1) })
  ok("a second finger does nothing", not kinds(out):match("pan"), kinds(out))
end

do -- no edge pan (user, 14 Dec: it ran away); a pan carries instead
  local m, c = Gs.new{ view = VIEW }, ctx()
  local out = run(m, c, { ev("finger", "down", 300, 200, 0), ev("finger", "move", 300, 200, 0.6), ev("finger", "move", 1250, 200, 0.7),
    ev("finger", "move", 1251, 200, 3.0), ev("finger", "up", 1251, 200, 3.1) })
  ok("held at the view's edge: only drags, no pan", kinds(out) == "select lift drag drag drag drag", kinds(out))
  ok("no edge constants", T.EDGE_FIRST == nil and T.EDGE_ZONE == nil)
end

do -- cancel and palm_contact
  local m, c = Gs.new{ view = VIEW }, ctx()
  run(m, c, { ev("finger", "down", 50, 700, 0), ev("finger", "move", 200, 700, 0.1) })
  ok("cancel undoes a pan", kinds(Gs.cancel(m)) == "pan_cancel" and Gs.next_timer(m) == nil)
  ok("palm_contact: tool 2 without the eraser latch", Gs.palm_contact{ tool = 2 } and not Gs.palm_contact{ tool = 2, eraser = true }
    and not Gs.palm_contact{ tool = 1 } and not Gs.palm_contact{ tool = 3, owned = true } and not Gs.palm_contact("x"))
end

do -- junk events never raise
  local m, c = Gs.new{ view = VIEW, T = { FINGER_HOLD = "x", PEN_TIP_HOLD = 0 / 0 } }, ctx()
  local raised = 0
  for _, j in ipairs(L.JUNK) do
    local good = pcall(function()
      Gs.input(m, j, c)
      Gs.input(m, { src = j, phase = j, x = j, y = j, t = j, slot = j }, c)
      Gs.input(m, { src = "finger", phase = j, x = 1, y = 2, t = 3, slot = j }, c)
      Gs.input(m, { src = "tip", phase = "down", x = 1, y = 2, t = 3 }, { hit = function() error("boom") end })
      Gs.step(m, j, c)
    end)
    if not good then raised = raised + 1 end
  end
  ok("junk events and a raising ctx never raise", raised == 0, raised)
  ok("bad timing overrides are ignored", m.T.FINGER_HOLD == T.FINGER_HOLD and m.T.PEN_TIP_HOLD == T.PEN_TIP_HOLD)
end

do -- property: random event streams
  local r = L.rng(401)
  local bad = { two_lifts = 0, drag_unlifted = 0, unclosed = 0, palm_out = 0 }
  for stream = 1, 3000 do
    local m = Gs.new{ view = VIEW, pen_tip_hold = r.f() < 0.8 }
    local c = ctx()
    local t = 0
    local lifted, panning = false, false
    local fingers = {}
    local function check(list)
      for _, i in ipairs(list) do
        local k = i.kind
        if k == "lift" then
          if lifted then bad.two_lifts = bad.two_lifts + 1 end
          lifted = true
        elseif k == "drag" then
          if not lifted then bad.drag_unlifted = bad.drag_unlifted + 1 end
        elseif k == "drop" or k == "cancel_drag" then
          if not lifted then bad.drag_unlifted = bad.drag_unlifted + 1 end
          lifted = false
        elseif k == "pan" then
          panning = true
        elseif k == "pan_end" or k == "pan_cancel" then
          panning = false
        end
      end
    end
    for _ = 1, r.int(5, 60) do
      t = t + r.pick({ 0.02, 0.05, 0.1, 0.3, 0.6, 0.9, 1.2 })
      local at = Gs.next_timer(m)
      while at and at <= t do
        check(Gs.step(m, at, c))
        at = Gs.next_timer(m)
      end
      c.near = r.f() < 0.05
      c.ink_t = r.f() < 0.2 and t - r.num(0, 2) or nil
      local src = r.pick({ "finger", "finger", "finger", "tip", "tip", "eraser", "button" })
      local slot = r.int(1, 2)
      local phase
      if src == "finger" then
        phase = fingers[slot] and r.pick({ "move", "move", "move", "up", "hold", "cancel" }) or "down"
        fingers[slot] = phase ~= "up" and phase ~= "cancel" or nil
      else
        phase = r.pick({ "down", "move", "move", "up" })
      end
      check(Gs.input(m, ev(src, phase, r.int(0, 1264), r.int(0, 1600), t, slot), c))
    end
    -- Every contact lifts in the end: every pan and lift must be closed.
    t = t + 0.1
    for slot in pairs(fingers) do check(Gs.input(m, ev("finger", "up", 600, 600, t, slot), c)) end
    check(Gs.input(m, ev("tip", "up", 600, 600, t), c))
    check(Gs.input(m, ev("eraser", "up", 600, 600, t), c))
    check(Gs.step(m, t + 5, c))
    if panning then bad.unclosed = bad.unclosed + 1 end
  end
  ok("never two lifted cards", bad.two_lifts == 0, bad.two_lifts)
  ok("never a drag, drop or cancel_drag without a lift", bad.drag_unlifted == 0, bad.drag_unlifted)
  ok("every pan ends when the contacts lift (a carry may stay)", bad.unclosed == 0, bad.unclosed)
end

do -- the rotate handle (phase P9): a finger on the selection's knob turns it, at once, until the lift
  local m, c = Gs.new{ view = VIEW }, ctx()
  run(m, c, { ev("finger", "down", 300, 300, 0, 0), ev("finger", "up", 300, 300, T.FINGER_HOLD + 0.2, 0) })
  ok("a held finger lifted A (selected)", m.selected == "A" and m.lifted ~= nil)
  local out = run(m, c, { ev("finger", "down", 400, 60, 2, 0), ev("finger", "move", 402, 61, 2.05, 0),
    ev("finger", "move", 480, 90, 2.1, 0), ev("finger", "up", 500, 120, 2.2, 0) })
  local phases = {}
  for _, i in ipairs(out) do phases[#phases + 1] = i.kind .. ":" .. tostring(i.phase) end
  ok("knob: turn start, move, move, end (no threshold, no pan, no drag)",
    table.concat(phases, " ") == "turn:start turn:move turn:move turn:end", table.concat(phases, " "))
  ok("turn intents carry the card and the finger", out[1].id == "A" and out[4].x == 500 and out[4].y == 120)
  ok("after a turn the card is still carried", m.lifted ~= nil and m.selected == "A")
  out = run(m, c, { ev("finger", "down", 400, 60, 3, 0), ev("finger", "move", 450, 70, 3.1, 0), ev("tip", "down", 900, 1500, 3.15) })
  ok("a pen during a turn cancels it (a palm)", kinds(out) == "turn turn turn" and out[3].phase == "cancel", kinds(out))
  out = run(m, c, { ev("tip", "up", 900, 1500, 3.2), ev("finger", "down", 400, 60, 5, 0), ev("finger", "cancel", 400, 60, 5.1, 0) })
  ok("a dropped contact cancels the turn", out[#out].kind == "turn" and out[#out].phase == "cancel", kinds(out))
  -- Nothing selected: the knob's place is no handle (the host reports "turn" only for the selection).
  local m2 = Gs.new{ view = VIEW }
  local out2 = run(m2, ctx(), { ev("finger", "down", 400, 60, 0, 0), ev("finger", "move", 400, 200, 0.2, 0),
    ev("finger", "up", 400, 200, 0.3, 0) })
  ok("no selection: no turn", not kinds(out2):find("turn"), kinds(out2))
end

S.done()
