--[[
OpenUI canvas, phase P6: Claude's marks on the user's writing, end to end on
a 1264x1680 screen, with a private bridge whose Claude is
bridge/test/fake-claude.ts answering every ask with
canvas-marks-answer.txt (an openui-marks block, then a small answer page).
Run it with

    OPENUI_CANVAS_CARDS=2 FAKE_CLAUDE_DELAY_MS=150 SCENARIO_PORT=8795 \
      tools/koreader-emulator/scenario.sh canvas-marks

  1. two words ("Teh cat") are written on empty canvas with synthetic pen
     strokes: one ink card; auto-answer asks about it (POST /kobo/ask with
     the card's ink map and set-of-mark image);
  2. Claude's answer: a wavy underline under w1, an arrow from w1 to the
     note "The" in free space beside the writing, a circle round w2 (a
     marks op on the ink card), then its answer page beside it;
  3. the eraser over the wavy underline takes that mark (not the ink under
     it); the bridge gets a "mark-removed" report with the marks left;
  4. an agent (test/e2e-client.ts over MCP) calls remove_cards on Claude's
     answer and the user's ink card: the ink card is refused, the banner
     asks "Delete this card?", a tap on Delete deletes the answer; the
     tool's result is in mcp-remove.log;
  5. request_clear: the header's Clear banner; a tap on Keep keeps the
     canvas (mcp-clear.log);
  6. the ink card is tilted; the eraser along the circle takes it (writing
     and erasing ink stay blocked there).

After each change app:check() compares the screen with the view bitmap and
the view with a fresh compose; each must show 0 pixels differing.
]]
local S = require("eink.canvas.scene")
local C = require("eink.canvas.camera")
local G = require("eink.canvas.geom")

local here = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or "."
local H = dofile(here .. "/lib/steps.lua")
local mcp, read = H.mcp, H.read

local answer -- Claude's answer card's id

local function banner(app)
  local q = app.chrome.question
  return q and string.format("banner %q / %s / %s", q.text, q.yes.label, q.no.label) or "no banner"
end
local function button(which)
  return function(app)
    local q = app.chrome.question
    if not q then error("no banner") end
    local b = q[which]
    return { math.floor(b.x + b.w / 2), math.floor(b.y + b.h / 2) }
  end
end
local marks = require("eink.canvas.marks")

local ink -- the ink card's id

local zigzag = H.zigzag

local function newest_ink(app)
  local found
  for _, c in ipairs(app.store.scene.cards) do
    if c.page and c.page.kind == "blank" then found = c.id end
  end
  return found
end

local function marks_line(app)
  local c = ink and S.get(app.store.scene, ink)
  if not c then return "no ink card" end
  local parts = {}
  for _, m in ipairs(c.page.marks or {}) do
    local b = marks.paint_box(m)
    parts[#parts + 1] = string.format("%s %s on %s at %d,%d %dx%d%s", m.id, m.kind, m.target or "?", b and b.x or 0,
      b and b.y or 0, b and b.w or 0, b and b.h or 0, m.note and (' note "' .. table.concat(m.note.lines, " ") .. '"') or "")
  end
  local words = app.tools.maps[ink] and #app.tools.maps[ink].words or 0
  return string.format("ink card %s at %d,%d %dx%d, %d strokes, %d words in its map; %d marks: %s", c.id, c.x, c.y,
    c.w, c.h, #(c.page.ink or {}), words, #parts, table.concat(parts, "; "))
end

local steps, at, check = H.timeline()

at(5, { fn = H.below_fixtures })
at(7, { shot = "01-start" })

-- 1. "Teh cat": two words on one line, one ink card.
at(8, { pen = zigzag(140, 760, 190, 80, 8), step = 8, label = "word 1 (Teh)" })
at(9.2, { pen = zigzag(420, 765, 150, 80, 6), step = 8, label = "word 2 (cat), same line" })
at(10.5, { fn = function(app) ink = newest_ink(app); return marks_line(app) end, label = "the ink card" })

-- 2. Claude marks the writing and answers beside it.
at(22, { fn = marks_line, label = "after Claude's marks" })
at(22.3, { shot = "02-marked" })
check(22.6, "after the marks and the answer")

-- 3. The eraser over the wavy underline.
at(23.2, { pen = function(app)
  local c = S.get(app.store.scene, ink)
  local m = c and c.page.marks and c.page.marks[1]
  local it = m and marks.item(m)
  if not it then error("no mark to erase") end
  local pts = it.ops[1].pts
  local corners = {}
  for i = 1, #pts - 1, 8 do
    local sx, sy = C.to_screen(app.cam, c.x + pts[i], c.y + pts[i + 1])
    corners[#corners + 1] = { math.floor(sx), math.floor(sy) }
  end
  return corners
end, eraser = true, step = 6, label = "eraser along the wavy underline" })
at(26, { fn = marks_line, label = "after the eraser" })
at(26.3, { shot = "03-erased" })
check(26.6, "after the eraser")
-- 4. remove_cards from an agent: the answer goes after Delete, the user's writing is refused.
at(27, { fn = function(app)
  for _, c in ipairs(app.store.scene.cards) do
    if c.from == ink then answer = c.id end
  end
  if not answer then return "no answer card" end
  mcp("remove_cards", '{"pages":["' .. answer .. '","' .. ink .. '"]}', "mcp-remove.log")
  return "remove_cards " .. answer .. ", " .. ink
end, label = "an agent asks to delete" })
at(30, { fn = banner, label = "the delete banner" })
at(30.3, { shot = "04-delete-asked" })
at(31, { tap = button("yes") })
at(34, { fn = function(app)
  return string.format("answer %s there: %s; ink card there: %s; result: %s", tostring(answer),
    tostring(S.get(app.store.scene, answer) ~= nil), tostring(S.get(app.store.scene, ink) ~= nil), read("mcp-remove.log"))
end, label = "after Delete" })
at(34.3, { shot = "05-deleted" })
check(34.6, "after the delete")

-- 5. request_clear: the header's banner; Keep.
at(35, { fn = function() mcp("request_clear", "{}", "mcp-clear.log"); return "request_clear" end })
at(38, { fn = banner, label = "the clear banner" })
at(38.3, { shot = "06-clear-asked" })
at(39, { tap = button("no") })
at(42, { fn = function(app)
  return string.format("%d cards; result: %s", S.count(app.store.scene), read("mcp-clear.log"))
end, label = "after Keep" })
check(42.3, "after Keep")

-- 6. A tilted ink card: the eraser along the circle takes it.
at(43, { fn = function(app)
  S.rotate(app.store.scene, ink, 8)
  app.store:changed(nil)
  app.viewer:recompose()
  app:dirty("full")
  return marks_line(app)
end, label = "tilt the ink card" })
at(45, { pen = function(app)
  local c = S.get(app.store.scene, ink)
  local m
  for _, k in ipairs(c and c.page.marks or {}) do if k.kind == "circle" then m = k end end
  local it = m and marks.item(m)
  if not it then error("no circle to erase") end
  local pts = it.ops[1].pts
  local corners = {}
  for i = 1, #pts - 1, 8 do
    local sx, sy = C.to_screen(app.cam, G.to_canvas(c, pts[i], pts[i + 1]))
    corners[#corners + 1] = { math.floor(sx), math.floor(sy) }
  end
  return corners
end, eraser = true, step = 6, label = "eraser along the circle on the tilted card" })
at(48, { fn = marks_line, label = "after the eraser on the tilted card" })
at(48.3, { shot = "07-tilted-erased" })
check(48.6, "after the eraser on the tilted card")
at(52, { quit = true })
return steps
