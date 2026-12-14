-- Checks the canvas's live cards and its bridge glue (phase P5) without
-- KOReader: hosts/koreader/canvas/live.lua and answers.lua with the real
-- sheet, asker, remote, store (in-memory files), card layout and refresh
-- planner, and fakes for the network (koreader.stream), the clock, the
-- bitmaps and the painter (tests/fake_koreader.lua).
--
--   - an answer page to an asked card becomes a new card in the free region
--     beside it (eink.canvas.place regions, choose), linked to it (from);
--   - D20: the answer starts on the screen but takes its size from the free
--     space between cards: near the screen's edge it keeps FIT_MAX and
--     reaches past the edge; it is never made narrower to fit the screen;
--     with no region on the screen, a free place in view at full width;
--   - its pieces stream into the card's sheet; when it is whole, the cards
--     below that it now covers move down (D5);
--   - an agent's page goes to a free place in the view;
--   - an edit of a card is merged into it and reported with its text;
--   - auto-answer: new writing on an ink card is asked about with
--     "canvas": true once the pen has been away AUTO_ASK_PAUSE s;
--   - the spinner: from the ask, at the place the answer card then takes,
--     until the page (or an edit) starts; no ask pending after an error or
--     a cancel; the reading sign waits while it shows; the answer goes where
--     its spinner was even after a pan, and moves only for a card that came
--     onto that place meanwhile.
--
-- Usage: luajit tests/canvas_answers.lua   or   lua tests/canvas_answers.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/canvas_lib.lua")
package.path = L.ROOT .. "/hosts/?.lua;" .. L.ROOT .. "/tests/?.lua;" .. package.path
local build = jit and "luajit" or (_VERSION == "Lua 5.5" and "lua" or nil)
if build then package.cpath = L.ROOT .. "/build/clay/" .. build .. "/?.so;" .. package.cpath end

local K = require("fake_koreader").install()
package.preload["logger"] = function() return { info = function() end, dbg = function() end, warn = function() end } end
package.preload["ffi/blitbuffer"] = function()
  local BB = { TYPE_BB8 = 8, COLOR_WHITE = 0xFF, COLOR_BLACK = 0 }
  function BB.new(w, h, t)
    return { w = w, h = h, t = t, getWidth = function(s) return s.w end, getHeight = function(s) return s.h end,
      fill = function() end, paintRect = function() end, blitFrom = function() end, free = function() end }
  end
  return BB
end
package.preload["datastorage"] = function() return { getDataDir = function() return "/tmp" end } end
package.preload["ui/geometry"] = function() return { new = function(_, t) return t end } end
package.preload["device"] = function()
  return { screen = { DEVICE_ROTATED_UPRIGHT = 0, getTouchRotation = function() return 0 end,
    bb = { paintRect = function() end } } }
end
package.preload["koreader.paper_app"] = function() return { SCALE = 1.0, SPACE = 0.85, CHROME = 0.85, STATUS = 0.75 } end

local openui = require("openui")
local json = openui.json
local S = require("eink.canvas.scene")
local C = require("eink.canvas.camera")
local G = require("eink.canvas.geom")
local kpen = require("koreader.pen")
local card = require("koreader.canvas.card")
local cache = require("koreader.canvas.cache")
local store = require("koreader.canvas.store")
local live = require("koreader.canvas.live")
local answers = require("koreader.canvas.answers")

local T = L.suite("canvas_answers")
local ok = T.ok

local function read(path)
  local f = assert(io.open(L.ROOT .. "/" .. path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end
local lib = assert(openui.library(read("examples/library/openui-chat.json")))

-- A decoded JSON body (openui.json gives JS values) as a plain table, one level deep.
local function decode(text)
  local o = json.decode(text)
  return setmetatable({}, { __index = function(_, k) return openui.js.get(o, k) end })
end

local function memfs()
  local files = {}
  local fs = {}
  function fs.read(path) return files[path] end
  function fs.write(path, data) files[path] = data; return true end
  function fs.remove(path) files[path] = nil; return true end
  function fs.rename(a, b) files[b], files[a] = files[a], nil; return true end
  function fs.mkdir() return true end
  function fs.list() return {} end
  return fs
end

-- A canvas app with only what live.lua and answers.lua use.
local function make_host(o)
  o = o or {}
  K.reset()
  local host = { closed = false, answer_of = {}, logs = {}, redraws = {}, changed = {}, wrote_ids = {}, spins = {},
    spin_log = {} }
  host.store = store.open{ dir = "/c", fs = memfs(), schedule = function() end, unschedule = function() end,
    clock = function() return 0 end }
  host.library = lib
  host.vrect = { x = 0, y = 96, w = 1264, h = 1504 }
  host.cam = C.new{ x = 0, y = 0, w = 1264, h = 1504, ox = 0, oy = 96 }
  host.settings = { autoAsk = function() return o.auto == true end, bridgeUrl = function() return "http://b:1" end }
  host.pen = kpen.new{ widget = host, paint_kept = false }
  host.cache = cache.new{ render = function(c) return card.render(c, lib, host.store.scene, host.live:sheetOf(c.id)) end }
  host.live = live.new{ host = host }
  host.answers = answers.new{ host = host }
  function host:log(...) self.logs[#self.logs + 1] = table.concat({ ... }, " ") end
  function host:warn(...) self:log("WARN", ...) end
  function host:redraw(cr, kind) self.redraws[#self.redraws + 1] = { cr = cr, kind = kind } end
  -- As koreader.canvas.app cardsMoved: saved, their answer regions found again.
  function host:cardsMoved(ids)
    self.moved = self.moved or {}
    self.moved[#self.moved + 1] = table.concat(ids, ",")
    self.store:changed(nil, self.cam)
    self.live:moved(ids)
  end
  function host:dirtyStatus() end
  function host:cardPNG(id) return "PNG:" .. tostring(id) end
  function host:hostEvent() end
  function host:mayPress() return true end
  function host:cardChanged(id, kind)
    self.changed[#self.changed + 1] = kind
    self.live:sync(id)
  end
  function host:wrote(id)
    self.wrote_ids[#self.wrote_ids + 1] = id
    local e = self.live:get(id)
    if e and e.asker then e.asker:wrote() end
  end
  function host:answerOf(answer, id)
    self.answers:started(answer)
    self.answer_of[answer] = id
  end
  function host:noteAsk(id)
    self.asked = id
    self.answers:asked(id)
  end
  -- The spinner, as koreader.canvas.app keeps it (no drawing here).
  function host:spinStart(key, id, x, y)
    self:spinStop()
    self.spins[key] = { key = key, card = id, x = x, y = y }
    self.spin_log[#self.spin_log + 1] = "start " .. key
    self.live:updateReading()
  end
  function host:spinStop()
    for k in pairs(self.spins) do
      self.spins[k] = nil
      self.spin_log[#self.spin_log + 1] = "stop " .. k
    end
  end
  function host:spinning(id)
    for _, e in pairs(self.spins) do if e.card == id then return true end end
    return false
  end
  host.answers:start()
  return host, K.streams.listen.opts
end

local ANSWER = 'root = Card([h, t])\nh = CardHeader("Hello")\nt = TextContent("An answer beside the writing, '
  .. 'long enough to wrap onto a few lines of the card so that it grows.")\n'

-- An ink card (handwriting only) at x, y.
local function ink_card(host, id, x, y)
  local strokes = { { { x = 24, y = 24, w = 3 }, { x = 200, y = 60, w = 3 } }, { { x = 30, y = 70, w = 3 }, { x = 180, y = 90, w = 3 } } }
  return host.store:addCard{ id = id, kind = "blank", x = x, y = y, w = 320, h = 120, ink = strokes,
    size = { min_w = 320, max_w = 800 } }
end

do -- an answer page to an asked card: beside it, linked, streamed, whole
  local host, listen = make_host()
  local ink = ink_card(host, "ink-1", 40, 200)
  host.asked = "ink-1"
  listen.on_page("ab-1", "answer")
  local a = S.get(host.store.scene, "ab-1")
  ok("the answer is a card on the canvas", a ~= nil and a.page.answer == true)
  ok("the answer answers the asked card (from, D15)", a and a.from == "ink-1")
  ok("the answer is beside the writing: right of it, no overlap", a and a.x >= ink.x + ink.w
    and not G.overlaps(a.pb, ink.pb, 0), a and (a.x .. "," .. a.y))
  ok("the answer is in the view", a and G.inside(a.pb, C.view(host.cam)))
  listen.on_chunk(ANSWER:sub(1, 30), "ab-1")
  listen.on_chunk(ANSWER:sub(31), "ab-1")
  ok("its pieces reach the card's page", a and a.page.text == ANSWER)
  listen.on_page_done("ab-1")
  K.advance(2)
  ok("whole: done, and `have` is the page", a and a.page.done == true and host.store.store.doc.have == "ab-1")
  ok("whole: the card was laid out (a real height)", a and a.h > 96, a and a.h)
  local linked = S.linked(host.store.scene, "ink-1")
  ok("linked: the ink card's answers", #linked == 1 and linked[1] == "ab-1")
  local redrawn = 0
  for _, r in ipairs(host.redraws) do if G.overlaps(r.cr, a.pb, 0) then redrawn = redrawn + 1 end end
  ok("the card was redrawn while it streamed", redrawn >= 2, redrawn)
end

do -- a growing answer pushes the cards below it down (D5)
  local host, listen = make_host()
  ink_card(host, "ink-1", 40, 200)
  host.asked = "ink-1"
  -- A card right under where the answer will go.
  local r = host.live:region("ink-1")
  local below = host.store:addCard{ id = "below", kind = "claude", x = r.box.x + 20, y = r.box.y + 260, w = 400, h = 200,
    size = { w = 400 } }
  host.live.entries["ink-1"] = nil -- the region is computed again with the new card
  listen.on_page("ab-2", "answer")
  local a = S.get(host.store.scene, "ab-2")
  local y0 = below.y
  local long = "root = Card([h, a, b, c, d])\nh = CardHeader(\"Long\")\n"
  for _, n in ipairs({ "a", "b", "c", "d" }) do
    long = long .. n .. ' = TextContent("A long paragraph that wraps over several lines of the answer card, so that '
      .. 'the card grows well past the room the region had above the card below it.")\n'
  end
  listen.on_chunk(long, "ab-2")
  -- Review bug 6: a card pushed down kept the answer region it had cached where it was.
  local be = host.live:get("below")
  local stale = { stale = true }
  be.region = stale
  listen.on_page_done("ab-2")
  K.advance(2)
  ok("pushed down: host cardsMoved for the cards it moved", host.moved and host.moved[#host.moved] == "below",
    host.moved and host.moved[#host.moved])
  ok("pushed down: the card's cached answer region is found again", be.region ~= stale)
  ok("the answer covers where the card below was", a and a.pb.y + a.pb.h > y0, a and (a.pb.y + a.pb.h))
  ok("the card below moved down, clear of the answer", below.y > y0 and not G.overlaps(a.pb, below.pb, 0),
    below.y - y0)
  local pushed = false
  for _, l in ipairs(host.logs) do if l:find("pushed down", 1, true) then pushed = true end end
  ok("the push is logged", pushed)
end

local LONG = "root = Card([h, a, b, c, d])\nh = CardHeader(\"What I can tell you about this\")\n"
for _, n in ipairs({ "a", "b", "c", "d" }) do
  LONG = LONG .. n .. ' = TextContent("A long paragraph that wraps over several lines of the answer card, so that '
    .. 'the card takes its widest width and grows well down the canvas.")\n'
end

do -- D20: writing near the screen's right edge: the answer keeps FIT_MAX and reaches past the edge
  local host, listen = make_host()
  local ink = ink_card(host, "ink-r", 600, 200)
  host.asked = "ink-r"
  local view = C.view(host.cam)
  local room = host.live:space("ink-r")
  ok("edge: the room told to Claude is the real free width (FIT_MAX)", room and room.width == S.FIT_MAX,
    room and room.width)
  listen.on_page("ab-r", "answer")
  local a = S.get(host.store.scene, "ab-r")
  ok("edge: the answer is right of the writing", a and a.pb.x >= ink.pb.x + ink.pb.w and not G.overlaps(a.pb, ink.pb, 0),
    a and (a.x .. "," .. a.y))
  ok("edge: its top left is on the screen", a and a.pb.x >= view.x and a.pb.x < view.x + view.w
    and a.pb.y >= view.y and a.pb.y < view.y + view.h)
  ok("edge: it may be FIT_MAX wide (not cut at the screen)", a and a.size.max_w == S.FIT_MAX, a and a.size.max_w)
  listen.on_chunk(LONG, "ab-r")
  listen.on_page_done("ab-r")
  K.advance(2)
  ok("edge: whole, it is FIT_MAX wide and reaches past the screen's right edge", a and a.w == S.FIT_MAX
    and a.pb.x + a.pb.w > view.x + view.w, a and (a.w .. " wide, right " .. (a.pb.x + a.pb.w)))
end

do -- D20: writing near the bottom: the room below is not capped by the screen
  local host = make_host()
  ink_card(host, "ink-b", 40, 1200)
  local r = host.live:region("ink-b")
  local view = C.view(host.cam)
  ok("bottom: the region starts on the screen", r and r.inview and r.box.y < view.y + view.h, r and r.side)
  ok("bottom: its room goes past the screen's bottom", r and r.box.y + r.box.h > view.y + view.h,
    r and (r.box.y + r.box.h))
end

do -- no region beside the asked card on the screen (the user panned away): a free place in view, full width
  local host, listen = make_host()
  local ink = ink_card(host, "ink-p", 40, 200)
  host.asked = "ink-p"
  C.pan(host.cam, -2400, 0) -- the view now shows canvas x 2400..3664
  local regions = require("eink.canvas.place").regions(host.store.scene, "ink-p", C.view(host.cam))
  local inview = false
  for _, r in ipairs(regions) do if r.inview then inview = true end end
  listen.on_page("ab-p", "answer")
  local a = S.get(host.store.scene, "ab-p")
  ok("panned away: no region on the screen (the case is set up right)", not inview)
  ok("panned away: the answer is in the view, linked, clear of the writing", a and a.from == "ink-p"
    and G.inside(a.pb, C.view(host.cam)) and not G.overlaps(a.pb, ink.pb, 0), a and (a.x .. "," .. a.y))
  ok("panned away: at full width (never narrower for the view)", a and a.size.max_w == S.FIT_MAX, a and a.size.max_w)
end

do -- the view has room only for a narrow card: the answer is not made narrower to fit it
  local host, listen = make_host()
  ink_card(host, "ink-n", 40, 200)
  host.asked = "ink-n"
  C.pan(host.cam, -2400, 0)
  local view = C.view(host.cam)
  -- A card fills the view but a strip 340 px wide at its left.
  host.store:addCard{ id = "wall", kind = "claude", x = view.x + 340, y = view.y - 200, w = 1200, h = 2000,
    size = { w = 1200 } }
  listen.on_page("ab-n", "answer")
  local a = S.get(host.store.scene, "ab-n")
  ok("narrow view: the answer keeps FIT_MAX", a and a.size.max_w == S.FIT_MAX, a and a.size.max_w)
  ok("narrow view: clear of the cards", a and not G.overlaps(a.pb, S.get(host.store.scene, "wall").pb, 0)
    and not G.overlaps(a.pb, S.get(host.store.scene, "ink-n").pb, 0))
end

do -- an agent's page goes to a free place in the view
  local host, listen = make_host()
  ink_card(host, "ink-1", 40, 200)
  listen.on_page("ag-1", "agent")
  local c = S.get(host.store.scene, "ag-1")
  ok("an agent's page: a card, not linked, not an answer", c and c.from == nil and not c.page.answer)
  ok("an agent's page: in the view, clear of the other cards", c and G.inside(c.pb, C.view(host.cam))
    and not G.overlaps(c.pb, S.get(host.store.scene, "ink-1").pb, 0))
end

do -- an edit of a card: merged, drawn, reported with its text
  local host, listen = make_host()
  local c = host.store:addCard{ id = "pg", kind = "claude", x = 0, y = 0, w = 600, h = 200,
    text = 'root = Card([h])\nh = CardHeader("Before")\n', done = true, size = { w = 600 } }
  listen.on_page("e-1", "answer", "pg")
  listen.on_chunk('```openui-edit\nroot = Card([h, n])\nn = TextContent("Added by an edit")\n```\n', "e-1")
  listen.on_page_done("e-1")
  K.advance(1)
  ok("the edit is merged into the card", c.page.text:find("Added by an edit", 1, true) ~= nil, c.page.text)
  local rep
  for _, p in ipairs(K.streams.pushes) do
    if p.url:find("/kobo/page", 1, true) then rep = decode(p.body) end
  end
  ok("the edit is reported with the merged text and the card's PNG", rep and rep.page == "pg" and rep.edit == "e-1"
    and rep.text == c.page.text and rep.png == "PNG:pg")
  listen.on_page("e-2", "answer", "nope")
  listen.on_chunk("```openui-edit\nroot = Card([])\n```\n", "e-2")
  listen.on_page_done("e-2")
  local refused
  for _, p in ipairs(K.streams.pushes) do
    local b = decode(p.body)
    if b.edit == "e-2" then refused = b end
  end
  ok("an edit of an unknown card is refused and reported", refused and refused.editError ~= nil)
end

do -- auto-answer: an ink card with new writing is asked about, with "canvas": true
  local host = make_host({ auto = true })
  ink_card(host, "ink-9", 40, 200)
  host:wrote("ink-9")
  K.advance(3)
  local a = K.streams.asks[1]
  local body = a and decode(a.opts.body)
  ok("auto-answer: one ask went out", a ~= nil)
  ok("auto-answer: about the ink card, auto, canvas", body and body.page == "ink-9" and body.auto == true
    and body.canvas == true and body.kind == "blank")
  local space = body and body.space
  ok("auto-answer: the card's PNG and the room of its region", body and body.png == "PNG:ink-9" and space
    and openui.js.get(space, "width") >= S.FIT_MIN and openui.js.get(space, "width") <= S.FIT_MAX)
  ok("auto-answer: the asked card is noted (its answer goes beside it)", host.asked == "ink-9")
end

local function only_spin(host)
  local found
  for _, e in pairs(host.spins) do
    if found then return nil end
    found = e
  end
  return found
end

do -- the spinner: from the ask to the page's start, at the answer's place; the reading sign waits
  local host, listen = make_host({ auto = true })
  ink_card(host, "ink-9", 40, 200)
  host:wrote("ink-9")
  K.advance(3)
  local sp = only_spin(host)
  ok("spinner: one at the ask", sp ~= nil and sp.card == "ink-9" and sp.key == "ink-9#1", sp and sp.key)
  ok("spinner: the ask is pending", host.answers:pending() == true)
  local s = host.live:sheetOf("ink-9")
  ok("spinner: the reading sign waits while it shows", s and not s.reading)
  -- The bridge's reply, then the page through the listen.
  K.streams.asks[1].opts.on_started("ab-9", "page")
  ok("spinner: still pending once the page is named", host.answers:pending() == true and only_spin(host) ~= nil)
  listen.on_page("ab-9", "answer")
  local a = S.get(host.store.scene, "ab-9")
  ok("spinner: gone when the page starts", next(host.spins) == nil
    and host.spin_log[#host.spin_log] == "stop ink-9#1", table.concat(host.spin_log, ", "))
  ok("spinner: it was where the answer card went", a and sp and a.x == sp.x and a.y == sp.y,
    a and sp and string.format("card %d,%d spinner %d,%d", a.x, a.y, sp.x, sp.y))
end

do -- the spinner: an edit's start ends it; an error or a cancel leaves no ask pending
  local host, listen = make_host({ auto = true })
  ink_card(host, "ink-5", 40, 200)
  host:wrote("ink-5")
  K.advance(3)
  ok("edit: a spinner", only_spin(host) ~= nil)
  K.streams.asks[1].opts.on_started("ink-5", "edit")
  listen.on_page("e-5", nil, "ink-5")
  ok("edit: gone when the edit starts", next(host.spins) == nil)

  local h2 = make_host({ auto = true })
  ink_card(h2, "ink-6", 40, 200)
  h2:wrote("ink-6")
  K.advance(3)
  ok("error: a spinner", only_spin(h2) ~= nil and h2.answers:pending())
  K.streams.asks[1].opts.on_error("502 the source failed")
  ok("error: no ask pending (the app's next frame removes it)", h2.answers:pending() == false)

  local h3 = make_host({ auto = true })
  ink_card(h3, "ink-7", 40, 200)
  h3:wrote("ink-7")
  K.advance(3)
  ok("cancel: a spinner", only_spin(h3) ~= nil)
  h3.remote:cancelAsk()
  ok("cancel: no ask pending", h3.answers:pending() == false)

  local h4 = make_host({ auto = true })
  ink_card(h4, "ink-8", 40, 200)
  h4:wrote("ink-8")
  K.advance(3)
  K.streams.asks[1].opts.on_started("ab-8", "page")
  K.advance(answers.START_WAIT + 1)
  ok("named page never starts: pending ends after START_WAIT", h4.answers:pending() == false)
end

do -- the spinner holds the answer's place: after a pan the answer still goes there
  local host, listen = make_host({ auto = true })
  ink_card(host, "ink-h", 40, 200)
  host:wrote("ink-h")
  K.advance(3)
  local sp = only_spin(host)
  ok("held: a spinner", sp ~= nil)
  C.pan(host.cam, -700, -300) -- the user pans while waiting
  host.live.entries["ink-h"].region = nil -- even a region computed again from the new view is not used
  K.streams.asks[1].opts.on_started("ab-h", "page")
  listen.on_page("ab-h", "answer")
  local a = S.get(host.store.scene, "ab-h")
  ok("held: after a pan, the answer is where its spinner was", a and sp and a.x == sp.x and a.y == sp.y,
    a and sp and string.format("card %d,%d spinner %d,%d", a.x, a.y, sp.x, sp.y))
  ok("held: linked to the asked card", a and a.from == "ink-h")
  local logged = false
  for _, l in ipairs(host.logs) do if l:find("spinner's place, kept", 1, true) then logged = true end end
  ok("held: the log says it kept the spinner's place", logged)
end

do -- the spinner's place moves only for a card that came onto it meanwhile
  local host, listen = make_host({ auto = true })
  ink_card(host, "ink-c", 40, 200)
  host:wrote("ink-c")
  K.advance(3)
  local sp = only_spin(host)
  local late = host.store:addCard{ id = "late", kind = "claude", x = sp.x + 40, y = sp.y + 20, w = 400, h = 300,
    size = { w = 400 } }
  K.streams.asks[1].opts.on_started("ab-c", "page")
  listen.on_page("ab-c", "answer")
  local a = S.get(host.store.scene, "ab-c")
  ok("collision: the answer moved off the card that came", a and not G.overlaps(a.pb, late.pb, 0)
    and not G.overlaps(a.pb, S.get(host.store.scene, "ink-c").pb, 0), a and (a.x .. "," .. a.y))
  ok("collision: still linked and full width", a and a.from == "ink-c" and a.size.max_w == S.FIT_MAX,
    a and a.size.max_w)
end

do -- a deleted card (D18): its pending ask is cancelled, its spinner goes, a late answer to it is dropped
  local host, listen = make_host({ auto = true })
  ink_card(host, "ink-3", 40, 200)
  host:wrote("ink-3")
  K.advance(3)
  ok("delete: an ask pending, a spinner", host.answers:pending() and only_spin(host) ~= nil)
  K.streams.asks[1].opts.on_started("ab-3", "page")
  -- As koreader.canvas.app deleteCards: answers forget, then the card leaves.
  local n = host.answers:forget({ "ink-3" })
  host.live:close("ink-3")
  host.store:remove("ink-3")
  ok("delete: the ask was cancelled", n >= 1 and host.answers:pending() == false, n)
  ok("delete: the spinner is gone", next(host.spins) == nil, table.concat(host.spin_log, ", "))
  local fine, err = pcall(function()
    listen.on_page("ab-3", "answer")
    listen.on_chunk(ANSWER, "ab-3")
    listen.on_page_done("ab-3")
    K.advance(2)
  end)
  ok("delete: a late answer is dropped, no crash", fine and S.get(host.store.scene, "ab-3") == nil, err)
  ok("delete: the late answer counts as had (not sent again)", host.store.store.doc.have == "ab-3",
    tostring(host.store.store.doc.have))
  local other = ink_card(host, "ink-4", 40, 600)
  host.asked = "ink-4"
  listen.on_page("ab-4", "answer")
  ok("delete: a later answer to another card is placed as usual", other and S.get(host.store.scene, "ab-4") ~= nil)
end

do -- a card deleted while its ask is still on its way: the ask is cancelled (the bridge stops Claude)
  local host = make_host({ auto = true })
  ink_card(host, "ink-2", 40, 200)
  host:wrote("ink-2")
  K.advance(3)
  ok("delete in flight: asking", host.remote.asking ~= nil and host.remote.asking.page == "ink-2")
  local n = host.answers:forget({ "ink-2" })
  ok("delete in flight: cancelled, nothing pending, no spinner", n == 1 and host.remote.asking == nil
    and host.answers:pending() == false and next(host.spins) == nil, n)
  ok("delete of another card: nothing cancelled", host.answers:forget({ "zz" }) == 0)
end

T.done()
