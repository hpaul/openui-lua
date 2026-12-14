--[[
The paper app end to end, on a 1264x1680 screen with an empty document
and a bridge whose Claude is tools/bridge/test/fake-claude.ts answering
with paper-answer.txt (an edit). Run it with scenario.sh paper.

An agent's page that does not fit (the café lesson: split onto 2 pages),
a strike that removes a callout, the next page, handwriting in a field, a
slider and a button with the pen (an action), a blank page, free ink that
is answered by itself twice (auto-answer, a live edit under the ink), a
press on Claude's answer (an ask), a long page split twice, a swipe back,
and a new document (hold the cross, Yes). Then the app closes.
]]
local here = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or "."
local repo = here .. "/../../.."
local show = "cd '" .. repo .. "/tools/bridge' && MCP_URL=" .. (os.getenv("OPENUI_BRIDGE_URL") or "http://127.0.0.1:8787")
  .. "/mcp node test/e2e-client.ts show "
local function zigzag(x, y, w, h, n)
  local c = {}
  for i = 0, n do c[#c + 1] = { x + w * i / n, (i % 2 == 0) and y or (y + h) } end
  return c
end
local NEXT, CROSS = { 1014, 77 }, { 1174, 90 }
return {
  { t = 3, shot = "01-empty" },
  { t = 4, sh = show .. "'" .. repo .. "/tests/fixtures/pages/cafe/1-try.oui'" },
  { t = 12, shot = "02-cafe-split" },
  { t = 13, pen = { { 70, 1000 }, { 1150, 1010 } }, label = "strike the callout" },
  { t = 16, shot = "03-struck" },
  { t = 17, tap = NEXT },
  { t = 20, shot = "04-page2" },
  { t = 21, pen = zigzag(100, 520, 400, 50, 8), label = "handwriting in the TextArea" },
  { t = 24, pen = { { 606, 750 }, { 608, 752 } }, label = "pen tap on slider 4" },
  { t = 27, shot = "05-field-ink" },
  { t = 28, pen = { { 150, 933 }, { 152, 935 } }, label = "pen tap on Check" },
  { t = 31, shot = "06-pressed" },
  { t = 32, tap = NEXT },
  { t = 35, shot = "07-blank" },
  { t = 36, pen = zigzag(120, 300, 500, 60, 10), label = "free ink on the blank page" },
  { t = 40, pen = zigzag(120, 420, 300, 60, 6), label = "more free ink" },
  { t = 50, shot = "08-answered" },
  { t = 51, pen = { { 230, 735 }, { 232, 737 } }, label = "pen tap on Tell me more (answer page: an ask)" },
  { t = 58, shot = "09-asked-again" },
  { t = 59, sh = show .. "'" .. here .. "/paper-long.oui'" },
  { t = 70, shot = "10-long-split" },
  { t = 71, tap = NEXT },
  { t = 74, shot = "11-continued" },
  { t = 75, swipe = "east" },
  { t = 78, shot = "12-swiped-back" },
  { t = 79, hold = CROSS },
  { t = 82, shot = "13-confirm" },
  { t = 83, tap = { 480, 945 } },
  { t = 87, shot = "14-new-document" },
  { t = 88, tap = CROSS },
  { t = 91, quit = true },
}
