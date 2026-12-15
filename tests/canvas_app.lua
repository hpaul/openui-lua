-- Checks the canvas app itself (hosts/koreader/canvas/app.lua) without
-- KOReader: the real App, viewer, store (in memory), live sheets, answers,
-- tools and chrome, with the fakes of tests/fake_koreader.lua (clock,
-- scheduler, painter, network) and the fake bitmaps of tests/lib.lua.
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
--   - writing near a tilted ink card starts a card of its own (review bug 7);
--   - Claude's requests (user, 14 Dec): remove_cards asks in the same
--     banner as the delete mark ("Delete these 3 cards?" for several) and
--     deletes only Claude's own answers (the user's writing, a page and a
--     card the user wrote on are refused, with why); request_clear asks in
--     the same banner as the header's Clear; Delete/Clear, Keep, no answer
--     (the banner goes by itself), another question up, an unknown op: each
--     goes to the bridge as POST /kobo/op;
--   - the eraser takes Claude's marks on a tilted card, and still rubs out
--     no ink there, and the pen writes nothing there;
--   - the waiting dots of a streaming answer: they take over from the
--     spinner at the first batch with a placeholder, step every FRAME_S
--     with an A2 refresh of their small box only, pause while the pen
--     writes, move (keeping their beat) as the text comes, and stop with
--     the last batch, a cut stream, a deleted card or the app's close, with
--     no step after;
--   - the double ask (Kobo log, 14 Dec): handwriting in a form's field is
--     never asked about by itself; free writing on the card, the field,
--     then Send: one ask (the press), none for the same writing after it;
--     new writing after the answer is asked about by itself as before;
--   - Answer when I underline: written ink and a dash wait however long the
--     pen is away; an underline (real pen input) asks at once; writing under
--     the answered question joins its ink card; underlined again it asks
--     with "replace" and the edit redraws the same answer card; in pause
--     mode an answered ink card still takes no new writing;
--   - ink that starts just outside a card (user, 16 Dec): a strike, a
--     scribble and a lens begun left of an answer card act on that card (no
--     new ink card on top of it); writing that touches no card is an ink
--     card under the card its paper overlaps.
--
-- Usage: luajit tests/canvas_app.lua   or   lua tests/canvas_app.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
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
package.preload["datastorage"] = function() return { getDataDir = function() return "/nowhere" end } end
package.preload["device"] = function() return { screen = Screen } end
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

-- The canvas's files in memory (koreader.doc memory_fs), with a switch
-- that makes every new folder fail (an archive that cannot be made).
local fs
doc.fs = function() return fs end

local settings = {
  canvasDir = function() return "/canvas" end, canvasSeed = function() return nil end,
  canvasCards = function() return nil end, canvasSettle = function() return "full" end,
  penTipHold = function() return true end, bridgeUrl = function() return "http://b:1" end,
  autoAsk = function() return false end, docDir = function() return "/doc" end,
  answerWhen = function() return "pause" end, -- the auto-answer checks below are of the pause mode
}

-- A fresh app on an empty canvas, ink cards `cards` = { { id, x, y }, ... } on it.
local function new_app(cards)
  K.reset()
  refreshes = {}
  fs = doc.memory_fs()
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
      w = 320, h = 120, ink = c.ink or strokes, size = { min_w = 320, max_w = 800 }, from = c.from }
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

-- Claude's requests: remove_cards and request_clear (user, 14 Dec) ---------------------------

local tools = require("koreader.canvas.tools")
local ANSWER = 'root = Card([h])\nh = CardHeader("An answer")\n'

-- The canvas of the request checks: the user's writing, Claude's answers (one
-- with a follow-up answer, one the user wrote on), and a page that answers nothing.
local function request_app()
  return new_app({
    { "ink-a", 60, 60 },
    { "ans", 420, 60, kind = "claude", text = ANSWER, ink = {}, from = "ink-a" },
    { "ans2", 420, 220, kind = "claude", text = ANSWER, ink = {}, from = "ans" },
    { "ans3", 60, 220, kind = "claude", text = ANSWER, ink = {}, from = "ink-a" },
    { "wrote", 60, 380, kind = "claude", text = ANSWER, from = "ink-a" }, -- the user's ink is on it
    { "pg", 420, 380, kind = "claude", text = ANSWER, ink = {} },
  })
end

local seq = 0
local function op(app, kind, body)
  seq = seq + 1
  local o = { id = "op" .. seq, op = kind, text = require("openui").json.encode(body) }
  app.tools:deliverOp(o, nil, true)
  return o.id
end

-- The /kobo/op report for op id, as plain Lua values.
local function op_report(id)
  for _, p in ipairs(K.streams.pushes) do
    if p.url:sub(-8) == "/kobo/op" then
      local o = require("openui").json.decode(p.body)
      if o.vals.op == id then
        local out = { choice = o.vals.choice, error = o.vals.error, removed = {}, refused = {} }
        local v = o.vals.view
        if v then out.view = { x = v.vals.x, y = v.vals.y, w = v.vals.w, h = v.vals.h } end
        for i, r in ipairs(o.vals.removed or {}) do out.removed[i] = r end
        for _, r in ipairs(o.vals.refused or {}) do out.refused[r.vals.id] = r.vals.why end
        return out
      end
    end
  end
end

local function has(app, id) return S.get(app.store.scene, id) ~= nil end

section(function() -- remove_cards: several answers, Delete; the user's cards refused
  local app = request_app()
  app.asked = "ans" -- an ask about it under way
  local id = op(app, "remove", { cards = { "ans", "ans3", "ink-a", "wrote", "pg", "nope" }, wait = 30 })
  local q = app.chrome.question
  ok("remove_cards asks in the delete mark's banner, plural for several", q ~= nil
    and q.text == "Delete these 3 cards?" and q.text == string.format(RM.ASK_CARDS, 3)
    and q.yes.label == RM.DELETE and q.no.label == RM.KEEP, q and q.text)
  ok("nothing is deleted before the user taps", has(app, "ans") and has(app, "ans2") and op_report(id) == nil)
  local r0 = #refreshes
  tap(app, q.yes.x + 2, q.yes.y + 2)
  local r = op_report(id)
  ok("Delete: Claude's answers go, with the follow-up that answers one", not has(app, "ans") and not has(app, "ans2")
    and not has(app, "ans3"))
  ok("the user's writing, the card they wrote on and the page stay", has(app, "ink-a") and has(app, "wrote")
    and has(app, "pg"))
  ok("the bridge hears removed, with every id that went", r and r.choice == "removed"
    and table.concat(r.removed, ",") == "ans,ans3,ans2", r and table.concat(r.removed, ","))
  ok("and the refused ids with why", r and r.refused["ink-a"] == RM.REFUSE.writing and r.refused["wrote"] == RM.REFUSE.wrote
    and r.refused["pg"] == RM.REFUSE.writing and r.refused["nope"] == RM.REFUSE.gone)
  local flashes = {}
  for i = r0 + 1, #refreshes do flashes[#flashes + 1] = refreshes[i].name end
  ok("through the delete path: the ask about it is let go, the banner goes, one flash",
    app.asked == nil and app.chrome.question == nil and table.concat(flashes, ","):find("refreshFlashUI") ~= nil,
    table.concat(flashes, ","))
  ok("one answer: the plain question, as the delete mark's", (function()
    local a2 = request_app()
    op(a2, "remove", { cards = { "ans3" } })
    return a2.chrome.question and a2.chrome.question.text == RM.ASK
  end)())
end)

section(function() -- remove_cards: Keep, no answer, all refused, another question up
  local app = request_app()
  local id = op(app, "remove", { cards = { "ans" }, wait = 30 })
  ok("an answer with a follow-up: as the delete mark asks", app.chrome.question.text == RM.ASK_ANSWER)
  local q = app.chrome.question
  tap(app, q.no.x + 2, q.no.y + 2)
  ok("Keep: nothing goes; the bridge hears kept", has(app, "ans") and has(app, "ans2") and op_report(id).choice == "kept")
  id = op(app, "remove", { cards = { "ans" }, wait = 5 })
  K.advance(4)
  ok("no answer yet: the banner is still up", app.chrome.question ~= nil and op_report(id) == nil)
  K.advance(2)
  ok("no answer within the wait: the banner goes, nothing goes, the bridge hears timeout",
    app.chrome.question == nil and has(app, "ans") and op_report(id).choice == "timeout")
  id = op(app, "remove", { cards = { "ink-a", "wrote" } })
  ok("all refused: no banner; the bridge hears refused, with why", app.chrome.question == nil
    and op_report(id).choice == "refused" and op_report(id).refused["ink-a"] == RM.REFUSE.writing)
  app:askClear()
  id = op(app, "remove", { cards = { "ans" } })
  ok("another question up: not asked, the bridge hears why", op_report(id).error == tools.BUSY
    and app.chrome.question.text == appmod.CLEAR_TEXT and has(app, "ans"))
  local a2 = request_app()
  op(a2, "remove", { cards = { "ans" }, wait = 5 })
  local q2 = a2.chrome.question
  K.advance(6)
  tap(a2, q2.yes.x + 2, q2.yes.y + 2)
  ok("a tap where Delete was, after the banner went: nothing", has(a2, "ans"))
  ok("RM.claude: an answer whose follow-up the user wrote on is refused", (function()
    local a3 = new_app({ { "w", 60, 60 }, { "x", 420, 60, kind = "claude", text = ANSWER, ink = {}, from = "w" },
      { "y", 420, 300, kind = "claude", text = ANSWER, from = "x" } })
    local p = RM.claude(a3.store.scene, { "x" }, function(c) return doc.has_ink(c.page) end)
    return #p.asked == 0 and p.refused[1].why == RM.REFUSE.wrote_answer
  end)())
end)

section(function() -- request_clear: the header's banner, Keep, Clear, no answer, a failed archive
  local app = request_app()
  app:askClear()
  local header = app.chrome.question
  local hq = { header.text, header.note, header.yes.label, header.no.label }
  tap(app, header.no.x + 2, header.no.y + 2)
  local id = op(app, "clear", { wait = 30 })
  local q = app.chrome.question
  ok("request_clear asks in the header's Clear banner (same strings)", q ~= nil
    and table.concat({ q.text, q.note, q.yes.label, q.no.label }, "|") == table.concat(hq, "|")
    and q.text == appmod.CLEAR_TEXT, q and q.text)
  ok("the banner sits where the header's does", q.box.x == header.box.x and q.box.y == header.box.y
    and q.box.w == header.box.w)
  tap(app, q.no.x + 2, q.no.y + 2)
  ok("Keep: the canvas stays; the bridge hears kept", S.count(app.store.scene) == 6 and op_report(id).choice == "kept"
    and #pushes("/kobo/new-document") == 0)
  id = op(app, "clear", { wait = 5 })
  K.advance(6)
  ok("no answer within the wait: the banner goes, the canvas stays, the bridge hears timeout",
    app.chrome.question == nil and S.count(app.store.scene) == 6 and op_report(id).choice == "timeout")
  fs.fail = true
  id = op(app, "clear", {})
  q = app.chrome.question
  tap(app, q.yes.x + 2, q.yes.y + 2)
  ok("Clear, but the archive fails: the canvas stays; the bridge hears failed and why",
    S.count(app.store.scene) == 6 and op_report(id).choice == "failed" and op_report(id).error ~= nil, op_report(id).error)
  fs.fail = false
  id = op(app, "clear", {})
  q = app.chrome.question
  tap(app, q.yes.x + 2, q.yes.y + 2)
  ok("Clear: the canvas is archived and empty, as the header's Clear", S.count(app.store.scene) == 0
    and #pushes("/kobo/new-document") == 1)
  local order = {}
  for _, p in ipairs(K.streams.pushes) do
    if p.url:find("/kobo/new%-document$") then order[#order + 1] = "new-document" end
    if p.url:find("/kobo/op$") and p.body:find('"' .. id .. '"', 1, true) then order[#order + 1] = "op" end
  end
  ok("the bridge hears cleared, after the new document", op_report(id).choice == "cleared"
    and table.concat(order, ",") == "new-document,op", table.concat(order, ","))
  id = op(app, "bogus", {})
  ok("an op the tablet does not know: the bridge hears why, nothing shows", op_report(id).error ~= nil
    and app.chrome.question == nil)
  ok("the canvas says it takes clear and remove", tools.CAN:find("clear", 1, true) and tools.CAN:find("remove", 1, true))
end)

-- pan_view: an agent moves the user's view (demo, 14 Dec) ------------------------------

local X = require("eink.canvas.compose")
local viewer = require("koreader.canvas.viewer")

-- Where a finger pan to top left x, y ends: clamped to the canvas, snapped.
local function clamped(app, x, y)
  local c = C.new(app.cam)
  c.x, c.y = x, y
  C.clamp(c, S.bounds(app.store.scene))
  return X.snap(c)
end

-- The refresh calls since index r0, by name, comma-joined.
local function names_since(r0)
  local out = {}
  for i = r0 + 1, #refreshes do out[#out + 1] = refreshes[i].name end
  return table.concat(out, ",")
end

local function pan_app()
  local app = new_app({ { "ink-a", 60, 60 }, { "far", 2400, 1800 } })
  app.logs = {}
  app.log = function(self, ...)
    local parts = {}
    for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
    self.logs[#self.logs + 1] = table.concat(parts, " ")
  end
  K.advance(2) -- the first frame and the cards drawn when nothing moves
  return app
end

local function same_view(r, app)
  return r ~= nil and r.view ~= nil and r.view.x == app.cam.x and r.view.y == app.cam.y
    and r.view.w == app.vrect.w and r.view.h == app.vrect.h
end

section(function() -- a card, gliding: a few A2 pan frames, then the settle's flash
  local app = pan_app()
  local far = S.get(app.store.scene, "far")
  local fx, fy, ax = far.x, far.y, S.get(app.store.scene, "ink-a").x
  local want = C.new(app.cam)
  C.look_at(want, far.pb)
  want = clamped(app, want.x, want.y)
  local r0 = #refreshes
  local id = op(app, "pan", { card = "far", glide = true })
  ok("pan_view: no report while it glides", op_report(id) == nil)
  K.advance(3)
  local seq = names_since(r0)
  local _, a2 = seq:gsub("refreshA2", "")
  ok("it glides in a few A2 pan frames (at most GLIDE_FRAMES), then one flash (the settle \"full\")",
    a2 >= 2 and a2 <= viewer.GLIDE_FRAMES and seq:match("refreshFlashUI$") ~= nil
    and select(2, seq:gsub("refreshFlashUI", "")) == 1, seq)
  ok("the view centres the card, clamped as a finger pan", app.cam.x == want.x and app.cam.y == want.y,
    string.format("%d,%d vs %d,%d", app.cam.x, app.cam.y, want.x, want.y))
  local r = op_report(id)
  ok("the bridge hears the view it shows now", same_view(r, app) and r.error == nil)
  ok("no card moved", far.x == fx and far.y == fy and S.get(app.store.scene, "ink-a").x == ax)
  local saved = app.store.store.doc.cam
  ok("the camera is saved (as after a finger pan)", saved and saved.x == app.cam.x and saved.y == app.cam.y)
  ok("logged like the other ops", app.logs[#app.logs] and app.logs[#app.logs]:find("^panned the view to ") ~= nil,
    app.logs[#app.logs])
end)

section(function() -- a point and a move, no glide: one frame at once, as a page button
  local app = pan_app()
  local want = C.new(app.cam)
  C.look_at(want, { x = 900, y = 700, w = 0, h = 0 })
  want = clamped(app, want.x, want.y)
  local r0 = #refreshes
  local id = op(app, "pan", { x = 900, y = 700, glide = false })
  ok("glide false: one A2 frame at once, reported at once", names_since(r0) == "refreshA2" and same_view(op_report(id), app)
    and app.cam.x == want.x and app.cam.y == want.y, names_since(r0))
  K.advance(1)
  ok("then the settle", names_since(r0) == "refreshA2,refreshFlashUI", names_since(r0))
  local x0, y0 = app.cam.x, app.cam.y
  want = clamped(app, x0 + 150, y0 - 40)
  id = op(app, "pan", { dx = 150, dy = -40 })
  K.advance(3)
  ok("dx, dy: the view moves by canvas px", app.cam.x == want.x and app.cam.y == want.y and same_view(op_report(id), app))
  want = clamped(app, app.cam.x + 5e7, app.cam.y)
  id = op(app, "pan", { dx = 5e7, dy = 0, glide = false })
  K.advance(1)
  ok("far past the canvas: clamped as a finger pan", app.cam.x == want.x and app.cam.y == want.y
    and same_view(op_report(id), app), string.format("%s,%s vs %s,%s", app.cam.x, app.cam.y, want.x, want.y))
  r0 = #refreshes
  id = op(app, "pan", { dx = 5e7, dy = 0 })
  K.advance(1)
  ok("a glide with nowhere to go: the view as it is, no refresh", same_view(op_report(id), app) and names_since(r0) == "",
    names_since(r0))
end)

section(function() -- refused: a finger down, the pen down, a card carried, a question up, a bad body
  local app = pan_app()
  local x0, y0 = app.cam.x, app.cam.y
  local function refused(body, what)
    local r0 = #refreshes
    local id = op(app, "pan", body)
    K.advance(2)
    local r = op_report(id)
    ok(what .. ": refused, with why; the view stays", r and r.error ~= nil and r.view == nil
      and app.cam.x == x0 and app.cam.y == y0 and names_since(r0) == "", r and r.error)
    return r and r.error or ""
  end
  app.viewer:input({ src = "finger", phase = "down", x = 300, y = 300, t = K.t, slot = 0 })
  ok("the finger's why", refused({ dx = 200, dy = 0 }, "a finger down"):find("finger") ~= nil)
  app.viewer:input({ src = "finger", phase = "up", x = 300, y = 300, t = K.t, slot = 0 })
  K.advance(1)
  x0, y0 = app.cam.x, app.cam.y
  app.pen.down = { x = 1, y = 1 }
  ok("the pen's why", refused({ dx = 200, dy = 0 }, "the pen down"):find("pen") ~= nil)
  app.pen.down = nil
  local x, y = centre(app, "ink-a")
  pick_up(app, x, y)
  x0, y0 = app.cam.x, app.cam.y
  ok("the carry's why", app.viewer:carrying() and refused({ card = "far" }, "a card carried"):find("carried") ~= nil)
  app.viewer:release({ "ink-a" })
  K.advance(1)
  x0, y0 = app.cam.x, app.cam.y
  app:askClear()
  refused({ card = "far" }, "a question up")
  local q = app.chrome.question
  tap(app, q.no.x + 2, q.no.y + 2)
  K.advance(1)
  x0, y0 = app.cam.x, app.cam.y
  refused({ card = "nope" }, "no such card")
  refused({ x = 5 }, "x without y")
  refused({}, "nothing named")
  ok("a number past G.MAX_COORD: refused, not read as 0",
    refused({ dx = 1e9, dy = 0 }, "dx = 1e9") == tools.PAN_REFUSED.number)
  refused({ x = "5", y = 6 }, "a string for a number")
  ok("the canvas says it takes pan", tools.CAN:find("pan", 1, true) ~= nil)
end)

section(function() -- a finger during the glide stops it where it is
  local app = pan_app()
  local id = op(app, "pan", { card = "far" })
  K.advance(0.3)
  local x1, y1 = app.cam.x, app.cam.y
  app.viewer:input({ src = "finger", phase = "down", x = 300, y = 300, t = K.t, slot = 0 })
  local r = op_report(id)
  ok("the bridge hears where it stopped, and why", r and r.error ~= nil and r.view and r.view.x == x1 and r.view.y == y1,
    r and r.error)
  app.viewer:input({ src = "finger", phase = "up", x = 300, y = 300, t = K.t + 0.05, slot = 0 })
  K.advance(3)
  ok("the view stays where the finger stopped it", app.cam.x == x1 and app.cam.y == y1)
  -- A finger pan after the glide starts from where the view is, not from where the glide began.
  local f0 = { x = app.cam.x, y = app.cam.y }
  id = op(app, "pan", { dx = 600, dy = 0 })
  K.advance(0.3)
  local gx = app.cam.x
  app.viewer:input({ src = "finger", phase = "down", x = 300, y = 300, t = K.t, slot = 0 })
  for k = 1, 5 do
    K.advance(0.05)
    app.viewer:input({ src = "finger", phase = "move", x = 300 - 20 * k, y = 300, t = K.t, slot = 0 })
  end
  app.viewer:input({ src = "finger", phase = "up", x = 200, y = 300, t = K.t, slot = 0 })
  K.advance(2)
  ok("a finger pan right after a stopped glide moves on from where it stopped",
    gx > f0.x and app.cam.x == clamped(app, gx + 100, f0.y).x, string.format("%d (glide stopped at %d)", app.cam.x, gx))
end)

-- The eraser on a tilted card takes Claude's marks, never ink (user, 14 Dec) -------------

section(function()
  local app = new_app({ { "ink-t", 60, 60 } })
  local c = S.get(app.store.scene, "ink-t")
  app.tools:markLine("ink-t", '{"kind":"tick","target":"card"}')
  S.rotate(app.store.scene, "ink-t", 12)
  app.live:sync("ink-t")
  ok("the card is tilted, with one mark", G.tilted(c) and #c.page.marks == 1)
  local n0 = #c.page.ink
  local pts = marks.item(c.page.marks[1]).ops[1].pts
  local path = {}
  for i = 1, #pts - 1, 2 do
    local sx, sy = C.to_screen(app.cam, G.to_canvas(c, pts[i], pts[i + 1]))
    path[#path + 1] = { sx, sy }
  end
  ok("the mark's stroke is on the card's turned place", app:cardAt(path[1][1], path[1][2]) == "ink-t")
  local mode = pen_contact(app, "erase", path)
  ok("the eraser on a tilted card is held (it rubs out no ink)", mode == "held" and #c.page.ink == n0)
  ok("but it takes Claude's mark it passes over", #c.page.marks == 0)
  ok("and asks nothing", app.chrome.question == nil)
  -- Off the marks: an eraser stroke over the ink takes nothing.
  app.tools:markLine("ink-t", '{"kind":"tick","target":"card"}')
  local ink = c.page.ink[1]
  local ipath = {}
  for _, p in ipairs(ink) do ipath[#ipath + 1] = { C.to_screen(app.cam, G.to_canvas(c, p.x, p.y)) } end
  pen_contact(app, "erase", ipath)
  ok("an eraser stroke over the ink of a tilted card rubs out nothing", #c.page.ink == n0)
  ok("writing on a tilted card stays blocked", pen_contact(app, "ink", ipath) == "held" and #c.page.ink == n0)
end)

-- The waiting dots of a streaming answer (user, 14 Dec) ------------------------------------

local SP = require("eink.canvas.spinner")
local DOTS = { 'root = Card([h, t, u])\nh = CardHeader("Dots")\n', 't = TextContent("The first part.")\n',
  'u = TextContent("The second part.")\n' }

-- The app's redraws from now on: { cr, kind }.
local function watch_redraws(app)
  local calls = {}
  local redraw = app.redraw
  app.redraw = function(self, cr, kind)
    calls[#calls + 1] = { cr = cr, kind = kind }
    return redraw(self, cr, kind)
  end
  return calls
end

local function same_rect(a, b) return a and b and a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h end

section(function() -- the spinner, then the dots: started, stepped, paused, moved, stopped by the last batch
  local app = new_app({ { "ink-a", 60, 60 } })
  local calls = watch_redraws(app)
  app:spinStart("ask-1", "ink-a", 60, 300)
  ok("the spinner shows while the ask waits", app.spins["ask-1"] ~= nil)
  app.answers:deliverPage("ans-d", "answer", nil, false)
  ok("the answer starts: the spinner goes", next(app.spins) == nil)
  ok("no dots before any text", app.dots["ans-d"] == nil)
  -- The small test screen: the view goes to the answer card's top left.
  local ac = S.get(app.store.scene, "ans-d")
  app.cam.x, app.cam.y = ac.x - 32, ac.y - 32
  app.viewer:recompose()
  app.answers:deliverPage("ans-d", "answer", DOTS[1], false)
  local e = app.dots["ans-d"]
  ok("the first batch with a placeholder: the dots take over", e ~= nil and e.kind == "dots")
  local c = S.get(app.store.scene, "ans-d")
  local s = app.live:sheetOf("ans-d")
  local spot = SP.next_spot(s.view.items)
  ok("at the first placeholder, in canvas coordinates", e and spot and e.sp.spot.x == c.x + spot.x
    and e.sp.spot.y == c.y + spot.y)
  ok("inside the place that waits", e and spot and G.inside(SP.dots_rect(e.sp),
    { x = c.x + spot.x, y = c.y + spot.y, w = spot.w, h = spot.h }))
  local first = false
  for _, cl in ipairs(calls) do if cl.kind == "ui" and same_rect(cl.cr, SP.dots_rect(e.sp)) then first = true end end
  ok("its first frame: a ui refresh of its box", first)
  local sx, sy = C.to_screen(app.cam, e.sp.x, e.sp.y)
  ok("its box on the screen's 16 px grid", sx % 16 == 0 and sy % 16 == 0 and e.sp.w % 16 == 0 and e.sp.h % 16 == 0,
    sx .. "," .. sy)
  -- Steps: one every FRAME_S, an A2 refresh ("spin") of the dots' small box only.
  local n0 = #calls
  K.advance(SP.FRAME_S * 3 + 0.01)
  local spins, small = 0, true
  for i = n0 + 1, #calls do
    if calls[i].kind == "spin" then
      spins = spins + 1
      if not same_rect(calls[i].cr, SP.dots_rect(e.sp)) or calls[i].cr.w > 96 or calls[i].cr.h > 48 then small = false end
    end
  end
  ok("three steps in 1.5 s", e.sp.tick == 3 and spins == 3, e.sp.tick .. " ticks, " .. spins .. " spin refreshes")
  ok("each step refreshes only the dots' small box, with A2", small)
  -- The pen writes: no step; resumed after.
  app.pen.down = { x = 1, y = 1 }
  K.advance(1.5)
  ok("paused while the pen writes", e.sp.tick == 3, e.sp.tick)
  app.pen.down = nil
  K.advance(SP.PAUSE_S + 0.01)
  ok("resumed when the pen lifts", e.sp.tick == 4, e.sp.tick)
  -- The next part: the dots move down, keeping their beat; the old box gets a ui refresh.
  K.advance(2)
  local old, oldr = e, SP.dots_rect(e.sp)
  local m0 = #calls
  app.answers:deliverPage("ans-d", "answer", DOTS[2], false)
  local e2 = app.dots["ans-d"]
  ok("moved: new dots lower down", e2 ~= nil and e2 ~= old and e2.sp.y > old.sp.y)
  ok("moved: frame and beat go on", e2 and e2.sp.tick == old.sp.tick and e2.sp.sent == old.sp.sent)
  ok("moved: the old bitmap is freed", old.bb.freed == true)
  local cleared = false
  for i = m0 + 1, #calls do if calls[i].kind == "ui" and same_rect(calls[i].cr, oldr) then cleared = true end end
  ok("moved: the old place gets a ui refresh", cleared)
  local t2 = e2 and e2.sp.tick
  K.advance(SP.FRAME_S + 0.01)
  ok("moved dots step on (one timer)", e2 and e2.sp.tick == t2 + 1 and old.sp.tick == t2, e2 and e2.sp.tick)
  -- The last batch: the dots go.
  app.answers:deliverPage("ans-d", "answer", DOTS[3], false)
  app.answers:deliverPage("ans-d", "answer", nil, true)
  ok("the last batch: no dots", next(app.dots) == nil)
  ok("their bitmap is freed", e2 and e2.bb.freed == true)
  local k0 = #calls
  K.advance(3)
  local after = 0
  for i = k0 + 1, #calls do if calls[i].kind == "spin" then after = after + 1 end end
  ok("no step after the stream ended", after == 0, after)
end)

section(function() -- a cut stream, a deleted card, a closed app: the dots stop, no timer runs on
  local app = new_app({ { "ink-a", 60, 60 } })
  local calls = watch_redraws(app)
  app.answers:deliverPage("ans-c", "answer", nil, false)
  app.answers:deliverPage("ans-c", "answer", DOTS[1], false)
  ok("dots while it streams", app.dots["ans-c"] ~= nil)
  app.live:sheetOf("ans-c").writing = false -- cut: the bridge sends it again later (answers deliverPage)
  K.advance(SP.FRAME_S + 0.01)
  ok("a cut stream: the dots go at their next step", app.dots["ans-c"] == nil)
  app.answers:deliverPage("ans-x", "answer", nil, false)
  app.answers:deliverPage("ans-x", "answer", DOTS[1], false)
  ok("dots on another answer", app.dots["ans-x"] ~= nil)
  app:deleteCards({ "ans-x" }, "test")
  ok("the card is deleted: its dots go with it", app.dots["ans-x"] == nil)
  app.answers:deliverPage("ans-y", "answer", nil, false)
  app.answers:deliverPage("ans-y", "answer", DOTS[1], false)
  local e = app.dots["ans-y"]
  ok("dots before the app closes", e ~= nil)
  local live0 = FB.live
  UI:close(app)
  ok("closed: no dots, their bitmap freed", next(app.dots) == nil and e.bb.freed == true and FB.live <= live0 - 1)
  local n0, t0 = #calls, e.sp.tick
  K.advance(5)
  ok("closed: no step runs after", #calls == n0 and e.sp.tick == t0, (#calls - n0) .. " redraws")
end)

-- The double ask (Kobo log, 14 Dec): writing in a form's field, then Send --------------------

-- Claude's answer card with a form: a text box and its Send button.
local FORM = 'root = Card([h, form])\nh = CardHeader("Pick a topic and tell me more")\n'
  .. 'form = Form("reply", Buttons([Button("Send", Action([@ToAssistant("Help me with the topic")]), "primary")]), '
  .. '[FormControl("Tell me more", note)])\nnote = TextArea("note", "Write here with the pen", 2)\n'

-- A fresh app with auto-answer on (until auto_off()) and the form card "ans" (Claude's answer).
local no_auto = settings.autoAsk
local function auto_off() settings.autoAsk = no_auto end
local function form_app()
  settings.autoAsk = function() return true end
  local app = new_app({ { "ans", 20, 60, kind = "claude", text = FORM, ink = {} } })
  function app.cardPNG(_, id) return "PNG:" .. tostring(id) end -- (the fake bitmaps make no PNG)
  local c = S.get(app.store.scene, "ans")
  c.page.answer = true
  local s = app.live:get("ans").sheet
  local field, send
  for _, item in ipairs(s.view.items) do
    if item.tap == "write" then field = item end
    if item.tap == "press" then send = item end
  end
  return app, c, field, send
end

-- The screen point of card-local x, y on card c.
local function on_card(app, c, x, y) return C.to_screen(app.cam, c.x + x, c.y + y) end

-- A word written with the pen at card-local x, y of card c (one stroke), the
-- pen then hovering near (its frames keep coming, koreader.pen frame_at).
local function write_on(app, c, x, y)
  local pts = {}
  for i = 0, 8 do
    local sx, sy = on_card(app, c, x + 15 * i, y + ((i % 2 == 0) and 0 or 18))
    pts[#pts + 1] = { sx, sy }
  end
  pen_contact(app, "ink", pts)
  app.pen.frame_at = K.t
  K.advance(1) -- the pen decides the group (a field waits for the next word's strokes)
  app.pen.frame_at = K.t
end

-- The asks posted so far, decoded.
local function ask_bodies()
  local openui = require("openui")
  local out = {}
  for _, a in ipairs(K.streams.asks) do
    local o = openui.json.decode(a.opts.body)
    out[#out + 1] = setmetatable({}, { __index = function(_, k) return openui.js.get(o, k) end })
  end
  return out
end

section(function() -- writing in a field only: never asked about by itself, the field's Send covers it
  local app, c, field = form_app()
  ok("form card: a text box", field ~= nil)
  write_on(app, c, field.x + 10, field.y + 10)
  app.live:sheetOf("ans"):stash()
  local n = 0
  for _, f in pairs(c.page.fields or {}) do n = n + #f.strokes end
  ok("field only: the ink went into the field", n >= 1, n)
  K.advance(5)
  ok("field only: no ask by itself", #K.streams.asks == 0, #K.streams.asks)
  auto_off()
end)

section(function() -- free writing on the card, a field, then Send: one ask, not two
  local app, c, field, send = form_app()
  ok("form card: a text box and a Send button", field ~= nil and send ~= nil)
  -- Free writing on the card (beside the header), then the field.
  write_on(app, c, 150, 14)
  write_on(app, c, field.x + 10, field.y + 10)
  ok("before Send: nothing asked yet (the pen stays near)", #K.streams.asks == 0, #K.streams.asks)
  local sx, sy = on_card(app, c, send.x + send.w / 2, send.y + send.h / 2)
  pen_contact(app, "ink", { { sx, sy }, { sx + 1, sy + 1 } })
  app.pen.frame_at = K.t
  K.advance(0.6)
  local b = ask_bodies()
  ok("Send: the press is asked about", #b == 1 and b[1].page == "ans" and b[1].action ~= nil, #b)
  -- Claude names its answer page (the bridge's reply); the page comes a moment later.
  K.streams.asks[1].opts.on_started("ans-2", "page")
  K.advance(4)
  ok("after the press: no second ask about the same writing", #K.streams.asks == 1, #K.streams.asks)
  ok("no error on the status line", app.hint == nil, app.hint)
  -- The answer streams and ends; new writing on the card is asked about by itself, as before.
  local listen = K.streams.listen.opts
  listen.on_page("ans-2", "answer")
  listen.on_chunk(ANSWER, "ans-2")
  listen.on_page_done("ans-2")
  K.advance(1)
  write_on(app, c, 150, 14)
  app.pen.frame_at = nil -- the pen left
  K.advance(3)
  b = ask_bodies()
  ok("new free writing after the answer: asked about by itself", #b == 2 and b[2].page == "ans" and b[2].auto == true,
    #b)
  auto_off()
end)

-- Answer when I underline (user, 15 Dec) -----------------------------------------------------

-- Screen points along a straight line from (x0, y0) to (x1, y1), every 4 px.
local function line_pts(x0, y0, x1, y1)
  local n = math.max(1, math.floor(math.max(math.abs(x1 - x0), math.abs(y1 - y0)) / 4))
  local pts = {}
  for i = 0, n do pts[#pts + 1] = { x0 + (x1 - x0) * i / n, y0 + (y1 - y0) * i / n } end
  return pts
end

-- A word of handwriting at screen x, y: arches 216 px wide, 40 px tall.
local function word_pts(x, y)
  local pts = {}
  for i = 0, 9 do pts[#pts + 1] = { x + 24 * i, y + ((i % 2 == 0) and 40 or 0) } end
  return pts
end

local function underline_app()
  settings.autoAsk = function() return true end
  settings.answerWhen = function() return "underline" end
  local app = new_app({})
  function app.cardPNG(_, id) return "PNG:" .. tostring(id) end
  return app
end
local function underline_off()
  auto_off()
  settings.answerWhen = function() return "pause" end
end

section(function() -- writing waits however long the pen is away; an underline asks at once
  local app = underline_app()
  pen_contact(app, "ink", word_pts(40, 180))
  app.pen.frame_at = nil -- the pen left
  K.advance(5)
  ok("underline mode: a pause never asks", #K.streams.asks == 0, #K.streams.asks)
  local ink = app.store.scene.cards[1]
  ok("the writing became an ink card", ink ~= nil and ink.page.kind == "blank")
  -- A short dash under it stays ink, and asks nothing.
  pen_contact(app, "ink", line_pts(40, 236, 100, 236))
  app.pen.frame_at = nil
  K.advance(2)
  ok("underline mode: a short dash under the writing asks nothing", #K.streams.asks == 0, #K.streams.asks)
  -- The underline: level, just under the word, most of its width.
  pen_contact(app, "ink", line_pts(40, 238, 250, 240))
  app.pen.frame_at = nil
  K.advance(0.6)
  local b = ask_bodies()
  ok("an underline asks about the writing right away", #b == 1 and b[1].page == ink.id and b[1].underline == true
    and b[1].auto == true and b[1].canvas == true, #b)
  ok("the first ask replaces nothing", b[1] and b[1].replace == nil)
  ok("the underline stays as ink on the card", #ink.page.ink >= 3, #ink.page.ink)
  -- Claude answers with a new card beside the writing.
  K.streams.asks[1].opts.on_started("ans-u", "page")
  local listen = K.streams.listen.opts
  listen.on_page("ans-u", "answer")
  listen.on_chunk(ANSWER, "ans-u")
  listen.on_page_done("ans-u")
  K.advance(1)
  local ans = S.get(app.store.scene, "ans-u")
  ok("the answer is a card linked to the writing", ans ~= nil and ans.from == ink.id)
  -- More writing just under the answered writing (empty canvas, within 12 mm) joins its ink card.
  local n0, cards0 = #ink.page.ink, S.count(app.store.scene)
  local function canvas_stroke(pts)
    local st = {}
    for i, p in ipairs(pts) do
      local cx, cy = C.to_canvas(app.cam, p[1], p[2])
      st[i] = { x = cx, y = cy, t = i * 0.004 }
    end
    return st
  end
  local low = ink.y + ink.h
  local sx, sy = C.to_screen(app.cam, ink.x + 30, low + 40)
  app.target = "canvas"
  local more = { canvas_stroke(word_pts(sx, sy)) }
  app:inkOnCanvas(more, nil)
  ok("writing under an answered question joins its ink card", #ink.page.ink == n0 + 1
    and S.count(app.store.scene) == cards0, #ink.page.ink)
  ok("and asks nothing by itself", #K.streams.asks == 1)
  -- Underlined again: the ask says the answer card is replaced.
  local wb = ink.y + ink.h - 24 -- the ink's bottom (INK_PAD under it)
  local ux, uy = C.to_screen(app.cam, ink.x + 30, wb + 24)
  app:inkOnCanvas({ canvas_stroke(line_pts(ux, uy, ux + 210, uy + 2)) }, nil)
  K.advance(0.6)
  b = ask_bodies()
  ok("the second underline asks again", #b == 2 and b[2].page == ink.id and b[2].underline == true, #b)
  ok("rethink: it names the answer card to replace", b[2] and b[2].replace == "ans-u", b[2] and b[2].replace)
  -- The bridge answers with an edit of that answer card: the same card is drawn again, no new card.
  K.streams.asks[2].opts.on_started("ans-u", "edit")
  local cards1 = S.count(app.store.scene)
  listen.on_page("e-u", "answer", "ans-u")
  listen.on_chunk('root = Card([h2])\nh2 = CardHeader("A better answer")\n', "e-u")
  listen.on_page_done("e-u")
  K.advance(1)
  ok("rethink: no new card", S.count(app.store.scene) == cards1)
  local t = S.get(app.store.scene, "ans-u").page.text
  ok("rethink: the answer card holds only the new answer", t:find("A better answer", 1, true) ~= nil
    and t:find("An answer", 1, true) == nil, t)
  underline_off()
end)

section(function() -- a dot kept on empty canvas joins the word's ink card but is no new writing (as on a card)
  local app = new_app({ { "ink-d", 60, 60 } })
  local c = S.get(app.store.scene, "ink-d")
  local wrote = 0
  local w0 = app.wrote
  function app.wrote(self, id, w)
    wrote = wrote + 1
    return w0(self, id, w)
  end
  local n0 = #c.page.ink
  app.target = "canvas"
  local dot = { { { x = c.x + 100, y = c.y + c.h + 20, w = 3 } } }
  app:inkOnCanvas(dot, { kind = "tap", x = dot[1][1].x, y = dot[1][1].y })
  ok("a dot on empty canvas joins the ink card", #c.page.ink == n0 + 1 and S.count(app.store.scene) == 1)
  ok("and is no new writing (the underline judges the word, not the dot)", wrote == 0, wrote)
  app:inkOnCanvas({ { { x = c.x + 40, y = c.y + c.h + 20, w = 3 }, { x = c.x + 160, y = c.y + c.h + 40, w = 3 } } },
    { kind = "writing" })
  ok("writing there still is", wrote == 1, wrote)
end)

section(function() -- pause mode keeps today's behaviour: an answered ink card takes no new writing
  settings.autoAsk = function() return true end
  local app = new_app({ { "ink-p", 60, 60 } })
  local c = S.get(app.store.scene, "ink-p")
  c.page.answered = true
  local n0 = #c.page.ink
  app.target = "canvas"
  app:inkOnCanvas({ { { x = c.x + 40, y = c.y + c.h + 30, w = 3 }, { x = c.x + 160, y = c.y + c.h + 50, w = 3 } } }, nil)
  ok("pause mode: writing near an answered ink card starts a new card", #c.page.ink == n0
    and S.count(app.store.scene) == 2)
  auto_off()
end)

-- Taps on folds, tabs and rows (user, 15 Dec) -------------------------------------------------

-- Claude's answer card with an Accordion (its second item longer), Tabs and a
-- list row with an action but no label; card "under" sits right under it
-- (the gap), card "aside" in another column.
local FOLDS = 'root = Card([acc, tabs, list])\n'
  .. 'acc = Accordion([AccordionItem("a", "One", [TextContent("first")]), AccordionItem("b", "Two", '
  .. '[TextContent("second, line one"), TextContent("second, line two"), TextContent("second, line three")])])\n'
  .. 'tabs = Tabs([TabItem("x", "Left", [TextContent("left side")]), TabItem("y", "Right", '
  .. '[TextContent("right side"), TextContent("more on the right")])])\n'
  .. 'list = ListBlock([ListItem("Go on", "a row with an action", null, null, @ToAssistant("go on"))])\n'

local CARD_GAP = require("eink.bleed").CARD_GAP

local asker_resend = require("koreader.asker").RESEND

local function folds_app()
  settings.autoAsk = function() return true end
  local app = new_app({ { "ans", 20, 60, kind = "claude", text = FOLDS, ink = {} }, { "under", 20, 4000 },
    { "aside", 3000, 4000 } })
  function app.cardPNG(_, id) return "PNG:" .. tostring(id) end
  local scene = app.store.scene
  local c = S.get(scene, "ans")
  c.page.answer = true
  app.live:get("ans")
  app.cache:render(c)
  -- "under" right under the answer (the gap), "aside" level with it, far to the right.
  local u = S.get(scene, "under")
  S.move(scene, "under", u.x, u.y + (c.pb.y + c.pb.h + CARD_GAP) - u.pb.y)
  local a = S.get(scene, "aside")
  S.move(scene, "aside", a.x, a.y + (u.pb.y - a.pb.y))
  app.cam.x, app.cam.y = c.x - 16, c.y - 16
  app.viewer:recompose()
  return app, c
end

local function item_of(app, id)
  for _, it in ipairs(app.live:sheetOf("ans").view.items) do
    if it.id == id then return it end
  end
end

-- A finger tap on the middle of item `id` of the answer card.
local function tap_item(app, c, id)
  local it = item_of(app, id)
  local x, y = on_card(app, c, it.x + math.min(it.w / 2, 60), it.y + it.h / 2)
  tap(app, x, y)
  K.advance(0.6)
end

local function bottom(c) return c.pb.y + c.pb.h end

section(function() -- a fold opens and closes on a finger tap; the cards below go down and come back up
  local app, c = folds_app()
  local scene = app.store.scene
  local u, a = S.get(scene, "under"), S.get(scene, "aside")
  local u0, a0, h0 = u.y, a.y, c.h
  ok("folds: the first item is open, the second has a fold tap", item_of(app, "fold:acc:2") ~= nil
    and item_of(app, "fold:acc:2").page == 2)
  local calls = watch_redraws(app)
  local ink0 = #c.page.ink
  tap_item(app, c, "fold:acc:2")
  ok("tap: the second item opens (kept in the card's page)", c.page.selected and c.page.selected.acc == 2,
    c.page.selected and tostring(c.page.selected.acc))
  ok("tap: the card grew", c.h > h0, c.h .. " vs " .. h0)
  ok("tap: the card under it went down to the gap under it", math.abs(u.pb.y - (bottom(c) + CARD_GAP)) < 1e-6,
    u.pb.y .. " vs " .. (bottom(c) + CARD_GAP))
  ok("tap: the card in another column stays", a.y == a0)
  ok("tap: one refresh, covering the card and the moved card", #calls == 1 and calls[1].cr
    and calls[1].cr.y <= c.pb.y and calls[1].cr.y + calls[1].cr.h >= bottom(u) - 1e-6, #calls)
  ok("tap: no ink kept, nothing asked", #c.page.ink == ink0 and #K.streams.asks == 0, #K.streams.asks)
  K.advance(5)
  ok("tap: no auto-answer after it", #K.streams.asks == 0, #K.streams.asks)
  -- The open item's tap closes it: the card shrinks and the card under it comes back up.
  local grown = c.h
  calls = watch_redraws(app)
  tap_item(app, c, "fold:acc:2")
  ok("tap again: the item closes", c.page.selected.acc == 0)
  ok("tap again: the card is shorter than with one item open", c.h < h0 and c.h < grown, c.h .. " vs " .. h0)
  ok("tap again: the card under it came up to the gap under it", math.abs(u.pb.y - (bottom(c) + CARD_GAP)) < 1e-6
    and u.y < u0, u.pb.y .. " vs " .. (bottom(c) + CARD_GAP))
  ok("tap again: one refresh", #calls == 1, #calls)
  -- Open the first again: the card and the card under it are back where they started.
  tap_item(app, c, "fold:acc:1")
  ok("the first item again: the card and the card under it are as they were", c.h == h0 and u.y == u0,
    c.h .. "/" .. h0 .. " " .. u.y .. "/" .. u0)
  auto_off()
end)

section(function() -- tabs switch on a tap; the shown page is saved and drawn the same without a live sheet
  local app, c = folds_app()
  local u = S.get(app.store.scene, "under")
  tap_item(app, c, "tab:tabs:2")
  ok("tabs: the second tab shows", c.page.selected and c.page.selected.tabs == 2)
  ok("tabs: the card under it keeps the gap", u.pb.y >= bottom(c) + CARD_GAP - 1e-6)
  local h = c.h
  -- Saved: the page file keeps it.
  app.store:flush(app.cam)
  local d = doc.load("/canvas", fs, "canvas")
  local p
  for _, q in ipairs(d.pages) do if q.id == "ans" then p = q end end
  doc.load_page(d, p, "/canvas", fs)
  ok("tabs: the page file keeps the tab shown", p.selected and p.selected.tabs == 2)
  -- Drawn from its page alone (no live sheet), the card is the same.
  app.live:close("ans")
  local lay = require("koreader.canvas.card").layout(c, app.library)
  ok("tabs: laid out from the page, the card has the same height", lay.h == h, lay.h .. " vs " .. h)
  auto_off()
end)

section(function() -- a pen tap on a fold title folds too, and keeps no ink
  local app, c = folds_app()
  local it = item_of(app, "fold:acc:2")
  local x, y = on_card(app, c, it.x + 40, it.y + it.h / 2)
  pen_contact(app, "ink", { { x, y }, { x + 1, y + 1 } })
  app.pen.frame_at = nil
  K.advance(3)
  ok("pen tap: the second item opens", c.page.selected and c.page.selected.acc == 2)
  app.live:sheetOf("ans"):stash()
  ok("pen tap: no ink kept, nothing asked", #c.page.ink == 0 and #K.streams.asks == 0, #c.page.ink)
  auto_off()
end)

section(function() -- a list row with an action and no label is a press: the next turn
  local app, c = folds_app()
  local row
  for _, it in ipairs(app.live:sheetOf("ans").view.items) do
    if it.tap == "press" then row = it end
  end
  ok("row: a press", row ~= nil)
  local x, y = on_card(app, c, row.x + 30, row.y + row.h / 2)
  tap(app, x, y)
  K.advance(0.6)
  local b = ask_bodies()
  ok("row: the tap is asked about as a press", #b == 1 and b[1].page == "ans" and b[1].action ~= nil, #b)
  auto_off()
end)

-- While a card streams the canvas shows its waiting dots only (user, 15 Dec):
-- no "Claude is writing" pen scribble, and no fast refresh for one. The paper
-- app keeps its scribble (tests/sheet.lua).
section(function()
  local app = new_app({ { "ink-a", 60, 60 } })
  app.answers:deliverPage("ans-s", "answer", nil, false)
  local ac = S.get(app.store.scene, "ans-s")
  app.cam.x, app.cam.y = ac.x - 32, ac.y - 32
  app.viewer:recompose()
  app.answers:deliverPage("ans-s", "answer", DOTS[1], false)
  local s = app.live:sheetOf("ans-s")
  local calls = watch_redraws(app)
  K.advance(3)
  ok("streaming: the card's sheet writes, its dots show", s.writing == true and app.dots["ans-s"] ~= nil)
  ok("streaming: no pen scribble on the canvas", s:penShown() == nil)
  local fast = 0
  for _, c in ipairs(calls) do if c.kind == "ink" then fast = fast + 1 end end
  ok("streaming: no fast refresh for a scribble", fast == 0, fast)
end)

-- A press while Claude still answers (user, 15 Dec): taken, it waits and goes
-- out once Claude is free; no "Claude is still answering" refusal.
section(function()
  local app, c, _, send = form_app()
  auto_off()
  local listen = K.streams.listen.opts
  listen.on_page("other", "agent") -- Claude writes another page
  ok("busy: Claude writes a page", app.remote:busy())
  local sx, sy = on_card(app, c, send.x + send.w / 2, send.y + send.h / 2)
  tap(app, sx, sy)
  K.advance(0.6)
  ok("busy: the press is taken (no refusal hint)", app.hint == nil, tostring(app.hint))
  ok("busy: nothing sent yet, the press waits", #K.streams.asks == 0 and app.remote.asking ~= nil
    and app.remote.asking.action == true, #K.streams.asks)
  ok("busy: the spinner shows while it waits", next(app.spins) ~= nil)
  tap(app, sx, sy)
  K.advance(0.6)
  ok("busy: a second press is not taken", #K.streams.asks == 0 and app.remote.queued == nil)
  listen.on_page_done("other")
  K.advance(require("koreader.remote").BUSY_RETRY + 0.5)
  local b = ask_bodies()
  ok("free: the press goes out, once", #b == 1 and b[1].page == "ans" and b[1].action ~= nil, #b)
end)

-- Every other tap kind on a canvas card (user, 15 Dec): a finger tap on an
-- option, a check box or switch, a slider, a follow-up and a button does on
-- the canvas what it does on paper, and the card is drawn again.
section(function()
  local js = require("openui").js
  local function page_text(name)
    local f = assert(io.open(L.ROOT .. "/tests/fixtures/pages/" .. name .. ".oui", "rb"))
    local text = f:read("*a")
    f:close()
    return text
  end
  local done = {}
  for _, name in ipairs({ "gallery/2-forms", "gallery/4-more-forms", "gallery/3-data" }) do
    local app = new_app({ { "f", 20, 60, kind = "claude", text = page_text(name), ink = {} } })
    function app.cardPNG(_, id) return "PNG:" .. tostring(id) end
    local c = S.get(app.store.scene, "f")
    c.page.answer = true
    local s = app.live:get("f").sheet
    app.cache:render(c)
    local tried = {}
    for _, kind in ipairs({ "choose", "toggle", "slide", "follow", "press" }) do
      local it
      for _, x in ipairs(s.view.items) do
        if x.tap == kind and not it then
          local n = x.target and s.session:node(x.target)
          if kind ~= "choose" or (n and n.value ~= x.value) then it = x end
        end
      end
      if it and not tried[kind] then
        tried[kind] = true
        -- The view on the item, so the tap lands on it.
        app.cam.x, app.cam.y = c.x - 16, c.y + it.y - 120
        app.viewer:recompose()
        local node = s.session:node(it.target or it.id)
        local before = node and node.value
        local rev, asks = c.page.rev or 0, #K.streams.asks
        K.advance(asker_resend + 1) -- one press per page within RESEND s
        local x, y = on_card(app, c, it.x + math.min(10, it.w / 2), it.y + it.h / 2)
        tap(app, x, y)
        K.advance(0.6)
        local good
        if kind == "choose" then
          good = s.session:node(it.target).value == it.value
        elseif kind == "toggle" then
          local v = s.session:node(it.target).value
          local old = js.is_object(before) and js.get(before, it.name) == true
          good = js.is_object(v) and (js.get(v, it.name) == true) ~= old
        elseif kind == "slide" then
          local v = s.session:node(it.id).value
          good = js.is_array(v) and v[1] ~= (js.is_array(before) and before[1] or nil)
        else
          -- Sent, or (after a follow-up still unanswered on this page) waiting for Claude.
          good = #K.streams.asks == asks + 1 or app.remote:pressWaits()
        end
        ok(name .. ": a finger tap on a " .. kind .. " item acts", good)
        ok(name .. ": the card is drawn again after a " .. kind, kind == "press" or kind == "follow"
          or (c.page.rev or 0) > rev)
        done[kind] = true
      end
    end
  end
  ok("every tap kind but write was tried", done.choose and done.toggle and done.slide and done.follow and done.press)
end)

-- Ink that starts just outside a card (user, 16 Dec): a group decided on
-- empty canvas whose ink touches a card is that card's ink, decided there; a
-- new ink card never covers another card.
local FOLLOW = 'root = Card([t, f])\nt = TextContent("Some answer text.")\nf = FollowUpBlock([a, b])\n'
  .. 'a = FollowUpItem("Gift ideas under 20?")\nb = FollowUpItem("A simple Christmas menu?")\n'

section(function()
  local app = new_app({ { "ans", 60, 60, kind = "claude", text = FOLLOW, ink = {} } })
  function app.cardPNG(_, id) return "PNG:" .. tostring(id) end
  local c = S.get(app.store.scene, "ans")
  c.page.answer = true
  local s = app.live:get("ans").sheet
  app.cache:render(c)
  local rows = {}
  for _, it in ipairs(s.view.items) do
    if it.tap == "follow" then rows[#rows + 1] = it end
  end
  ok("outside: the answer has two follow-up rows", #rows == 2, #rows)
  local function ink_n()
    local sh = app.live:sheetOf("ans")
    sh:stash()
    return #c.page.ink
  end
  local function settle()
    app.pen.frame_at = nil
    K.advance(1)
  end
  -- A strike from 20 px left of the card across the first follow-up's text.
  local r = rows[1]
  local ry = r.y + r.h / 2
  local x0, y = on_card(app, c, -20, ry)
  local x1 = on_card(app, c, r.x + 200, ry)
  pen_contact(app, "ink", line_pts(x0, y, x1, y + 2))
  settle()
  ok("outside: a strike that starts left of the card makes no new card", S.count(app.store.scene) == 1,
    S.count(app.store.scene))
  ok("outside: the strike is the answer card's ink", ink_n() == 1, ink_n())
  -- A scribble over it, also starting outside the card, scrubs it out there.
  local zig = {}
  for i = 0, 8 do
    local zx = (i % 2 == 0) and x0 - 4 or x1 + 4
    zig[#zig + 1] = { zx, y - 12 + i * 3 }
  end
  local pts = {}
  for i = 2, #zig do
    local seg = line_pts(zig[i - 1][1], zig[i - 1][2], zig[i][1], zig[i][2])
    for k = (i == 2) and 1 or 2, #seg do pts[#pts + 1] = seg[k] end
  end
  pen_contact(app, "ink", pts)
  settle()
  ok("outside: a scribble that starts outside the card scrubs the strike", ink_n() == 0
    and S.count(app.store.scene) == 1, ink_n())
  -- A lens round the second follow-up, its left tip 20 px left of the card: it follows.
  r = rows[2]
  local cx, cy = on_card(app, c, r.x + r.w / 2, r.y + r.h / 2)
  local left = on_card(app, c, -20, 0)
  local a, b = cx - left, 40 -- a lens about 360 x 80 px: a loop round the row's line of text
  local lens = {}
  for k = 0, 60 do
    local th = math.pi + 2 * math.pi * 1.05 * k / 60
    local sy = math.sin(th)
    lens[#lens + 1] = { cx + a * math.cos(th), cy + b * sy * math.abs(sy) ^ 0.3 }
  end
  ok("outside: the lens is on the screen", lens[1][1] >= app.vrect.x and cx + a < app.vrect.x + app.vrect.w,
    lens[1][1] .. " " .. (cx + a))
  local asks = #K.streams.asks
  K.advance(asker_resend + 1)
  pen_contact(app, "ink", lens)
  settle()
  ok("outside: a lens that starts outside the card follows the follow-up",
    #K.streams.asks == asks + 1 or app.remote:pressWaits(), #K.streams.asks)
  ok("outside: the lens makes no card and keeps no ink", S.count(app.store.scene) == 1 and ink_n() == 0, ink_n())
  -- A word written left of the card, not touching it: a new ink card, under the answer card.
  app.cam.x = c.x - 200
  app.viewer:recompose()
  local wx, wy = on_card(app, c, -20 - 8 - 60, 20)
  local word = {}
  for i = 0, 5 do word[#word + 1] = { wx - 10 * (5 - i), wy + ((i % 2 == 0) and 30 or 0) } end
  pen_contact(app, "ink", word)
  settle()
  local ink
  for _, k in ipairs(app.store.scene.cards) do
    if k.id ~= "ans" then ink = k end
  end
  ok("outside: writing that touches no card is a new ink card", ink ~= nil and ink.page.kind == "blank"
    and ink_n() == 0)
  ok("outside: the new ink card overlaps the answer card (its smallest width)", ink and G.overlaps(ink, c))
  ok("outside: and lies under it, so it covers nothing", ink and S.z(app.store.scene, ink.id)
    < S.z(app.store.scene, "ans"))
  local hx, hy = on_card(app, c, 4, 4)
  ok("outside: a pen down on the answer card there still hits the answer", app:cardAt(hx, hy) == "ans")
end)

T.done()
