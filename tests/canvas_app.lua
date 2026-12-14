-- Checks the canvas app itself (hosts/koreader/canvas/app.lua) without
-- KOReader: the real App, viewer, store (in memory), live sheets, answers,
-- tools and chrome, with the fakes of tests/fake_koreader.lua (clock,
-- scheduler, painter, network) and the fake bitmaps of tests/canvas_lib.lua.
-- The pen's hardware is not there: a contact is fed as koreader.pen feeds
-- the app (before_down = App:penTarget, on_tip = App:onTip, then the pen's
-- own penDown, eraseAt, penUp).
--
--   - delete (user decision A): a pen tap on the delete mark asks in the
--     hand-drawn banner, like Clear; the pen keeps running, and a finger
--     pans afterwards (review bug 1); Delete deletes, Keep keeps;
--   - while a card is carried every pen mode is held: the eraser touches
--     nothing under or behind the carried card (review bug 2);
--   - an eraser stroke that takes one of Claude's marks on a card with
--     content does not ask to delete the card (review bug 3);
--   - Clear archives first: when that fails nothing is let go; when it
--     works the bridge is told and nothing of the old canvas is remembered
--     (review bug 5);
--   - writing near a tilted ink card starts a card of its own (review bug 7).
--
-- Usage: luajit tests/canvas_app.lua   or   lua tests/canvas_app.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/canvas_lib.lua")
package.path = L.ROOT .. "/hosts/?.lua;" .. L.ROOT .. "/tests/?.lua;" .. package.path
local build = jit and "luajit" or (_VERSION == "Lua 5.5" and "lua" or nil)
if build then package.cpath = L.ROOT .. "/build/clay/" .. build .. "/?.so;" .. package.cpath end

-- KOReader, as far as the app needs it --------------------------------------------------

local K = require("fake_koreader").install()
local FB = L.fake_bitmaps()
FB.TYPE_BB8, FB.COLOR_BLACK = "bb8", 255
do
  local B = getmetatable(FB.new(1, 1))
  B.getType = function(b) return b.type end
  FB.live = 0
end
local W, H = 480, 640 -- a small screen: the fake bitmaps keep one Lua number per pixel
local refreshes = {}
local Screen = { bb = FB.new(W, H, "bb8") }
function Screen:getWidth() return W end
function Screen:getHeight() return H end
for _, name in ipairs({ "refreshA2", "refreshPartial", "refreshFlashUI", "refreshUI", "refreshFast" }) do
  Screen[name] = function(_, x, y, w, h) refreshes[#refreshes + 1] = { name = name, x = x, y = y, w = w, h = h } end
end
package.preload["ffi/blitbuffer"] = function() return FB end
package.preload["logger"] = function() return { info = function() end, dbg = function() end, warn = function() end } end
package.preload["datastorage"] = function() return { getDataDir = function() return "/nowhere" end } end
package.preload["ui/geometry"] = function() return { new = function(_, t) return t end } end
package.preload["device"] = function() return { screen = Screen } end
package.preload["koreader.paper_app"] = function() return { SCALE = 1.0, SPACE = 0.85, CHROME = 0.85, STATUS = 0.75 } end
package.preload["ui/widget/container/inputcontainer"] = function()
  local IC = {}
  function IC:extend(t)
    t = t or {}
    t.__index = t
    return setmetatable(t, { __index = self })
  end
  function IC:new(o)
    o = setmetatable(o or {}, self)
    if o.init then o:init() end
    return o
  end
  return IC
end
local UI = require("ui/uimanager")
local top
function UI:getTopmostVisibleWidget() return top end
function UI:close(w) if w.onCloseWidget then w:onCloseWidget() end end
function UI:show() end
function UI:unschedule(fn)
  for i = #K.timers, 1, -1 do if K.timers[i].fn == fn then table.remove(K.timers, i) end end
end

local S = require("eink.canvas.scene")
local C = require("eink.canvas.camera")
local G = require("eink.canvas.geom")
local RM = require("eink.canvas.remove")
local doc = require("koreader.doc")
local marks = require("eink.canvas.marks")
local appmod = require("koreader.canvas.app")

local T = L.suite("canvas_app")
local ok = T.ok

-- The canvas's files in memory (the app's own memory_fs), with a switch
-- that makes every new folder fail (an archive that cannot be made).
local fs
doc.fs = function() return fs end

local settings = {
  canvasDir = function() return "/canvas" end, canvasSeed = function() return nil end,
  canvasCards = function() return nil end, canvasSettle = function() return "full" end,
  penTipHold = function() return true end, bridgeUrl = function() return "http://b:1" end,
  autoAsk = function() return false end, docDir = function() return "/doc" end,
}

-- A fresh app on an empty canvas, ink cards `cards` = { { id, x, y }, ... } on it.
local function new_app(cards)
  K.reset()
  refreshes = {}
  fs = appmod.memory_fs()
  local mkdir = fs.mkdir
  fs.mkdir = function(...)
    if fs.fail then return nil, "no room on the disk" end
    return mkdir(...)
  end
  local app = appmod.new{ repo = L.ROOT, settings = settings }
  top = app
  for _, c in ipairs(cards or {}) do
    local strokes = { { { x = 24, y = 24, w = 3 }, { x = 200, y = 60, w = 3 } } }
    app.store:addCard{ id = c[1], kind = c.kind or "blank", text = c.text, done = c.text ~= nil, x = c[2], y = c[3],
      w = 320, h = 120, ink = c.ink or strokes, size = { min_w = 320, max_w = 800 } }
  end
  app:closeView()
  app:showCanvas()
  return app
end

local function centre(app, id)
  local c = S.get(app.store.scene, id)
  return C.to_screen(app.cam, c.x + c.w / 2, c.y + c.h / 2)
end

-- A finger held on screen point x, y until the card there is picked up.
local function pick_up(app, x, y)
  app.viewer:input({ src = "finger", phase = "down", x = x, y = y, t = K.t, slot = 0 })
  K.advance(0.7)
  app.viewer:input({ src = "finger", phase = "up", x = x, y = y, t = K.t, slot = 0 })
  K.advance(0.1)
end

-- One pen contact as koreader.pen feeds it: before_down, then each frame to
-- on_tip and to the pen's own handlers (pen-local points).
local function pen_contact(app, mode, pts)
  local x, y = pts[1][1], pts[1][2]
  local m = app:penTarget(x, y, mode) == "held" and "held" or mode
  local ox, oy = app:penOrigin()
  app:onTip("down", x, y, m)
  app.pen:penDown(m, x - ox, y - oy, K.t)
  for i = 2, #pts do
    K.advance(0.02)
    app:onTip("move", pts[i][1], pts[i][2], m)
    app.pen:penMove(pts[i][1] - ox, pts[i][2] - oy, K.t)
  end
  K.advance(0.02)
  local last = pts[#pts]
  app:onTip("up", last[1], last[2], m)
  app.pen:penUp()
  return m
end

local function tap(app, x, y)
  app:onGesture({ ges = "touch", pos = { x = x, y = y } })
  app:onGesture({ ges = "tap", pos = { x = x, y = y } })
end

-- The JSON bodies posted to `path`, one level deep.
local function pushes(path)
  local openui = require("openui")
  local out = {}
  for _, p in ipairs(K.streams.pushes) do
    if p.url:sub(-#path) == path then
      local o = openui.json.decode(p.body)
      out[#out + 1] = setmetatable({}, { __index = function(_, k) return openui.js.get(o, k) end })
    end
  end
  return out
end

-- One part of the checks: an error in it fails it and the next part still runs.
local function section(fn)
  local good, err = pcall(fn)
  ok("a part ran to its end", good, err)
end

-- Delete: the banner, the pen, Delete and Keep (decision A, review bug 1) ---------------

section(function()
  local app = new_app({ { "ink-a", 60, 60 }, { "ink-b", 60, 400 } })
  local x, y = centre(app, "ink-a")
  pick_up(app, x, y)
  ok("picked up", app.viewer:carrying() and app.viewer.selected == "ink-a")
  local xr = app.viewer.cross and C.rect_to_screen(app.cam, app.viewer.cross)
  ok("the delete mark shows", xr ~= nil)
  local cx, cy = xr.x + xr.w / 2, xr.y + xr.h / 2
  local mode = pen_contact(app, "ink", { { cx, cy } })
  ok("the pen tap on the delete mark draws nothing (held while carrying)", mode == "held")
  local q = app.chrome.question
  ok("decision A: the delete asks in the hand-drawn banner, like Clear", q ~= nil and q.text == RM.ASK
    and q.yes.label == RM.DELETE and q.no.label == RM.KEEP, q and q.text)
  ok("the banner is across the top of the view", q and q.box.y >= app.vrect.y and q.box.w > app.vrect.w / 2)
  ok("the pen keeps running: no ConfirmBox, no pen:stop", app.confirm == nil and app.pen.callback == nil
    and app.viewer.gs.pen == nil)
  -- Keep: the card stays, and a finger pans again (the review's dead-finger bug).
  tap(app, q.no.x + 2, q.no.y + 2)
  ok("Keep: the card stays, the banner goes", S.get(app.store.scene, "ink-a") ~= nil and app.chrome.question == nil)
  K.advance(1.5)
  app.viewer:input({ src = "finger", phase = "down", x = 300, y = 500, t = K.t, slot = 1 })
  local palm = app.viewer.gs.palms[1]
  app.viewer:input({ src = "finger", phase = "up", x = 300, y = 500, t = K.t, slot = 1 })
  ok("a finger after the pen's tap on the delete mark is no palm", not palm)
  -- Delete, through the banner again (a finger tap on the mark this time).
  K.advance(1)
  xr = C.rect_to_screen(app.cam, app.viewer.cross)
  app.viewer:input({ src = "finger", phase = "down", x = xr.x + 30, y = xr.y + 30, t = K.t, slot = 0 })
  app.viewer:input({ src = "finger", phase = "up", x = xr.x + 30, y = xr.y + 30, t = K.t + 0.05, slot = 0 })
  K.advance(0.5)
  q = app.chrome.question
  ok("a finger tap on the delete mark asks too", q ~= nil and q.text == RM.ASK)
  tap(app, q.yes.x + 2, q.yes.y + 2)
  ok("Delete: the card is gone, the other stays", S.get(app.store.scene, "ink-a") == nil
    and S.get(app.store.scene, "ink-b") ~= nil and not app.viewer:carrying())
end)

-- The eraser while a card is carried (review bug 2) -----------------------------------

section(function()
  local app = new_app({ { "ink-a", 60, 60 }, { "ink-b", 60, 400 } })
  local x, y = centre(app, "ink-a")
  pick_up(app, x, y)
  local before = #S.get(app.store.scene, "ink-a").page.ink
  local bx, by = centre(app, "ink-b")
  -- The eraser over the carried card's empty place (its ink is not shown there), and over ink-b.
  ok("carrying: an eraser contact is held", app:penTarget(x, y, "erase") == "held")
  pen_contact(app, "erase", { { x - 100, y - 20 }, { x, y }, { x + 100, y + 20 } })
  pen_contact(app, "erase", { { bx - 100, by - 20 }, { bx, by }, { bx + 100, by + 20 } })
  ok("carrying: the carried card's ink is not rubbed out at its old place",
    #S.get(app.store.scene, "ink-a").page.ink == before)
  ok("carrying: no delete question from the eraser", app.chrome.question == nil and app.confirm == nil)
  ok("carrying: the eraser is the eraser for the gesture machine (it did not drag the card)",
    app.viewer.drag and app.viewer.drag.dx == 0 and app.viewer.drag.dy == 0)
  ok("carrying: the side button is held too", app:penTarget(bx, by, "select") == "held")
end)

-- An eraser stroke over one of Claude's marks on a card with content (review bug 3) --------

section(function()
  local low = { { { x = 24, y = 110, w = 3 }, { x = 200, y = 118, w = 3 } } } -- ink under the eraser's path
  local app = new_app({ { "pg", 60, 60, kind = "claude", ink = low,
    text = 'root = Card([h])\nh = CardHeader("A title for the card")\n' } })
  local c = S.get(app.store.scene, "pg")
  app.tools:markLine("pg", '{"kind":"tick","target":"card"}')
  ok("Claude's mark is on the card", type(c.page.marks) == "table" and #c.page.marks == 1)
  app.live:sync("pg")
  local pts = marks.item(c.page.marks[1]).ops[1].pts
  local sx, sy = C.to_screen(app.cam, c.x + pts[1], c.y + pts[2])
  -- From the mark across the whole card (over its header): a stroke that takes marks only.
  local path = { { sx, sy } }
  for i = 0, 10 do
    local px, py = C.to_screen(app.cam, c.x + c.w * i / 10, c.y + 30)
    path[#path + 1] = { px, py }
  end
  pen_contact(app, "erase", path)
  ok("the eraser took Claude's mark", #c.page.marks == 0)
  -- (app.confirm: KOReader's ConfirmBox of the code before decision A.)
  ok("and did not ask to delete the card", app.chrome.question == nil and app.confirm == nil,
    app.chrome.question and app.chrome.question.text)
  -- The same stroke off the marks, over the header: Claude's card itself, so it asks (as before).
  path = {}
  for i = 0, 10 do
    local px, py = C.to_screen(app.cam, c.x + c.w * i / 10, c.y + 30)
    path[#path + 1] = { px, py }
  end
  pen_contact(app, "erase", path)
  ok("an eraser stroke over Claude's card that took nothing still asks", app.chrome.question ~= nil)
end)

-- Clear: archive first, tell the bridge, forget the old canvas (review bug 5) ------------

section(function()
  local app = new_app({ { "ink-a", 60, 60 }, { "ink-b", 60, 400 } })
  app.tools:mapNow("ink-a")
  fs.fail = true
  app:clearCanvas()
  ok("a failed Clear: the canvas stays", S.count(app.store.scene) == 2 and app.hint ~= nil, app.hint)
  ok("a failed Clear lets nothing go (no card counts as deleted)", next(app.answers.gone) == nil)
  ok("a failed Clear: an answer to a card on the canvas is not an orphan",
    app.answers:orphan("ab-9", "answer") == false and app.answers:orphan("ink-a", "page") == false)
  ok("a failed Clear: nothing told to the bridge", #pushes("/kobo/new-document") == 0)
  fs.fail = false
  -- A card deleted earlier in the session, then a Clear that works.
  app:deleteCards({ "ink-b" }, "test")
  ok("deleted: its id is remembered (a late answer to it is dropped)", app.answers.gone["ink-b"] == true)
  app:clearCanvas()
  ok("Clear: an empty canvas", S.count(app.store.scene) == 0)
  local nd = pushes("/kobo/new-document")
  ok("Clear: the bridge is told, as the paper's New document", #nd == 1 and nd[1].archived == 1
    and nd[1].doc == app.store.store.doc.epoch, #nd)
  ok("Clear: no deleted ids are remembered (the bridge may use them again)", next(app.answers.gone) == nil)
  ok("Clear: Claude's ink maps and ops of the old canvas go", next(app.tools.maps) == nil and next(app.tools.applied) == nil)
end)

-- Writing near a tilted ink card (review bug 7) ---------------------------------------

section(function()
  local app = new_app({ { "ink-t", 60, 60 } })
  S.rotate(app.store.scene, "ink-t", 12)
  local c = S.get(app.store.scene, "ink-t")
  local n0 = #c.page.ink
  local strokes = { { { x = c.x + 40, y = c.y + c.h + 30, w = 3 }, { x = c.x + 160, y = c.y + c.h + 50, w = 3 } } }
  app.target = "canvas"
  app:inkOnCanvas(strokes, nil)
  ok("writing near a tilted ink card does not join it", #c.page.ink == n0)
  ok("it becomes an ink card of its own, upright", S.count(app.store.scene) == 2)
  local other
  for _, k in ipairs(app.store.scene.cards) do if k.id ~= "ink-t" then other = k end end
  ok("the new card is upright, where the writing was", other and not G.tilted(other)
    and math.abs(other.x + appmod.INK_PAD - (c.x + 40)) <= 4, other and other.x)
end)

section(function() -- an upright ink card nearby still takes the writing (as before)
  local app = new_app({ { "ink-u", 60, 60 } })
  local c = S.get(app.store.scene, "ink-u")
  local n0 = #c.page.ink
  local strokes = { { { x = c.x + 40, y = c.y + c.h + 30, w = 3 }, { x = c.x + 160, y = c.y + c.h + 50, w = 3 } } }
  app.target = "canvas"
  app:inkOnCanvas(strokes, nil)
  ok("an upright ink card nearby joins the writing", S.count(app.store.scene) == 1 and #c.page.ink == n0 + 1)
end)

T.done()
