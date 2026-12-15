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
--     "canvas": true once the pen has been away AUTO_ASK_PAUSE s (Answer
--     when I: pause), or at once when it is underlined (underline: a pause
--     never asks); underlined again, writing that has an answer card asks
--     with "replace": that card, whose spinner shows in it, and the edit
--     that comes redraws that card (rethink in place, no new card);
--   - the spinner: from the ask, at the place the answer card then takes,
--     until the page (or an edit) starts; no ask pending after an error or
--     a cancel; the reading sign waits while it shows; the answer goes where
--     its spinner was even after a pan, and moves only for a card that came
--     onto that place meanwhile;
--   - the bridge still answering (HTTP 409): the ask waits with no error,
--     is not sent while Claude's page streams, then goes again with the
--     same body; more writing drops it (a new ask follows the pause);
--     after BUSY_WAIT s it fails in words, without the HTTP status;
--   - a wide answer (the bridge's Claude's openui-layout block, sent as
--     X-OpenUI-Layout): placed beside the writing at that width (S.sizing,
--     cut to FULL), clear of every card, even with a spinner's place held;
--     a rethink with a width resizes its answer card, off the cards it
--     would cover; one without keeps the card's size;
--   - the waiting dots: parts still to come draw nothing; the dots show at
--     the first of them (where the next text goes) from the first batch
--     that has one, move as the text comes, and stop with the last batch,
--     a cut, or when the card's sheet closes.
--
-- Usage: luajit tests/canvas_answers.lua   or   lua tests/canvas_answers.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
package.path = L.ROOT .. "/hosts/?.lua;" .. L.ROOT .. "/tests/?.lua;" .. package.path
local build = jit and "luajit" or (_VERSION == "Lua 5.5" and "lua" or nil)
if build then package.cpath = L.ROOT .. "/build/clay/" .. build .. "/?.so;" .. package.cpath end

local K = require("fake_koreader").install()

local openui = require("openui")
local json = openui.json
local S = require("eink.canvas.scene")
local C = require("eink.canvas.camera")
local G = require("eink.canvas.geom")
local answers = require("koreader.canvas.answers")
local fake_host = require("fake_canvas_host")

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

-- A canvas app with only what live.lua and answers.lua use (tests/fake_canvas_host.lua).
local function make_host(o) return fake_host.new{ library = lib, auto = o and o.auto } end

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

do -- the bridge is still answering (HTTP 409, Kobo log 14 Dec): the ask waits, no error shows, then it goes
  local remote = require("koreader.remote")
  local BUSY = "HTTP 409: Claude is already answering a page."
  local host, listen = make_host({ auto = true })
  ink_card(host, "ink-q", 40, 200)
  host:wrote("ink-q")
  K.advance(3)
  local first = K.streams.asks[1]
  ok("busy: one ask went out", first ~= nil and #K.streams.asks == 1)
  first.opts.on_error(BUSY, 409)
  ok("busy: no error on the status line", host.hint == nil, host.hint)
  ok("busy: the ask still waits (pending, its spinner)", host.remote.asking ~= nil and host.answers:pending()
    and only_spin(host) ~= nil)
  -- Claude's other answer streams meanwhile: the ask is not sent while it does.
  listen.on_page("ab-o", "answer")
  K.advance(remote.BUSY_RETRY + 1)
  ok("busy: not sent again while Claude's page streams", #K.streams.asks == 1, #K.streams.asks)
  listen.on_chunk(ANSWER, "ab-o")
  listen.on_page_done("ab-o")
  K.advance(remote.BUSY_RETRY + 0.5)
  local again = K.streams.asks[2]
  ok("busy: sent again once Claude is free, the same ask", #K.streams.asks == 2 and again.opts.body == first.opts.body,
    #K.streams.asks)
  again.opts.on_started("ab-q", "page")
  listen.on_page("ab-q", "answer")
  local a = S.get(host.store.scene, "ab-q")
  ok("busy: its answer goes beside the asked card", a ~= nil and a.from == "ink-q")
  ok("busy: still no error", host.hint == nil, host.hint)

  -- The user writes more while it waits: the waiting ask is dropped, never sent again.
  local h2 = make_host({ auto = true })
  ink_card(h2, "ink-w", 40, 200)
  h2:wrote("ink-w")
  K.advance(3)
  K.streams.asks[1].opts.on_error(BUSY, 409)
  h2:wrote("ink-w")
  ok("busy, more writing: the waiting ask is dropped", h2.remote.asking == nil)
  K.advance(remote.BUSY_RETRY + 0.05)
  local resent = false
  for _, l in ipairs(h2.logs) do if l:find("sent again", 1, true) then resent = true end end
  ok("busy, more writing: the dropped ask is not sent again", not resent)
  ok("busy, more writing: one new ask with all the writing, after the pause", #K.streams.asks == 2
    and decode(K.streams.asks[2].opts.body).auto == true, #K.streams.asks)

  -- Claude stays busy longer than BUSY_WAIT: the ask fails, in words, without the HTTP status.
  local h3 = make_host({ auto = true })
  ink_card(h3, "ink-l", 40, 200)
  h3:wrote("ink-l")
  K.advance(3)
  local n = 0
  while K.streams.asks[#K.streams.asks] and n < 1000 and h3.remote.asking do
    local last = #K.streams.asks
    K.streams.asks[last].opts.on_error(BUSY, 409)
    K.advance(remote.BUSY_RETRY + 0.05)
    n = n + 1
  end
  ok("busy too long: it gives up after BUSY_WAIT s", h3.remote.asking == nil
    and n <= math.ceil(remote.BUSY_WAIT / remote.BUSY_RETRY) + 1, n)
  ok("busy too long: the status line says so without HTTP 409", type(h3.hint) == "string"
    and not h3.hint:find("409", 1, true), h3.hint)
end

-- The waiting dots (user, 14 Dec): placeholders draw nothing; the dots show where the next text goes.
local SP = require("eink.canvas.spinner")
local DOTS = { 'root = Card([h, t, u])\nh = CardHeader("Dots")\n', 't = TextContent("The first part.")\n',
  'u = TextContent("The second part.")\n' }

-- The canvas box of the first placeholder card id shows now, and its item.
local function first_wait(host, id)
  local c = S.get(host.store.scene, id)
  local s = host.live:sheetOf(id)
  for _, it in ipairs(s and s.view.items or {}) do
    if it.placeholder then return { x = c.x + it.x, y = c.y + it.y, w = it.w, h = it.h }, it end
  end
end

do -- dots: from the first batch with a placeholder, moved as the text comes, gone with the last batch
  local host, listen = make_host()
  ink_card(host, "ink-1", 40, 200)
  host.asked = "ink-1"
  listen.on_page("ab-d", "answer")
  ok("no dots before any text", host.dots["ab-d"] == nil and #host.dots_log == 0, table.concat(host.dots_log, "; "))
  listen.on_chunk(DOTS[1], "ab-d")
  local box, it = first_wait(host, "ab-d")
  local d = host.dots["ab-d"]
  ok("the first batch with a placeholder: dots", d ~= nil, table.concat(host.dots_log, "; "))
  ok("placeholders draw nothing", it ~= nil and #it.ops == 0, it and #it.ops)
  ok("the dots are at the first placeholder, in canvas coordinates", d and box and d.box.x == box.x and d.box.y == box.y,
    d and box and (d.box.x .. "," .. d.box.y .. " vs " .. box.x .. "," .. box.y))
  local lh = host.live:sheetOf("ab-d"):lineHeight("prose")
  ok("sized to the card's body text", d and d.lh == lh and lh > 0, d and d.lh)
  K.advance(2)
  listen.on_chunk(DOTS[2], "ab-d")
  local box2, it2 = first_wait(host, "ab-d")
  local d2 = host.dots["ab-d"]
  ok("the next part came: the dots moved down to the next placeholder", it2 and d2 and d
    and d2.box.y == box2.y and d2.box.y > d.box.y, table.concat(host.dots_log, "; "))
  K.advance(2)
  listen.on_chunk(DOTS[3], "ab-d")
  listen.on_page_done("ab-d")
  K.advance(2)
  ok("the last batch: the dots stop", host.dots["ab-d"] == nil and host.dots_log[#host.dots_log] == "stop ab-d",
    table.concat(host.dots_log, "; "))
  ok("no placeholder left in the whole card", first_wait(host, "ab-d") == nil)
  ok("SP.next_spot agrees", SP.next_spot(host.live:sheetOf("ab-d").view.items) == nil)
end

do -- dots: a card that leaves (its live sheet closes) takes its dots; a cut stream shows none on the next look
  local host, listen = make_host()
  ink_card(host, "ink-1", 40, 200)
  host.asked = "ink-1"
  listen.on_page("ab-e", "answer")
  listen.on_chunk(DOTS[1], "ab-e")
  ok("dots while it streams", host.dots["ab-e"] ~= nil)
  host.live:close("ab-e")
  ok("the card's sheet closed: no dots", host.dots["ab-e"] == nil)
  listen.on_page("ab-f", "answer")
  listen.on_chunk(DOTS[1], "ab-f")
  ok("dots for the next answer", host.dots["ab-f"] ~= nil)
  host.live:sheetOf("ab-f").writing = false -- the stream was cut (answers deliverPage)
  host.live:dots("ab-f")
  ok("a cut stream: no dots at the next look", host.dots["ab-f"] == nil)
end

do -- Answer when I underline: plain writing never asks; an underline does; rethink replaces the answer card in place
  local function underline_host(when)
    local host, listen = fake_host.new{ library = lib, auto = true, answer_when = when }
    ink_card(host, "ink-r", 40, 200)
    return host, listen
  end
  -- New ink on card id, kept as the pen keeps it: in the card's free ink, then wrote().
  local function keep(host, id, st)
    local e = host.live:get(id)
    local c = S.get(host.store.scene, id)
    e.sheet:stash()
    c.page.ink[#c.page.ink + 1] = st
    e.sheet:mapInk()
    host:wrote(id, { strokes = { st } })
  end
  local function line(x0, y0, x1, y1)
    local st = {}
    for i = 0, 40 do st[#st + 1] = { x = x0 + (x1 - x0) * i / 40, y = y0 + (y1 - y0) * i / 40, t = i * 0.005 } end
    return st
  end
  -- A word of handwriting: arches from x0, y0, 160 px wide, 25 px tall.
  local function word(x0, y0)
    local st = {}
    for i = 0, 8 do st[#st + 1] = { x = x0 + 20 * i, y = y0 + ((i % 2 == 0) and 25 or 0), t = i * 0.05 } end
    return st
  end
  local host, listen = underline_host("underline")
  keep(host, "ink-r", line(40, 150, 60, 175)) -- a short slanted stroke: plain writing
  K.advance(5)
  ok("underline mode: writing and a long pause ask nothing", #K.streams.asks == 0, #K.streams.asks)
  keep(host, "ink-r", line(30, 186, 190, 188)) -- just under the writing, most of its width
  K.advance(0.5)
  local b = K.streams.asks[1] and decode(K.streams.asks[1].opts.body)
  ok("underline mode: the underline asks at once", b ~= nil and b.page == "ink-r" and b.underline == true
    and b.auto == true and b.canvas == true)
  ok("underline mode: nothing to replace yet", b and b.replace == nil)
  K.streams.asks[1].opts.on_started("ab-r", "page")
  listen.on_page("ab-r", "answer")
  listen.on_chunk(ANSWER, "ab-r")
  listen.on_page_done("ab-r")
  K.advance(2)
  local ab = S.get(host.store.scene, "ab-r")
  ok("the answer card is linked to the writing", ab and ab.from == "ink-r")
  ok("replaceOf: the writing's answer card", host.answers:replaceOf("ink-r") == "ab-r")
  ok("replaceOf: none for Claude's own card (writing there is the next turn)", host.answers:replaceOf("ab-r") == nil)
  ok("replaceOf: none for an unknown card", host.answers:replaceOf("nope") == nil)
  -- More writing, then an underline under it: the ask replaces the answer card.
  local c = S.get(host.store.scene, "ink-r")
  keep(host, "ink-r", word(40, 215))
  K.advance(3)
  ok("rethink: more writing alone asks nothing", #K.streams.asks == 1)
  keep(host, "ink-r", line(30, 252, 200, 254))
  K.advance(0.5)
  b = K.streams.asks[2] and decode(K.streams.asks[2].opts.body)
  ok("rethink: the second underline asks, naming the answer card to replace", b and b.underline == true
    and b.replace == "ab-r", b and b.replace)
  local sp = only_spin(host)
  ok("rethink: the spinner shows in that answer card", sp and sp.x == ab.x and sp.y == ab.y and sp.card == "ink-r")
  local n = S.count(host.store.scene)
  K.streams.asks[2].opts.on_started("ab-r", "edit")
  listen.on_page("e-r", "answer", "ab-r")
  listen.on_chunk('root = Card([h2])\nh2 = CardHeader("Rethought")\n', "e-r")
  listen.on_page_done("e-r")
  K.advance(2)
  ok("rethink: the new answer is drawn in the same card, no new card", S.count(host.store.scene) == n
    and ab.page.text:find("Rethought", 1, true) ~= nil and ab.page.text:find("Hello", 1, true) == nil, ab.page.text)
  ok("rethink: the spinner is gone", only_spin(host) == nil and next(host.spins) == nil)
  ok("rethink: the writing still has one answer card", #S.linked(host.store.scene, c.id) == 1)

  -- Pause mode: as before, the same underline is writing, asked about after the pause, never a replace.
  local hp = underline_host("pause")
  hp.pen.frame_at = K.t -- the pen is still near
  keep(hp, "ink-r", line(30, 186, 190, 188))
  K.advance(0.5)
  ok("pause mode: no ask right after an underline", #K.streams.asks == 0)
  hp.pen.frame_at = nil
  K.advance(3)
  local bp = K.streams.asks[1] and decode(K.streams.asks[1].opts.body)
  ok("pause mode: asked after the pause, without underline or replace", bp and bp.auto == true
    and bp.underline == nil and bp.replace == nil)
end

do -- the user's real strokes (tests/kobo_underline.lua, user 16 Dec): "Yes ?" and two wavy lines under it ask once
  local real = dofile(L.ROOT .. "/tests/kobo_underline.lua").strokes()
  local host = fake_host.new{ library = lib, auto = true, answer_when = "underline" }
  host.store:addCard{ id = "ink-y", kind = "blank", x = 40, y = 120, w = 700, h = 520, ink = {},
    size = { min_w = 320, max_w = 800 } }
  local e = host.live:get("ink-y")
  local c = S.get(host.store.scene, "ink-y")
  -- Each stroke a group of its own (a slow hand), kept as the pen keeps it; the
  -- dot of the "?" (a tap) is kept but is no new writing (koreader.sheet).
  local asks_after = {}
  for i, st in ipairs(real) do
    e.sheet:stash()
    c.page.ink[#c.page.ink + 1] = st
    e.sheet:mapInk()
    if i ~= 8 then host:wrote("ink-y", { strokes = { st } }) end
    K.advance(1.5)
    asks_after[i] = #K.streams.asks
  end
  ok("real: the lines above and the letters ask nothing", asks_after[7] == 0 and asks_after[8] == 0,
    asks_after[2] .. " " .. asks_after[7])
  ok("real: the first wavy line under \"Yes ?\" asks at once", asks_after[9] == 1, asks_after[9])
  local b = K.streams.asks[1] and decode(K.streams.asks[1].opts.body)
  ok("real: as an underline", b and b.underline == true and b.page == "ink-y")
  ok("real: the second line right after it asks nothing more (a double underline)", asks_after[10] == 1,
    asks_after[10])
end

do -- a wide answer: X-OpenUI-Layout on an answer page (the bridge's Claude's openui-layout block)
  local function wide_host()
    local host, listen = fake_host.new{ library = lib, tools = true }
    ink_card(host, "ink-w", 40, 200)
    host.asked = "ink-w"
    return host, listen
  end
  local function answer(host, listen, id, layout)
    listen.on_page(id, "answer", nil, layout and { ["x-openui-layout"] = layout } or nil)
    listen.on_chunk(ANSWER, id)
    listen.on_page_done(id)
    K.advance(2)
    return S.get(host.store.scene, id)
  end
  local function clear_of_all(host, a)
    for _, c in ipairs(host.store.scene.cards) do
      if c.id ~= a.id and G.overlaps(a.pb, c.pb, 0) then return false, c.id end
    end
    return true
  end
  local host, listen = wide_host()
  local full = S.full_w(C.view(host.cam).w)
  local a = answer(host, listen, "ab-wf", '{"width":"full"}')
  ok("full: the answer card is FULL wide", a and a.size.w == full and a.w == full, a and (tostring(a.size.w) .. " " .. a.w))
  ok("full: it answers the writing (from)", a and a.from == "ink-w")
  ok("full: clear of the writing and every card", a and clear_of_all(host, a), a and (a.x .. "," .. a.y))
  local view = C.view(host.cam)
  ok("full: it starts on the screen and fits across it", a and a.x >= view.x and a.x + a.w <= view.x + view.w
    and a.y >= view.y and a.y < view.y + view.h, a and (a.x .. "," .. a.y))
  host, listen = wide_host()
  a = answer(host, listen, "ab-w1", '{"width":1100}')
  ok("1100: the answer card is 1100 wide", a and a.size.w == 1100 and a.w == 1100, a and a.w)
  host, listen = wide_host()
  a = answer(host, listen, "ab-w5", '{"width":5000}')
  ok("5000: cut to FULL", a and a.w == full, a and a.w)
  host, listen = wide_host()
  a = answer(host, listen, "ab-wn", nil)
  ok("no width: content-sized, at most FIT_MAX", a and a.size.w == nil and a.w <= S.FIT_MAX, a and a.w)
  -- A crowded canvas: a card under the writing and one right of it; the wide card still finds room.
  host, listen = wide_host()
  host.store:addCard{ id = "under", kind = "claude", x = 40, y = 380, w = 500, h = 300, size = { w = 500 } }
  host.store:addCard{ id = "right", kind = "claude", x = 420, y = 160, w = 600, h = 200, size = { w = 600 } }
  a = answer(host, listen, "ab-wc", '{"width":"full"}')
  local clear, hit = a and clear_of_all(host, a)
  ok("crowded: FULL wide and clear of every card", a and a.w == full and clear, hit or (a and (a.x .. "," .. a.y)))
  ok("crowded: it starts on the screen", a and G.inside({ x = a.x, y = a.y, w = 10, h = 10 }, C.view(host.cam)),
    a and (a.x .. "," .. a.y))
  -- The spinner held an 800 px place beside the writing: a wide answer is not narrowed into it.
  host, listen = wide_host()
  host.answers:asked("ink-w")
  a = answer(host, listen, "ab-ws", '{"width":"full"}')
  ok("held place: still FULL wide, clear of every card", a and a.w == full and clear_of_all(host, a), a and a.w)
  ok("held place: the spinner is gone", next(host.spins) == nil)
end

do -- a rethink with a width (X-OpenUI-Layout on the edit): the answer card is resized; without one it keeps its size
  local host, listen = fake_host.new{ library = lib, tools = true }
  ink_card(host, "ink-k", 40, 200)
  host.asked = "ink-k"
  listen.on_page("ab-k", "answer")
  listen.on_chunk(ANSWER, "ab-k")
  listen.on_page_done("ab-k")
  K.advance(2)
  local ab = S.get(host.store.scene, "ab-k")
  local w0 = ab and ab.w
  ok("rethink: the first answer is content-sized", ab and ab.size.w == nil and w0 <= S.FIT_MAX, w0)
  -- A card right of the answer, which a FULL card there would cover.
  local nb = host.store:addCard{ id = "nb", kind = "claude", x = ab.x + ab.w + 60, y = ab.y, w = 320, h = 120,
    size = { w = 320 } }
  local function rethink(eid, layout, text)
    listen.on_page(eid, "answer", "ab-k", layout and { ["x-openui-layout"] = layout } or nil)
    listen.on_chunk(text, eid)
    listen.on_page_done(eid)
    K.advance(2)
  end
  local full = S.full_w(C.view(host.cam).w)
  rethink("e-k1", '{"width":"full"}', 'root = Card([h])\nh = CardHeader("Wide now")\n')
  ok("rethink full: the same card, FULL wide", S.get(host.store.scene, "ab-k") == ab and ab.size.w == full and ab.w == full,
    ab.w)
  ok("rethink full: the new answer is in it", ab.page.text:find("Wide now", 1, true) ~= nil, ab.page.text)
  ok("rethink full: clear of the card beside it", not G.overlaps(ab.pb, nb.pb, 0), ab.x .. "," .. ab.y)
  ok("rethink full: clear of the writing", not G.overlaps(ab.pb, S.get(host.store.scene, "ink-k").pb, 0))
  ok("rethink full: still the writing's answer card", ab.from == "ink-k" and #S.linked(host.store.scene, "ink-k") == 1)
  rethink("e-k2", '{"width":1000}', 'root = Card([h])\nh = CardHeader("Narrower")\n')
  ok("rethink 1000: resized to 1000", ab.size.w == 1000 and ab.w == 1000, ab.w)
  rethink("e-k3", nil, 'root = Card([h])\nh = CardHeader("Same size")\n')
  ok("rethink without a width: the card keeps its size", ab.size.w == 1000 and ab.w == 1000, ab.w)
  -- An agent's edit of the user's own card with a width: not an answer card, so not resized.
  local ink = S.get(host.store.scene, "ink-k")
  local iw = ink.w
  listen.on_page("e-k4", "agent", "ink-k", { ["x-openui-layout"] = '{"width":"full"}' })
  listen.on_page_done("e-k4")
  K.advance(1)
  ok("a width on an edit of the user's writing is ignored", ink.size.w == nil and ink.w == iw, ink.w)
end

T.done()
