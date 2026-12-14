--[[
OpenUI canvas, phase P6: Claude's marks on the user's writing, end to end on
a 1264x1680 screen, with a private bridge whose Claude is
tools/bridge/test/fake-claude.ts answering every ask with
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
     it); the bridge gets a "mark-removed" report with the marks left.

After each change app:check() compares the screen with the view bitmap and
the view with a fresh compose; each must show 0 pixels differing.
]]
local S = require("eink.canvas.scene")
local C = require("eink.canvas.camera")
local marks = require("eink.canvas.marks")

local ink -- the ink card's id

local function zigzag(x, y, w, h, n)
  local c = {}
  for i = 0, n do c[#c + 1] = { x + w * i / n, (i % 2 == 0) and y or (y + h) } end
  return c
end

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

local steps = {}
local function at(t, s) s.t = t; steps[#steps + 1] = s end
local function check(t, label) at(t, { fn = function(app) return (app:check()) end, label = label }) end

at(5, { fn = function(app)
  local b = S.bounds(app.store.scene)
  local dy = (b.y + b.h) - (app.cam.y + 260)
  app.viewer:panBy(0, -dy)
  return string.format("view %d,%d %dx%d; moved the view down by %d", app.vrect.x, app.vrect.y, app.vrect.w,
    app.vrect.h, dy)
end })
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
at(32, { quit = true })
return steps
