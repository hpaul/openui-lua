-- Checks Claude's canvas tools on the tablet (phase P6) without KOReader:
-- hosts/koreader/canvas/tools.lua with the real remote, store, live sheets,
-- card layout and marks module, and the fakes of tests/fake_koreader.lua.
--
--   - the listen says what the canvas takes (can=...); a marks op streams
--     line by line onto the card's page (page.marks, never its ink), and the
--     outcome goes back as a "marked" page report with the marks and the
--     lines that could not be drawn; an op that comes again after a cut does
--     not draw twice;
--   - a note is placed off the writing; remove and clear take only Claude's
--     marks;
--   - an eraser stroke that starts on a mark takes marks, not the ink it
--     passes; a mark whose ink is all gone is dropped when the eraser lifts;
--   - a canvas ask carries the ink map; page reports carry the card's box
--     and its marks; marks are kept in the page file;
--   - move: by dx, dy and beside a card, its answers move with it; refused
--     while the user drags it;
--   - view: POST /kobo/view with the cards, their word ids and marks;
--   - X-OpenUI-Place / -Layout place an agent's new card and keep its tilt hint;
--   - the requests clear and remove come through the listen as ops (their
--     body streamed), ask the app (askClear, askDelete) with the op's wait
--     (clamped), never show as a page; an op the tablet does not know is
--     reported (POST /kobo/op), never shown as a page either.
--
-- Usage: luajit tests/canvas_tools.lua   or   lua tests/canvas_tools.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
package.path = L.ROOT .. "/hosts/?.lua;" .. L.ROOT .. "/tests/?.lua;" .. package.path
local build = jit and "luajit" or (_VERSION == "Lua 5.5" and "lua" or nil)
if build then package.cpath = L.ROOT .. "/build/clay/" .. build .. "/?.so;" .. package.cpath end

local K = require("fake_koreader").install()

local openui = require("openui")
local json, js = openui.json, openui.js
local S = require("eink.canvas.scene")
local G = require("eink.canvas.geom")
local C = require("eink.canvas.camera")
local doc = require("koreader.doc")
local kpen = require("koreader.pen")
local card = require("koreader.canvas.card")
local tools = require("koreader.canvas.tools")
local fake_host = require("fake_canvas_host")

local T = L.suite("canvas_tools")
local ok = T.ok

-- PNGs without a PNG encoder: the size, so a test can see the image was made.
kpen.pagePNG = function(w, h, fn)
  fn(require("ffi/blitbuffer").new(w, h))
  return string.format("PNG %dx%d", w, h)
end

local function read(path)
  local f = assert(io.open(L.ROOT .. "/" .. path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end
local lib = assert(openui.library(read("examples/library/openui-chat.json")))

-- A canvas app with only what tools.lua, live.lua and answers.lua use (tests/fake_canvas_host.lua).
local function make_host() return fake_host.new{ library = lib, tools = true } end

-- Two words of handwriting on one line (strokes card-local, in writing order).
local function word(x0, y0, w)
  return { { x = x0, y = y0, w = 3 }, { x = x0 + w / 2, y = y0 + 40, w = 3 }, { x = x0 + w, y = y0, w = 3 } }
end
local function ink_card(host, id, x, y)
  return host.store:addCard{ id = id, kind = "blank", x = x, y = y, w = 520, h = 140,
    ink = { word(30, 40, 120), word(260, 40, 140) }, size = { min_w = 320, max_w = 800 } }
end

-- The pushes to `path` since push number `from` (decoded JSON bodies).
local function pushes(path, from)
  local out = {}
  for i = (from or 0) + 1, #K.streams.pushes do
    local p = K.streams.pushes[i]
    if p.url:sub(-#path) == path then out[#out + 1] = json.decode(p.body) end
  end
  return out
end
local get = js.get
local floor = math.floor

-- A canvas op through the listen, as the bridge streams it.
local function op(listen, id, kind, cardid, pieces)
  listen.on_page(id, "answer", nil, { ["x-openui-op"] = kind, ["x-openui-card"] = cardid })
  for _, p in ipairs(pieces or {}) do listen.on_chunk(p, id) end
end

do -- the listen says what the canvas takes
  local _, listen = make_host()
  ok("listen: can is the canvas's ops", listen.can == tools.CAN, listen.can)
end

do -- the real listen URL with can (hosts/koreader/stream.lua)
  local saved = package.preload["koreader.stream"]
  package.preload["koreader.stream"] = nil
  package.loaded["koreader.stream"] = nil
  local real = require("koreader.stream")
  ok("listen url with can", real.listen_url("http://h:1", "k1-3", "marks,move,view,place")
    == "http://h:1/kobo/listen?have=k1-3&can=marks,move,view,place")
  ok("listen url without can is as before", real.listen_url("http://h:1", "k1-3") == "http://h:1/kobo/listen?have=k1-3")
  package.loaded["koreader.stream"] = nil
  package.preload["koreader.stream"] = saved
  require("koreader.stream")
end

do -- marks stream in line by line and are reported
  local host, listen = make_host()
  local c = ink_card(host, "ink-1", 40, 200)
  local ink_before = #c.page.ink
  local n0 = #K.streams.pushes
  op(listen, "k-o1", "marks", "ink-1", { '{"kind":"underline","target":"w1"}\n{"kind":"cir', 'cle","target":"w2"}\n' })
  ok("marks: each whole line is drawn as it comes", c.page.marks and #c.page.marks == 2, c.page.marks and #c.page.marks)
  listen.on_chunk('{"kind":"note","target":"w1","text":"The"}\n{"kind":"bogus","target":"w1"}\n{"kind":"tick","target":"w9"}\n', "k-o1")
  listen.on_page_done("k-o1")
  local m = c.page.marks
  ok("marks: three drawn, two lines refused", #m == 3, #m)
  ok("marks: the user's ink is untouched", #c.page.ink == ink_before)
  ok("marks: ids m1..m3", m[1].id == "m1" and m[3].id == "m3")
  local note = m[3]
  ok("note: placed, never on the writing", note.kind == "note" and note.note ~= nil)
  if note.note then
    local nb = { x = note.note.x, y = note.note.y, w = note.note.w, h = note.note.h }
    local clear = true
    for _, s in ipairs(c.page.ink) do
      for _, p in ipairs(s) do if G.contains(nb, p.x, p.y) then clear = false end end
    end
    ok("note: no ink point inside the note's box", clear)
  end
  local reps = pushes("/kobo/page", n0)
  local r = reps[#reps]
  ok("marked: reported once at the end", #reps == 1 and get(r, "change") == "marked" and get(r, "op") == "k-o1",
    #reps)
  ok("marked: the marks and the refused lines", r and #get(r, "marks") == 3 and #get(r, "errors") == 2)
  ok("marked: the card's box", r and js.is_object(get(r, "card")))
  ok("the card bitmap gets the marks (layout)", #card.layout(c, lib).marks == 3)
  -- The same op again after a cut: nothing drawn twice.
  op(listen, "k-o2", "marks", "ink-1", { '{"kind":"box","target":"w2"}\n' })
  listen.on_page_cut("k-o2", "broke")
  op(listen, "k-o2", "marks", "ink-1", { '{"kind":"box","target":"w2"}\n' })
  listen.on_page_done("k-o2")
  ok("an op that comes again after a cut draws once", #c.page.marks == 4, #c.page.marks)
  -- Remove one, then clear.
  op(listen, "k-o3", "marks", "ink-1", { '{"remove":["m2"]}\n' })
  listen.on_page_done("k-o3")
  ok("remove: one mark went", #c.page.marks == 3 and c.page.marks[2].id == "m3")
  op(listen, "k-o4", "marks", "ink-1", { '{"clear":true}\n' })
  listen.on_page_done("k-o4")
  ok("clear: all of Claude's marks went, the ink stays", #c.page.marks == 0 and #c.page.ink == ink_before)
  -- Page file: marks are kept.
  op(listen, "k-o5", "marks", "ink-1", { '{"kind":"wave","target":"w1-w2"}\n' })
  listen.on_page_done("k-o5")
  local text = assert(doc.encode_page(c.page))
  local back = doc.decode_page(text)
  ok("page file: the marks come back", back.marks and #back.marks == 1 and back.marks[1].kind == "wave")
end

do -- the eraser takes a mark first, and marks whose ink is gone
  local host, listen = make_host()
  local c = ink_card(host, "ink-e", 40, 200)
  op(listen, "k-e1", "marks", "ink-e", { '{"kind":"underline","target":"w1"}\n{"kind":"circle","target":"w2"}\n' })
  listen.on_page_done("k-e1")
  local u = c.page.marks[1]
  local item = require("eink.canvas.marks").item(u)
  local pts = item.ops[1].pts
  host.target = "ink-e"
  host.live:activate("ink-e")
  local ink_n = #host.pen.free
  host.pen.down = "erase"
  host.pen:eraseAt(pts[1], pts[2])
  ok("eraser: the underline went", #c.page.marks == 1 and c.page.marks[1].kind == "circle", #c.page.marks)
  ok("eraser: no ink taken where it took the mark", #host.pen.free == ink_n)
  ok("eraser: reported as mark-removed", host.changed[#host.changed] == "mark-removed")
  -- The same stroke goes on over the first word's ink: a stroke that took a mark takes no ink.
  for _, p in ipairs(word(30, 40, 120)) do host.pen:eraseAt(p.x, p.y) end
  ok("eraser: a stroke that started on a mark leaves the ink it passes", #host.pen.free == ink_n)
  host.pen:penUp()
  -- A new stroke rubs out the second word: its circle has nothing left to mark.
  host.pen.down = "erase"
  host.pen:eraseAt(295, 60) -- inside the circle, on the word's ink, away from the circle's line
  for _, p in ipairs(word(260, 40, 140)) do host.pen:eraseAt(p.x, p.y) end
  ok("eraser: the second word's ink went", #host.pen.free == ink_n - 1, #host.pen.free)
  host.pen:penUp()
  ok("eraser lifted: the circle on rubbed-out ink was dropped", #c.page.marks == 0, #c.page.marks)
end

do -- tookMarks: the app's eraser frames see that the stroke under way takes marks (review bug 3)
  local host, listen = make_host()
  local c = ink_card(host, "ink-t", 40, 200)
  op(listen, "k-t1", "marks", "ink-t", { '{"kind":"underline","target":"w1"}\n' })
  listen.on_page_done("k-t1")
  local pts = require("eink.canvas.marks").item(c.page.marks[1]).ops[1].pts
  host.target = "ink-t"
  host.live:activate("ink-t")
  host.pen.down = "erase"
  ok("tookMarks: no stroke yet", host.tools:tookMarks() == false)
  host.pen:eraseAt(pts[1], pts[2])
  ok("tookMarks: a stroke that started on a mark takes marks, until its lift", host.tools:tookMarks() == true)
  host.pen:penUp()
  ok("tookMarks: over at the lift", host.tools:tookMarks() == false)
  host.pen.down = "erase"
  host.pen:eraseAt(5, 5)
  ok("tookMarks: a stroke that started off the marks takes ink", host.tools:tookMarks() == false)
  host.pen:penUp()
end

do -- an ask drops marks whose ink is gone: saved and drawn again, before its images (review)
  local host, listen = make_host()
  local c = ink_card(host, "ink-o", 40, 200)
  op(listen, "k-o1", "marks", "ink-o", { '{"kind":"circle","target":"w2"}\n' })
  listen.on_page_done("k-o1")
  table.remove(c.page.ink, 2) -- the second word's ink went (without the eraser hook)
  local rev, redraws = c.page.rev or 0, #host.redraws
  c.page.dirty = false
  host.tools:askExtra("ink-o", {})
  ok("ask: the orphan mark went", #c.page.marks == 0)
  ok("ask: the card is drawn again (a new rev, a redraw)", (c.page.rev or 0) > rev and #host.redraws > redraws)
  ok("ask: and saved", c.page.dirty == true)
end

do -- forget and cleared: maps and ops of deleted cards go (review: they only grew)
  local host, listen = make_host()
  ink_card(host, "ink-f", 40, 200)
  ink_card(host, "ink-g", 40, 800)
  host.tools:mapNow("ink-f")
  host.tools:mapNow("ink-g")
  op(listen, "k-f1", "marks", "ink-f", { '{"kind":"tick","target":"card"}\n' })
  listen.on_page_cut("k-f1", "broke")
  op(listen, "k-g1", "marks", "ink-g", { '{"kind":"tick","target":"card"}\n' })
  listen.on_page_cut("k-g1", "broke")
  ok("an op cut half way is remembered", host.tools.applied["k-f1"] ~= nil and host.tools.applied["k-g1"] ~= nil)
  host.tools:forget({ ["ink-f"] = true })
  ok("forget: the deleted card's map and ops go, the others stay", host.tools.maps["ink-f"] == nil
    and host.tools.applied["k-f1"] == nil and host.tools.maps["ink-g"] ~= nil and host.tools.applied["k-g1"] ~= nil)
  host.tools:cleared()
  ok("cleared: every map and op goes", next(host.tools.maps) == nil and next(host.tools.applied) == nil)
end

do -- an edit of a card is reported like every canvas page report: with the card's box and marks
  local host, listen = make_host()
  local c = host.store:addCard{ id = "pg", kind = "claude", x = 0, y = 0, w = 600, h = 200,
    text = 'root = Card([h])\nh = CardHeader("Before")\n', done = true, size = { w = 600 } }
  c.page.marks = { { id = "m1", kind = "tick", target = "card", box = { x = 10, y = 10, w = 20, h = 20 } } }
  local n0 = #K.streams.pushes
  listen.on_page("e-1", "answer", "pg")
  listen.on_chunk('```openui-edit\nroot = Card([h, n])\nn = TextContent("Added by an edit")\n```\n', "e-1")
  listen.on_page_done("e-1")
  K.advance(1)
  local rep
  for _, r in ipairs(pushes("/kobo/page", n0)) do if get(r, "edit") == "e-1" then rep = r end end
  ok("edit report: the merged text", rep and get(rep, "text") == c.page.text and get(rep, "change") == "edit")
  ok("edit report: the card's box (reportExtra)", rep and js.is_object(get(rep, "card"))
    and get(get(rep, "card"), "w") == c.pb.w)
  ok("edit report: Claude's marks on it", rep and get(rep, "marks") ~= nil and #get(rep, "marks") == 1)
end

do -- asks carry the ink map; reports carry the box and marks
  local host, listen = make_host()
  local c = ink_card(host, "ink-a", 40, 200)
  local report = {}
  host.tools:askExtra("ink-a", report)
  ok("ask: the ink map, word ids in reading order", report.inkmap and #report.inkmap == 2
    and report.inkmap[1].id == "w1" and report.inkmap[2].line == "l1")
  ok("ask: the set-of-mark image", type(report.somPng) == "string" and report.somPng:find("PNG", 1, true) == 1,
    report.somPng)
  local body = {}
  host.tools:reportExtra(c.page, body)
  ok("report: the card's box", body.card and body.card.w == c.pb.w)
  ok("report: no marks key before any mark", body.marks == nil)
  op(listen, "k-a1", "marks", "ink-a", { '{"kind":"tick","target":"card"}\n' })
  listen.on_page_done("k-a1")
  body = {}
  host.tools:reportExtra(c.page, body)
  ok("report: Claude's marks", body.marks and #body.marks == 1 and body.marks[1].kind == "tick")
end

do -- move: by dx, dy with its answer; beside; refused while dragged
  local host, listen = make_host()
  local c = ink_card(host, "ink-m", 40, 200)
  local a = host.store:addCard{ id = "ans-m", kind = "claude", x = 640, y = 200, w = 400, h = 200, size = { w = 400 },
    from = "ink-m" }
  host.store:addCard{ id = "late", kind = "claude", x = 5000, y = 0, w = 400, h = 200, size = { w = 400 } } -- on top so far
  local n0 = #K.streams.pushes
  op(listen, "k-m1", "move", "ink-m", { '{"dx":0,"dy":600}' })
  listen.on_page_done("k-m1")
  ok("move: the card moved by dy", c.x == 40 and c.y == 800, c.x .. "," .. c.y)
  ok("move: its answer moved with it (D15)", a.y == 800, a.y)
  local r = pushes("/kobo/page", n0)[1]
  ok("move: reported moved with the new box", r and get(r, "change") == "moved" and get(get(r, "card"), "y") == c.pb.y)
  -- Review bug 6: move_card is the user's drop (P.put_down): on top, saved, regions found again.
  ok("move: the card and its answer are raised on top", S.z(host.store.scene, "ink-m") == S.count(host.store.scene) - 1
    and S.z(host.store.scene, "ans-m") == S.count(host.store.scene))
  ok("move: host cardsMoved with the card and its answer", host.moved and host.moved[#host.moved] == "ink-m,ans-m",
    host.moved and host.moved[#host.moved])
  local me = host.live:get("ink-m")
  local stale = { stale = true }
  me.region = stale
  op(listen, "k-m1b", "move", "ink-m", { '{"dx":0,"dy":10}' })
  listen.on_page_done("k-m1b")
  ok("move: the card's cached answer region is found again", me.region ~= stale)
  local b = host.store:addCard{ id = "other", kind = "claude", x = 40, y = 1400, w = 400, h = 200, size = { w = 400 } }
  op(listen, "k-m2", "move", "other", { '{"beside":"ink-m","side":"below"}' })
  listen.on_page_done("k-m2")
  ok("move beside: below the card, clear of it", b.y >= c.pb.y + c.pb.h and not G.overlaps(b.pb, c.pb, 0), b.y)
  host.viewer = { drag = { ids = { "ink-m" } } }
  n0 = #K.streams.pushes
  op(listen, "k-m3", "move", "ink-m", { '{"dx":10,"dy":0}' })
  listen.on_page_done("k-m3")
  r = pushes("/kobo/page", n0)[1]
  ok("move: refused while the user drags it", r and get(r, "opError") == "the user is moving that card" and c.x == 40)
end

do -- view: the cards, their word ids and marks
  local host, listen = make_host()
  ink_card(host, "ink-v", 40, 200)
  op(listen, "k-v0", "marks", "ink-v", { '{"kind":"underline","target":"w2"}\n' })
  listen.on_page_done("k-v0")
  local n0 = #K.streams.pushes
  op(listen, "k-v1", "view", nil, { "{}" })
  listen.on_page_done("k-v1")
  local v = pushes("/kobo/view", n0)[1]
  ok("view: posted for the op", v and get(v, "op") == "k-v1")
  local cards = v and get(v, "cards")
  local first = cards and cards[1]
  ok("view: the card with its words and marks", first and get(first, "id") == "ink-v" and #get(first, "words") == 2
    and #get(first, "marks") == 1)
  ok("view: clean and set-of-mark images", v and type(get(v, "png")) == "string" and type(get(v, "somPng")) == "string")
  ok("view: the rect is the user's view", v and get(get(v, "view"), "w") == 1264)
  n0 = #K.streams.pushes
  op(listen, "k-v2", "view", nil, { '{"card":"ink-v"}' })
  listen.on_page_done("k-v2")
  v = pushes("/kobo/view", n0)[1]
  local pb = S.get(host.store.scene, "ink-v").pb
  ok("view of one card: its paint box with a margin", v and get(get(v, "view"), "x") == floor(pb.x - tools.VIEW_PAD)
    and get(get(v, "view"), "w") == math.ceil(pb.w + 2 * tools.VIEW_PAD))
end

do -- the requests: through the listen as ops, to the app's banner (user, 14 Dec)
  local host, listen = make_host()
  local asked = {}
  function host:askClear(o) asked[#asked + 1] = { "clear", o }; return true end
  function host:askDelete(ids, why, o) asked[#asked + 1] = { "remove", o, ids, why }; return true end
  ink_card(host, "ink-1", 40, 200)
  host.store:addCard{ id = "ans-1", kind = "claude", text = "root = Card([])", done = true, x = 700, y = 200,
    w = 320, h = 120, from = "ink-1", size = { min_w = 320, max_w = 800 } }
  local pages = #host.store.scene.cards
  op(listen, "k-o20", "clear", nil, { '{"wa', 'it":30}' })
  ok("clear: nothing asked before the op is whole", #asked == 0)
  listen.on_page_done("k-o20")
  ok("clear: the app's Clear is asked, with the op's wait", asked[1] and asked[1][1] == "clear"
    and asked[1][2].wait == 30 and asked[1][2].by == "claude")
  local n0 = #K.streams.pushes
  asked[1][2].done("kept")
  local r = pushes("/kobo/op", n0)
  ok("clear: the user's choice goes to the bridge", #r == 1 and get(r[1], "op") == "k-o20" and get(r[1], "choice") == "kept")
  op(listen, "k-o21", "remove", nil, { '{"cards":["ans-1","ink-1"],"wait":99999}' })
  listen.on_page_done("k-o21")
  ok("remove: only Claude's answer is asked about, the wait clamped", asked[2] and asked[2][1] == "remove"
    and table.concat(asked[2][3], ",") == "ans-1" and asked[2][4] == "claude" and asked[2][2].wait == tools.ASK_WAIT_MAX)
  n0 = #K.streams.pushes
  asked[2][2].done("removed", { "ans-1" })
  r = pushes("/kobo/op", n0)
  local refused = r[1] and get(r[1], "refused")
  ok("remove: removed and refused go to the bridge", #r == 1 and get(r[1], "choice") == "removed"
    and get(r[1], "removed")[1] == "ans-1" and refused and #refused == 1 and get(refused[1], "id") == "ink-1", #r)
  op(listen, "k-o22", "remove", nil, { '{}' })
  listen.on_page_done("k-o22")
  ok("remove of nothing: refused at once, nothing asked", #asked == 2)
  n0 = #K.streams.pushes
  op(listen, "k-o23", "bogus", nil, { "{}" })
  listen.on_page_done("k-o23")
  r = pushes("/kobo/op", n0)
  ok("an op the tablet does not know: reported, never a page", #r == 1 and tostring(get(r[1], "error")):find("bogus") ~= nil
    and #host.store.scene.cards == pages)
  host.askClear = function() return false end
  n0 = #K.streams.pushes
  op(listen, "k-o24", "clear", nil, {})
  listen.on_page_done("k-o24")
  r = pushes("/kobo/op", n0)
  ok("clear while another question is up: the bridge hears why", #r == 1 and get(r[1], "error") == tools.BUSY)
end

do -- an agent's new card: place and layout
  local host, listen = make_host()
  local c = ink_card(host, "ink-p", 40, 200)
  listen.on_page("ab-p1", "agent", nil, { ["x-openui-place"] = '{"beside":"ink-p","side":"right"}',
    ["x-openui-layout"] = '{"width":420,"rotate":4}' })
  local a = S.get(host.store.scene, "ab-p1")
  ok("place beside: right of the card, clear of it", a and a.x >= c.pb.x + c.pb.w and not G.overlaps(a.pb, c.pb, 0),
    a and (a.x .. "," .. a.y))
  ok("layout: the width hint", a and a.size and a.size.w == 420, a and a.size and a.size.w)
  -- Review bug 4: the hint was kept on the page but the card never turned.
  ok("layout: the tilt hint turns the new card (and is kept)", a and a.page.rot_hint == 4 and a.rot == 4,
    a and tostring(a.rot))
  ok("layout: its paint box holds the turned card", a and a.pb.h > a.h)
  listen.on_page("ab-p9", "agent", nil, { ["x-openui-layout"] = '{"rotate":-40}' })
  local t9 = S.get(host.store.scene, "ab-p9")
  ok("layout: a tilt past the limit is clamped to LIMITS.rot_hint", t9 and t9.rot == -S.LIMITS.rot_hint, t9 and t9.rot)
  listen.on_page("ab-p2", "agent", nil, { ["x-openui-place"] = '{"x":3000,"y":2000}' })
  local b = S.get(host.store.scene, "ab-p2")
  ok("place at a point: there (it is free)", b and b.x == 3000 and b.y == 2000, b and (b.x .. "," .. b.y))
  listen.on_page("ab-p3", "agent", nil, {})
  ok("no place: the app's own placing", S.get(host.store.scene, "ab-p3") ~= nil)
  ok("bad place JSON is ignored", require("koreader.remote").where({ ["x-openui-place"] = "{bad" }) == nil)
end

do -- a wide card: a width hint past FIT_MAX, up to FULL (the screen width less two margins)
  local host, listen = make_host()
  ink_card(host, "ink-w", 40, 200)
  local full = S.full_w(C.view(host.cam).w)
  local text = 'root = Card([t])\nt = TextContent("A wide table goes here.")\n'
  local function wide(id, layout, place)
    listen.on_page(id, "agent", nil, { ["x-openui-layout"] = layout, ["x-openui-place"] = place })
    listen.on_chunk(text, id)
    listen.on_page_done(id)
    return S.get(host.store.scene, id)
  end
  ok("FULL on the test screen is 1168", full == 1168, full)
  local a = wide("ab-w1", '{"width":1100}')
  ok("width 1100: the card is 1100 wide", a and a.size.w == 1100 and a.w == 1100, a and (a.size.w .. " " .. a.w))
  ok("width 1100: placed clear of the writing", a and not G.overlaps(a.pb, S.get(host.store.scene, "ink-w").pb, 0),
    a and (a.x .. "," .. a.y))
  local b = wide("ab-w2", '{"width":5000}')
  ok("width 5000: clamped to FULL", b and b.size.w == full and b.w == full, b and b.w)
  local c = wide("ab-w3", '{"width":"full"}')
  ok("width full: FULL wide", c and c.size.w == full and c.w == full, c and c.w)
  local view = C.view(host.cam)
  ok("width full: placed clear of the other cards", c and not G.overlaps(c.pb, a.pb, 0) and not G.overlaps(c.pb, b.pb, 0),
    c and (c.x .. "," .. c.y))
  ok("width full: it fits across the screen", c and c.x >= view.x and c.x + c.w <= view.x + view.w, c and c.x)
  local d = wide("ab-w4", nil, '{"x":0,"y":6000}')
  ok("no width hint: content-sized, at most FIT_MAX", d and d.size.w == nil and d.w <= S.FIT_MAX, d and d.w)
end

T.done()
