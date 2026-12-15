-- Checks hosts/koreader/paper.lua, how the remote example's paper answers
-- the user's writing: the auto-answer timing with a fake clock, the space
-- left under the writing, the provisional program of a live edit, and the
-- overflow split into two valid programs that keep their form state. No
-- KOReader.
--
-- Usage: luajit tests/paper.lua   or   lua tests/paper.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
local TESTS = L.TESTS
package.path = TESTS .. "/?.lua;" .. TESTS .. "/../adapters/?.lua;" .. TESTS .. "/../hosts/?.lua;" .. package.path

local harness = require("harness")
local openui = harness.openui
local js = openui.js
local paper = require("koreader.paper")
local layout = require("eink.layout")

local CHAT = assert(openui.library(harness.read(harness.ROOT .. "/examples/library/openui-chat.json")))

local S = L.suite("paper")
local ok = S.ok

--- Parses `text` whole with the chat library; returns the error count and the first error.
local function errors_of(text)
  local program = openui.parse(text, CHAT)
  local list = program and program.errors or { "no program" }
  local first = list[1]
  return #list, first and (first.code or tostring(first)) .. " " .. tostring(first.statementId or first.message or "")
end

local function session(text, state)
  local s = openui.session{ library = CHAT, state = state }
  s:update(text, false)
  return s
end

-- ---------------------------------------------------------------------------
-- Auto-answer timing (fake clock)
-- ---------------------------------------------------------------------------

do
  local a = paper.auto{ pause = 1.5, sign = 0.3 }
  local act, sign = a:step(0, nil, false)
  ok("auto: nothing to ask on a page without new writing", act == nil and sign == false)
  ok("auto: not active without writing", not a:active())

  a:wrote()
  ok("auto: new writing makes it active", a:active() and a:pending())
  act, sign = a:step(10.1, 10.0, false)
  ok("auto: no sign while the pen was seen just now", act == nil and sign == false)
  act, sign = a:step(10.35, 10.0, false)
  ok("auto: the reading sign shows 0.3 s after the pen left", act == nil and sign == true)
  act, sign = a:step(11.4, 10.0, false)
  ok("auto: no ask before the pause", act == nil and sign == true)
  -- A hover frame (the pen near, not touching) counts as the pen being there.
  act, sign = a:step(11.45, 11.4, false)
  ok("auto: a hover frame hides the sign and restarts the pause", act == nil and sign == false)
  act, sign = a:step(12.89, 11.4, false)
  ok("auto: still no ask 1.49 s after the last frame", act == nil)
  act, sign = a:step(12.9, 11.4, false)
  ok("auto: asks 1.5 s after the last pen frame", act == "ask" and sign == true)
  act = a:step(13, 11.4, false)
  ok("auto: asks once for the same writing", act == nil)
  ok("auto: not pending once asked", not a:pending())

  -- Writing again before the answer's first text cancels the ask.
  ok("auto: writing before the answer cancels the ask", a:wrote() == "cancel")
  act = a:step(13.2, 13.1, false)
  ok("auto: no ask right after the cancel", act == nil)
  act = a:step(14.6, 13.1, false)
  ok("auto: asks again after the next pause", act == "ask")

  -- Once the answer started, writing does not cancel it; it asks again after the answer.
  a:started()
  local _, s2 = a:step(14.7, 13.1, false)
  ok("auto: the sign goes once the answer started", s2 == false)
  ok("auto: writing while the answer is drawn does not cancel it", a:wrote() == nil)
  a:done()
  act = a:step(20, 15, true)
  ok("auto: no ask while an answer is drawn (busy)", act == nil)
  act = a:step(21, 15, false)
  ok("auto: the writing during the answer is asked about after it", act == "ask")

  -- A failed ask does not repeat by itself.
  a:failed()
  act = a:step(30, 15, false)
  ok("auto: a failed ask is not repeated without new writing", act == nil and not a:active())
  a:wrote()
  act = a:step(33, 31, false)
  ok("auto: new writing after a failure is asked about", act == "ask")

  -- The host never calls done(): an answer ends once it is no longer busy,
  -- and writing after it is asked about (seen on the Kobo: a second question
  -- under the first answer was never asked).
  local c = paper.auto{ pause = 1.5, sign = 0.3 }
  c:wrote()
  ok("auto: first writing is asked about", c:step(2, 0, false) == "ask")
  c:started()
  ok("auto: no ask while the answer is drawn", c:step(3, 0, true) == nil)
  ok("auto: the drawn answer ends the ask by itself", c:step(4, 0, false) == nil and c.asking == nil)
  ok("auto: not active once the answer is drawn and nothing new is written", not c:active())
  c:wrote()
  ok("auto: writing after the answer is not a cancel", c.asking == nil)
  ok("auto: writing after the answer is asked about after the pause", c:step(10, 8, false) == "ask")
  local d = paper.auto{ pause = 1.5, sign = 0.3 }
  d:wrote(); d:step(2, 0, false); d:started()
  ok("auto: writing while the answer is drawn waits", d:wrote() == nil and d:step(3, 2.9, true) == nil)
  ok("auto: and is asked about once the answer is drawn", d:step(5, 2.9, false) == "ask")

  -- A press sent the page with its writing (Kobo log, 14 Dec: the same card
  -- was asked about again 4 s after its Send): that writing is not asked
  -- about by itself; newer writing is.
  local p = paper.auto{ pause = 1.5, sign = 0.3 }
  p:wrote()
  p:covered()
  ok("auto: writing a press sent is not pending", not p:pending() and not p:active())
  ok("auto: and not asked about once the press's answer started", p:step(10, 0, false) == nil)
  p:wrote()
  ok("auto: writing after the press is asked about", p:step(20, 15, false) == "ask")

  -- The pen down (busy) holds the ask even when no frame time is known.
  local b = paper.auto{}
  b:wrote()
  ok("auto: pen down holds the ask", b:step(100, nil, true) == nil)
  ok("auto: defaults are AUTO_ASK_PAUSE 1.5 s and the sign 0.3 s", b.pause == 1.5 and b.sign_after == 0.3)
  ok("auto: no frame time at all counts as the pen gone", b:step(100, nil, false) == "ask")
end

do -- Answer when I underline (trigger "underline"): pauses never ask, an underline asks at once.
  local u = paper.auto{ pause = 1.5, sign = 0.3, trigger = "underline" }
  ok("underline: the trigger is kept", u.trigger == "underline")
  u:wrote()
  ok("underline: writing alone is not pending", not u:pending() and not u:active())
  local act, sign = u:step(100, 0, false)
  ok("underline: a long pause never asks, and shows no sign", act == nil and sign == false)
  u:wrote(true)
  ok("underline: an underline makes the writing pending", u:pending() and u:active())
  ok("underline: no ask while the pen is down", u:step(100.05, 100, true) == nil)
  act, sign = u:step(100.1, 100.09, false)
  ok("underline: asks at once once the pen is up, without the pause", act == "ask" and sign == true)
  ok("underline: asks once", u:step(100.2, 100.09, false) == nil)
  ok("underline: more writing before the answer does not cancel it", u:wrote() == nil and u.asking ~= nil)
  ok("underline: a new underline before the answer cancels it", u:wrote(true) == "cancel")
  ok("underline: and asks again at once, with the newer writing", u:step(101, 100.99, false) == "ask")
  u:started()
  ok("underline: writing while the answer is drawn waits", u:wrote() == nil and u:step(102, 101, true) == nil)
  ok("underline: and is not asked about after it without an underline",
    u:step(110, 101, false) == nil and not u:active())
  u:wrote(true)
  ok("underline: an underline after the answer asks", u:step(111, 110.95, false) == "ask")
  u:failed()
  ok("underline: a failed ask is not repeated by itself", u:step(120, 111, false) == nil and not u:active())
  local q = paper.auto{ trigger = "underline" }
  q:wrote(true)
  q:covered()
  ok("underline: writing a press sent is not asked about again", not q:pending() and q:step(5, 0, false) == nil)
  local pz = paper.auto{ pause = 1.5, sign = 0.3, trigger = "pause" }
  pz:wrote(true)
  ok("pause: an underline waits for the pause like any writing",
    pz:step(1, 0.5, false) == nil and pz:step(2.1, 0.5, false) == "ask")
  ok("auto: without a trigger, or an unknown one, it is the pause (as before)",
    paper.auto{}.trigger == "pause" and paper.auto{ trigger = "x" }.trigger == "pause")
end

-- ---------------------------------------------------------------------------
-- Space left
-- ---------------------------------------------------------------------------

do
  ok("answer_top: a gap below the ink", paper.answer_top(400, nil, 20) == 420)
  ok("answer_top: below the content when it is lower", paper.answer_top(400, 600, 20) == 620)
  ok("answer_top: below the ink when it is lower", paper.answer_top(700, 600, 20) == 720)
  ok("answer_top: nil without ink or content", paper.answer_top(nil, nil, 20) == nil)
  local sp = paper.space_left(420, 1580, 58)
  ok("space_left: pixels and lines of prose", sp.px == 1160 and sp.lines == 20, sp.px .. " " .. sp.lines)
  sp = paper.space_left(1600, 1580, 58)
  ok("space_left: never below 0", sp.px == 0 and sp.lines == 0)
  sp = paper.space_left(400.6, 457, 56)
  ok("space_left: whole numbers", sp.px == 56 and sp.lines == 1, sp.px .. " " .. sp.lines)
  ok("space_left: no line height gives 0 lines", paper.space_left(0, 100, 0).lines == 0)
end

-- ---------------------------------------------------------------------------
-- Live edit: the provisional program while the patch streams
-- ---------------------------------------------------------------------------

do
  local base = 'root = Card([head, q])\nhead = CardHeader("Hi")\nq = TextContent("question")'
  local patch = '```openui-edit\nroot = Card([head, q, a1, a2])\na1 = TextContent("The answer is short.")\n'
    .. 'a2 = ListBlock([i1, i2])\ni1 = ListItem("One", "first")\ni2 = ListItem("Two", "second")\n```'
  local live = paper.live(base)
  local s = openui.session{ library = CHAT }
  s:update(base, false)
  local ids0 = {}
  for _, c in ipairs(s:root().children) do ids0[c.id] = true end
  local all_ok, shown, cut_ok = true, {}, true
  for i = 1, #patch do
    local text = live:text(patch:sub(1, i))
    local okp = pcall(function() s:update(text, true) end)
    if not okp then all_ok = false end
    local root = s:root()
    -- The old parts stay drawn all along: never a placeholder for them.
    for _, c in ipairs(root and root.children or {}) do
      if ids0[c.id] and c.pending then cut_ok = false end
    end
    local n = root and #root.children or 0
    shown[n] = shown[n] or i
  end
  ok("live: every prefix gives a program the session reads", all_ok)
  ok("live: the old parts never turn into placeholders", cut_ok)
  ok("live: the new parts appear one by one, in order", shown[3] and shown[4] and shown[3] < shown[4],
    tostring(shown[3]) .. " " .. tostring(shown[4]))
  -- The root's new names are awaiting before they are written.
  local r = paper.live(base)
  s = session(base)
  s:update(r:text('root = Card([head, q, a1, a2])\na1 = TextContent("The ans'), true)
  local aw = s:root().awaiting or {}
  ok("live: names not written yet are awaiting (pencil underdrawing)", #aw == 1 and aw[1].name == "a2",
    #aw)
  ok("live: the statement being written is shown pending", s:root().children[3].pending == true)
  -- A statement that re-declares an existing name waits until it is complete.
  local half = r:text('root = Card([head, q, a')
  ok("live: a half root is not shown; the page stays as it was", half == base .. "\n" .. paper.LIVE_TAIL, half)
  -- The final merge is the spec's.
  local final = r:final(patch)
  ok("live: the final program is openui.merge of the whole patch", final == openui.merge(base, patch))
  ok("live: the final program parses without errors", errors_of(final) == 0, select(2, errors_of(final)))
  s:update(final, false)
  ok("live: the last provisional tree equals the final one", #s:root().children == 4)
  -- A blank page: the patch is the whole program.
  local blank = paper.live("")
  local t = blank:text("root = Card([a1])\na1 = TextContent(\"Hel")
  ok("live: a blank page shows the patch as it comes", t == 'root = Card([a1])\na1 = TextContent("Hel', t)
  ok("live: nothing at all before the first statement", paper.live(""):text("```openui-ed") == "")
end

-- ---------------------------------------------------------------------------
-- Overflow: the split into two valid programs
-- ---------------------------------------------------------------------------

do
  local text = table.concat({
    'root = Card([head, q, CardHeader("Inline", "header"), list, form, more])',
    'head = CardHeader("Best OpenUI components")',
    'q = TextContent("The most useful ones to start with")',
    'list = ListBlock([i1, i2, i3])',
    'i1 = ListItem("Card", "The main box")',
    'i2 = ListItem("Table", "Compare data")',
    'i3 = ListItem("BarChart", "Numbers as pictures")',
    '$pick = "table"',
    'form = Form("choose", btns, [fc])',
    'fc = FormControl("Which one?", RadioGroup("which", [RadioItem("Table", "", "table"), RadioItem("Chart", "", "chart")], $pick))',
    'btns = Buttons([Button("Send", Action([@ToAssistant("My pick")]), "primary")])',
    'more = FollowUpBlock([FollowUpItem("Show a Table")])',
  }, "\n")
  ok("split: the example parses without errors", errors_of(text) == 0, select(2, errors_of(text)))
  local r = assert(paper.root_items(text))
  ok("root_items: every child, inline ones as written", #r.items == 6 and r.items[3] == 'CardHeader("Inline", "header")'
    and r.head == "root = Card([" and r.tail == "])", #r.items)
  local s = session(text)
  local names = {}
  for i, c in ipairs(s:root().children) do names[i] = c.statement or false end
  ok("root_items: one item per child in the tree", #names == #r.items)

  local a, b = paper.split(text, 4, names)
  ok("split: two programs", type(a) == "string" and type(b) == "string", b)
  ok("split: the first page parses without errors", errors_of(a) == 0, select(2, errors_of(a)))
  ok("split: the continuation parses without errors", errors_of(b) == 0, select(2, errors_of(b)))
  local sa, sb = session(a), session(b)
  local ca, cb = sa:root().children, sb:root().children
  ok("split: the first page keeps children 1..k-1 and ends with the note",
    #ca == 4 and ca[1].statement == "head" and ca[3].type == "CardHeader" and ca[4].statement == paper.MORE_NAME)
  ok("split: the note says it continues", ca[4].props and ca[4].props.text == paper.MORE)
  ok("split: the continuation starts with its note, then children k..n",
    #cb == 4 and cb[1].statement == paper.CONTINUED_NAME and cb[2].statement == "list" and cb[4].statement == "more")
  ok("split: the first page drops the statements it no longer needs", not a:find("i1 = ", 1, true)
    and not a:find("form = ", 1, true))
  ok("split: the continuation keeps what its children need, and the state", b:find("i3 = ", 1, true)
    and b:find("$pick", 1, true) and b:find("btns = ", 1, true) and not b:find("head = ", 1, true))

  -- Form state across the split: the saved state goes with the continuation.
  local live = session(text)
  local radio
  local function walk(n)
    if n.type == "RadioGroup" then radio = n end
    for _, c in ipairs(n.children) do walk(c) end
  end
  walk(live:root())
  live:write(radio.id, "chart")
  local snap = live:state()
  local cont = session(b, snap)
  radio = nil
  walk(cont:root())
  ok("split: the form state works on the continuation page", radio and radio.value == "chart", radio and radio.value)
  local fired
  cont = openui.session{ library = CHAT, state = snap, on_action = function(ev) fired = ev end }
  cont:update(b, false)
  local button
  local function find_button(n)
    if n.type == "Button" then button = n end
    for _, c in ipairs(n.children) do find_button(c) end
  end
  find_button(cont:root())
  cont:press(button.id)
  ok("split: a press on the continuation sends the form's state", fired and fired.formName == "choose"
    and js.is_object(js.get(fired.formState, "choose"))
    and js.get(js.get(fired.formState, "choose"), "which") ~= nil, fired and openui.json.encode(fired.formState))

  -- k = 1: everything moves; the first page keeps only the note.
  local a1, b1 = paper.split(text, 1, names)
  ok("split at 1: the first page is only the note", a1 and #session(a1):root().children == 1 and errors_of(a1) == 0)
  ok("split at 1: the continuation has every child", b1 and #session(b1):root().children == 7)
  -- Out of range, a root that is not an array, a tree that disagrees.
  ok("split: k past the end is refused", paper.split(text, 7, names) == nil)
  ok("split: a root without an array is refused", paper.split('root = TextContent("x")', 1) == nil)
  ok("split: names that disagree are refused", paper.split(text, 2, { "x", "q", false, "list", "form", "more" }) == nil)
  -- Note names never collide with the page's own statements.
  local taken = text .. "\n" .. paper.MORE_NAME .. ' = TextContent("mine")'
  local a2 = paper.split(taken, 3)
  ok("split: a free note name when the page uses it", a2 and a2:find(paper.MORE_NAME .. "2 = ", 1, true), a2)
  -- Strings with commas and brackets stay in one child.
  local tricky = 'root = Card([TextContent("a, b ] c"), TextContent(\'x, [y]\'), t])\nt = TextContent("z")'
  local rt = paper.root_items(tricky)
  ok("root_items: commas and brackets inside strings", rt and #rt.items == 3 and rt.items[2] == "TextContent('x, [y]')")

  -- split_index: the first child below the limit.
  ok("split_index: the first child that does not fit", paper.split_index({ 100, 300, 900, 1200 }, 1000) == 4)
  ok("split_index: nil when all fit", paper.split_index({ 100, 300 }, 1000) == nil)
  ok("split_index: an undrawn child fits", paper.split_index({ 100, nil, 1100 }, 1000, 3) == 3)

  -- move_paths: removed parts, field ink and pressed marks follow their child.
  local kept, moved = paper.move_paths({ { path = "1", name = "head" }, { path = "5/1/2", name = "x" } }, 4, "path")
  ok("move_paths: entries under kept children stay", #kept == 1 and kept[1].path == "1")
  ok("move_paths: entries under moved children move after the note", #moved == 1 and moved[1].path == "3/1/2")
  local k2, m2 = paper.move_paths({ "2", "4", "6/1" }, 4)
  ok("move_paths: plain paths", #k2 == 1 and m2[1] == "2" and m2[2] == "4/1")

  -- Layout: the split page fits where the whole one did not.
  local env = { x = 0, y = 0, width = 600, text_width = function(t) return #t * 10 end,
    line_height = function() return 40 end }
  local whole = layout.build(s:root(), env)
  local bottoms = {}
  for i, c in ipairs(s:root().children) do
    local bx = whole.boxes[c.id]
    bottoms[i] = bx and (bx.y + bx.h) or nil
  end
  local k = paper.split_index(bottoms, bottoms[4] - 1, #names)
  local first = paper.split(text, k, names)
  local fl = layout.build(session(first):root(), env)
  ok("split: the first page is shorter than the whole page", k == 4 and fl.bottom < whole.bottom, k)
end

S.done()
