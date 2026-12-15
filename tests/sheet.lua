-- Checks hosts/koreader/sheet.lua, one OpenUI program on screen, with a
-- fake surface and a fake pen (tests/fake_koreader.lua), no KOReader: a
-- page opens whole or streamed to the same items; presses mark and are
-- remembered; strikes hide parts in place; the pen's meanings reach the
-- host; ink is kept only inside the page; edits (whole or drawn while they
-- stream) keep the user's ink, removed parts and pressed marks, and put new
-- parts under the ink, as tests/doc.lua checks for doc.apply_edit.
--
-- Usage: luajit tests/sheet.lua   or   lua tests/sheet.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
local TESTS = L.TESTS
package.path = TESTS .. "/?.lua;" .. TESTS .. "/../adapters/?.lua;" .. TESTS .. "/../hosts/?.lua;" .. package.path

local K = require("fake_koreader").install()
local harness = require("harness")
local openui = harness.openui
local doc = require("koreader.doc")
local sheet = require("koreader.sheet")

local CHAT = assert(openui.library(harness.read(harness.ROOT .. "/examples/library/openui-chat.json")))
local CAFE = harness.read(harness.ROOT .. "/tests/fixtures/pages/cafe/1-try.oui")

local T = L.suite("sheet")
local ok = T.ok

--- A sheet on a fresh record with a recording surface. o: record fields, and
--- may_press / modal answers.
local function make(text, o)
  o = o or {}
  local d = doc.new()
  local page = doc.add(d, { id = "p1", kind = o.kind or "claude" })
  page.text, page.done = text or "", true
  for k, v in pairs(o.record or {}) do page[k] = v end
  local log = { events = {}, refresh = {}, saved = 0, status = 0 }
  local S = {
    refresh = function(mode, rect) log.refresh[#log.refresh + 1] = { mode = mode, rect = rect } end,
    status = function() log.status = log.status + 1 end,
    save = function() log.saved = log.saved + 1 end,
    event = function(kind, data) log.events[#log.events + 1] = { kind = kind, data = data } end,
    may_press = function() return o.may_press ~= false end,
    modal = function() return o.modal == true end,
  }
  local pen = K.pen()
  local s = sheet.new{ library = CHAT, scale = 1.2, space = 0.85, x = 48, top = 191, width = 1168, bottom = 1520,
    pen = pen, record = page, surface = S }
  return s, page, log, pen
end

local function events_of(log, kind)
  local out = {}
  for _, e in ipairs(log.events) do
    if e.kind == kind then out[#out + 1] = e.data == nil and true or e.data end
  end
  return out
end

local function item_of(s, type_name)
  for _, it in ipairs(s.view.items) do
    local n = s.session:node(it.id)
    if n and n.type == type_name then return it, n end
  end
end

local function signature(items)
  local parts = {}
  for _, it in ipairs(items) do
    parts[#parts + 1] = string.format("%s:%s:%d:%d:%d:%d", tostring(it.tap), tostring(it.kind or ""),
      math.floor(it.x), math.floor(it.y), math.floor(it.w), math.floor(it.h))
  end
  return table.concat(parts, "|")
end

-- Opening: whole, and streamed in pieces, give the same page ---------------------------
do
  local s, page = make(CAFE)
  s:open(page, false)
  ok("open: the record is on show", s.record == page)
  ok("open: items laid out", #s.view.items > 0, #s.view.items)
  ok("open: not writing", s.writing == false)
  local whole = signature(s.view.items)

  local s2, page2 = make("")
  page2.done = false
  s2:open(page2, true)
  ok("open streaming: writing", s2.writing == true)
  local i = 1
  while i <= #CAFE do
    local piece = CAFE:sub(i, i + 22)
    page2.text = page2.text .. piece
    s2:push(piece)
    i = i + 23
  end
  s2:finish()
  ok("streamed then finished: not writing", s2.writing == false)
  ok("streamed equals whole", signature(s2.view.items) == whole)
  ok("streamed: program is the record's text", s2.program == CAFE)
  K.advance(5) -- the pen scribble's timers stop by themselves
  ok("streamed: the pen scribble stopped", s2.pen_ticking == false)
end

-- Presses ----------------------------------------------------------------------------------------
do
  local s, page, log = make(CAFE)
  s:open(page, false)
  local button = item_of(s, "Button")
  ok("a Button is drawn", button ~= nil)
  s:press(button.id)
  ok("press: a hand mark", #s.marks == 1)
  ok("press: the path is remembered", #page.pressed == 1 and page.pressed[1] ~= "", page.pressed[1])
  ok("press: saved", log.saved == 1)
  local fast = false
  for _, r in ipairs(log.refresh) do if r.mode == "fast" then fast = true end end
  ok("press: a fast refresh of the spot", fast)
  ok("press: the action reaches the host", #events_of(log, "action") == 1)
  s:press(button.id)
  ok("press again: the path is not added twice", #page.pressed == 1)

  -- the mark comes back after a rebuild
  s.view = s:build()
  s:restoreMarks()
  ok("restoreMarks: the mark is back", #s.marks == 1)

  local s2, page2, log2 = make(CAFE, { may_press = false })
  s2:open(page2, false)
  s2:press(item_of(s2, "Button").id)
  ok("may_press false: no mark", #s2.marks == 0)
  ok("may_press false: no action", #events_of(log2, "action") == 0)
  ok("may_press false: not remembered", #page2.pressed == 0)
end

-- The pen's meanings reach the host --------------------------------------------------------
do
  local s, page, log = make(CAFE)
  s:open(page, false)
  local _, node = item_of(s, "Callout")
  local n0 = #s.view.items
  local button_y = item_of(s, "Button").y
  s:onPen({ kind = "remove", id = node.id }, { kind = "strike" })
  ok("strike: the callout is removed", #page.removed == 1 and page.removed[1].type == "Callout")
  ok("strike: its items are hidden", #s.view.items < n0)
  ok("strike: hidden in place, what is below does not move", item_of(s, "Button").y == button_y)
  local ch = events_of(log, "changed")
  ok("strike: the host hears 'remove'", ch[#ch] == "remove")
  ok("every gesture goes to the host", #events_of(log, "gesture") == 1)

  s:onPen(nil, { kind = "tap", x = 10, y = 20 })
  local taps = events_of(log, "tap")
  ok("a tap on nothing goes to the host", #taps == 1 and taps[1].x == 10 and taps[1].y == 20)

  s:onPen({ kind = "keep" }, { kind = "writing" })
  ok("new writing: 'wrote'", #events_of(log, "wrote") == 1)
  ch = events_of(log, "changed")
  ok("new writing: 'keep' changed", ch[#ch] == "keep")
  s:onPen({ kind = "keep" }, { kind = "tap" })
  ok("a kept dot is not new writing", #events_of(log, "wrote") == 1)

  local area, anode = item_of(s, "TextArea")
  s.pen.fields[anode.id] = { strokes = { { { x = 1, y = 1 } } }, x = area.x, y = area.y }
  s:onPen({ kind = "ink", id = anode.id }, { kind = "writing" })
  K.advance(2)
  ok("handwriting: the field says so", s.session:node(anode.id).value == sheet.HANDWRITING)
  s.view = s:build()
  local shows = false
  for _, it in ipairs(s.view.items) do
    if it.id == anode.id then
      for _, op in ipairs(it.ops) do if op.op == "text" and op.text == sheet.HANDWRITING then shows = true end end
    end
  end
  ok("handwriting: the field shows the ink, not the stand-in", not shows)
  local list = s:fieldInkList()
  ok("fieldInkList: one field, its PNG", #list == 1 and list[1].png == "PNG:" .. anode.id)
end

-- Ink stays only inside the page area, and never under a question ---------------------------
do
  local s, page = make(CAFE)
  s:open(page, false)
  ok("keepInk: inside", s:keepInk({ box = { x = 100, y = 600, w = 50, h = 40 } }) == true)
  ok("keepInk: over the header", s:keepInk({ box = { x = 100, y = 20, w = 50, h = 40 } }) == false)
  ok("keepInk: over the status line", s:keepInk({ box = { x = 100, y = 1600, w = 50, h = 40 } }) == false)
  local s2, page2 = make(CAFE, { modal = true })
  s2:open(page2, false)
  ok("keepInk: not under a question", s2:keepInk({ box = { x = 100, y = 600, w = 50, h = 40 } }) == false)
end

-- Stash: ink and form state go into the record ------------------------------------------------
do
  local s, page = make(CAFE)
  s:open(page, false)
  local area, anode = item_of(s, "TextArea")
  s.pen.free = { { { x = 60, y = 1300, w = 3 }, { x = 200, y = 1320, w = 3 } } }
  s.pen.fields[anode.id] = { strokes = { { { x = 1, y = 1 } } }, x = area.x, y = area.y }
  s.unmapped["9/9"] = { x = 0, y = 0, strokes = { { { x = 2, y = 2 } } } }
  s:stash()
  ok("stash: free ink", #page.ink == 1)
  ok("stash: field ink by path", page.fields[doc.path_of(anode)] ~= nil)
  ok("stash: ink of a field not on show is kept", page.fields["9/9"] ~= nil)
  ok("stash: form state", page.state ~= nil)
end

-- Edits keep what the user did --------------------------------------------------------------
local PATCH = 'root = Card([head, plan, task, try, more])\nmore = TextContent("An answer under your writing.")\n'
do
  local s, page, log = make(CAFE)
  s:open(page, false)
  -- the user struck the callout, pressed the button and wrote under the page
  s:onPen({ kind = "remove", id = select(2, item_of(s, "Callout")).id }, { kind = "strike" })
  s:press(item_of(s, "Button").id)
  local ink_y = 1300
  s.pen.free = { { { x = 60, y = ink_y - 20, w = 3 }, { x = 400, y = ink_y, w = 3 } } }
  local merged = assert(sheet.merge_edit(page, { text = PATCH }))
  s:applyEdit({ id = "e1", target = "p1", text = PATCH }, merged)
  ok("edit: the record's text is the merged program", page.text == merged and s.program == merged)
  ok("edit: the struck callout stays removed", #page.removed == 1 and page.removed[1].type == "Callout")
  ok("edit: the pressed button is remembered", #page.pressed == 1)
  ok("edit: the mark is drawn again", #s.marks == 1)
  ok("edit: the free ink is kept", #page.ink == 1)
  local new
  for _, it in ipairs(s.view.items) do
    local n = s.session:node(it.id)
    if n and n.statement == "more" then new = it end
  end
  ok("edit: the new part is drawn", new ~= nil)
  ok("edit: the new part starts under the ink", new and new.y >= ink_y + s:inkGap(), new and new.y)
  ok("edit: 'below' remembers it", #page.below >= 1)
end

-- A live edit: drawn while it streams, then merged -----------------------------------------
do
  local s, page, log = make(CAFE)
  s:open(page, false)
  local ink_y = 1200
  s.pen.free = { { { x = 60, y = ink_y, w = 3 } } }
  local e = { id = "e2", target = "p1", kind = "answer", text = "" }
  s:beginLive(e)
  ok("live: started", s.live ~= nil and s.live.e == e)
  ok("live: writing", s.writing == true)
  ok("live: the answer starts under the ink", s.answer_y == ink_y + s:inkGap(), s.answer_y)
  ok("live: the host is told to update the reading sign", #events_of(log, "reading") == 1)
  e.text = PATCH:sub(1, 30)
  s:liveChunk()
  e.text = PATCH
  s:liveChunk()
  ok("live: the provisional program shows the new part", s.session:root() ~= nil and s:byStatement("more") ~= nil)
  local merged = assert(sheet.merge_edit(page, e))
  s:applyEdit(e, merged)
  ok("live, merged: no longer live", s.live == nil and s.writing == false)
  ok("live, merged: the record keeps the merged text", page.text == merged)
  ok("live, merged: the ink is kept", #page.ink == 1)
  local new
  for _, it in ipairs(s.view.items) do
    local n = s.session:node(it.id)
    if n and n.statement == "more" then new = it end
  end
  ok("live, merged: the new part under the ink", new and new.y >= ink_y + s:inkGap(), new and new.y)

  -- a cut edit goes back to the page's own program
  local s2, page2 = make(CAFE)
  s2:open(page2, false)
  local e2 = { id = "e3", target = "p1", text = PATCH }
  s2:beginLive(e2)
  s2:liveChunk()
  s2:endLive(true)
  ok("live, cut: back to the page's program", s2.program == CAFE and s2.live == nil and s2:byStatement("more") == nil)

  -- an edit of another page is not drawn here
  local s3, page3 = make(CAFE)
  s3:open(page3, false)
  s3:beginLive({ id = "e4", target = "other", text = "" })
  ok("live: another page's edit is not drawn here", s3.live == nil)
end

-- Edits that cannot be applied ----------------------------------------------------------------
do
  local p = doc.add(doc.new(), { id = "x", kind = "claude" })
  p.text = CAFE
  ok("merge: too long", select(2, sheet.merge_edit(p, { text = "a", too_long = true })) == "the patch is too long")
  local empty = doc.add(doc.new(), { id = "y", kind = "claude" })
  ok("merge: no text yet", select(2, sheet.merge_edit(empty, { text = PATCH })) == "the tablet does not have this page's text")
  local blank = doc.add(doc.new(), { id = "z", kind = "blank" })
  ok("merge: a blank page takes the patch", sheet.merge_edit(blank, { text = PATCH }) ~= nil)
  ok("merge: no statements", select(2, sheet.merge_edit(blank, { text = "// nothing" })) == "the patch has no statements")
  local big = 'root = Card([t])\nt = TextContent("' .. string.rep("x", doc.LIMITS.text) .. '")\n'
  ok("merge: too large", select(2, sheet.merge_edit(p, { text = big })) == "the merged page is too large")
end

-- An edit of a page that is not on show ------------------------------------------------------
do
  local p = doc.add(doc.new(), { id = "off", kind = "claude" })
  p.text, p.done = CAFE, true
  p.ink = { { { x = 60, y = 900, w = 3 } } }
  local merged = assert(sheet.merge_edit(p, { text = PATCH }))
  sheet.apply_offscreen(p, merged, CHAT, 900 + 41)
  ok("offscreen: merged", p.text == merged)
  ok("offscreen: the ink stays", #p.ink == 1)
  ok("offscreen: the new part is placed below the ink", #p.below >= 1 and p.below[1].y == 941, p.below[1] and p.below[1].y)
end

-- The reading sign ------------------------------------------------------------------------------
do
  local s, page, log = make(CAFE)
  s:open(page, false)
  s:setReading(true, function() return 1000 end)
  ok("reading: on, the scribble where the answer goes", s.reading == true and s.pen_rect ~= nil and s.answer_y == 1000)
  ok("reading: never below the page", s.pen_rect.y <= s.bottom - 70)
  s:setReading(false)
  ok("reading: off, the scribble is gone", s.reading == false and s.pen_rect == nil and s.answer_y == nil)
  s:close()
  K.advance(5)
  ok("closed: its timers do nothing", s.closed == true)
end

-- A fold on a paper page (user, 15 Dec): a finger tap on its title opens it, the
-- page keeps it, a pressed button below follows, and nothing is reported as a change.
do
  local FOLD = 'root = Card([acc, b])\nacc = Accordion([AccordionItem("a", "One", [TextContent("first")]), '
    .. 'AccordionItem("b", "Two", [TextContent("second"), TextContent("more of the second")])])\n'
    .. 'b = Buttons([Button("Go", Action([@ToAssistant("go")]))])\n'
  local s, page, log = make(FOLD)
  s:open(page, false)
  local btn = item_of(s, "Button")
  s:press(btn.id)
  local y0 = s.marks[1] and s.marks[1].y
  local fold
  for _, it in ipairs(s.view.items) do if it.id == "fold:acc:2" then fold = it end end
  local saved = log.saved
  local hit = s:tap({ x = fold.x + 5, y = fold.y + fold.h / 2 })
  ok("paper fold: the tap hits the title", hit == true)
  ok("paper fold: the second item opens and the page keeps it", page.selected and page.selected.acc == 2
    and log.saved > saved)
  ok("paper fold: the button's mark moved with the button", s.marks[1] and s.marks[1].y > y0,
    tostring(s.marks[1] and s.marks[1].y) .. " vs " .. tostring(y0))
  ok("paper fold: no change reported, no ink", #events_of(log, "changed") == 0 and #events_of(log, "wrote") == 0)
  ok("paper fold: the whole page is refreshed", log.refresh[#log.refresh].mode == "ui")
  -- A new sheet of the same page shows the same fold.
  local s2 = sheet.new{ library = CHAT, scale = 1.2, space = 0.85, x = 48, top = 191, width = 1168, bottom = 1520,
    pen = K.pen(), record = page, surface = {} }
  s2:open(page, false)
  local open2
  for _, it in ipairs(s2.view.items) do if it.id == "fold:acc:2" then open2 = it end end
  ok("paper fold: opened again, the page shows the same fold", open2 and open2.page == 0)
end

-- The paper keeps its "Claude is writing" pen scribble while a page streams
-- (the canvas turns it off: writing_sign = false, tests/canvas_app.lua).
do
  local s, page = make("")
  s:open(page, true)
  s:push('root = Card([t])\n')
  K.advance(2)
  ok("paper streaming: the pen scribble shows", s.writing and s:penShown() ~= nil)
end

T.done()
