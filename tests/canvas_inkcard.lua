-- Checks adapters/eink/canvas/inkcard.lua, the ink-card join rule (plan §6.1,
-- phase P5), on the user's real Kobo handwriting (tests/fixtures/ink/
-- kobo-real.lua), fed stroke by stroke in writing order as the canvas gets
-- it: every line of writing (eink.inkmap's lines) stays one ink card, with
-- its capitals, punctuation and t-bars written apart; lines of a paragraph
-- (a gap under one line height) join; writing three line heights or more
-- below starts a new card (the pages were written on paper, where separate
-- notes share a page: kobo-1 "Are you there ?" and "OpenUI next page" are
-- 394 px apart, kobo-4 has a scribble 350 px under "please"); two pages
-- side by side stay apart; and the helpers on odd input.
--
-- Usage: luajit tests/canvas_inkcard.lua   or   lua tests/canvas_inkcard.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
local IC = require("eink.canvas.inkcard")

local T = L.suite("canvas_inkcard")
local ok = T.ok

local pages = dofile(L.TESTS .. "/fixtures/ink/kobo-real.lua")
local function strokes_of(page, dx, dy)
  local out = {}
  for k, s in ipairs(page.strokes) do
    local pts = {}
    for x, y in s:gmatch("(%-?%d+),(%-?%d+)") do pts[#pts + 1] = { x = tonumber(x) + (dx or 0), y = tonumber(y) + (dy or 0) } end
    out[k] = pts
  end
  return out
end

-- The canvas's join loop: each stroke joins the card IC.pick names, else starts a card.
local function feed(strokes)
  local cards = {}
  for _, s in ipairs(strokes) do
    local box = IC.bounds({ s })
    local list = {}
    for _, c in ipairs(cards) do list[#list + 1] = { id = c.id, box = IC.bounds(c.strokes), reach = IC.reach(c.strokes) } end
    local id = IC.pick(list, box)
    local into
    for _, c in ipairs(cards) do if c.id == id then into = c end end
    if not into then
      into = { id = "c" .. (#cards + 1), strokes = {} }
      cards[#cards + 1] = into
    end
    into.strokes[#into.strokes + 1] = s
  end
  return cards
end

-- Each line of each real page is one card.
local inkmap = require("eink.inkmap")
local nlines = 0
for _, page in ipairs(pages) do
  local all = strokes_of(page)
  local m = inkmap.build(all)
  for _, w in ipairs(m.words) do
    for _, l in ipairs(m.lines) do
      if l.id == w.line then
        l.strokes = l.strokes or {}
        for _, k in ipairs(w.strokes) do l.strokes[#l.strokes + 1] = k end
      end
    end
  end
  for _, l in ipairs(m.lines) do
    table.sort(l.strokes)
    local list = {}
    for i, k in ipairs(l.strokes) do list[i] = all[k] end
    nlines = nlines + 1
    local n = #feed(list)
    ok("real ink " .. page.name .. " line " .. l.id .. " is one ink card", n == 1, n .. " cards")
  end
  ok("reach of " .. page.name .. " is at least REACH", IC.reach(all) >= IC.T.REACH)
end
ok("the real pages have 12 lines", nlines == 12, nlines)

-- Whole pages: notes far apart on one paper page are separate cards.
local EXPECT = { ["kobo-1"] = 2, ["kobo-2"] = 1, ["kobo-3"] = 1, ["kobo-4"] = 3, ["kobo-5"] = 1, ["kobo-6"] = 1 }
local count = {}
for i, page in ipairs(pages) do
  count[i] = #feed(strokes_of(page))
  ok("real page " .. page.name .. " (" .. page.text .. ") makes " .. EXPECT[page.name] .. " ink cards",
    count[i] == EXPECT[page.name], count[i])
end

-- Two pages side by side, SEPARATE px apart (and one below another), stay apart.
for i = 1, #pages - 1 do
  local a = strokes_of(pages[i])
  local ba = IC.bounds(a)
  local b = strokes_of(pages[i + 1], ba.x + ba.w + IC.T.SEPARATE, 0)
  local both = {}
  for _, s in ipairs(a) do both[#both + 1] = s end
  for _, s in ipairs(b) do both[#both + 1] = s end
  local want = count[i] + count[i + 1]
  ok("pages " .. i .. " and " .. (i + 1) .. " side by side stay apart", #feed(both) == want, #feed(both))
  local c = strokes_of(pages[i + 1], 0, ba.y + ba.h + IC.T.SEPARATE)
  both = {}
  for _, s in ipairs(a) do both[#both + 1] = s end
  for _, s in ipairs(c) do both[#both + 1] = s end
  ok("pages " .. i .. " and " .. (i + 1) .. " one below the other stay apart", #feed(both) == want, #feed(both))
end

-- Helpers on odd input.
ok("bounds of nothing", IC.bounds({}) == nil and IC.bounds(nil) == nil and IC.bounds({ { { x = 0 / 0, y = 1 } } }) == nil)
local b = IC.bounds({ { { x = 10, y = 20, w = 4 }, { x = 30, y = 25, w = 4 } } }, 100, 0)
ok("bounds include the nib and the move", b and b.x == 108 and b.y == 18 and b.w == 24 and b.h == 9, b and (b.x .. "," .. b.y .. " " .. b.w .. "x" .. b.h))
ok("pick of bad input", IC.pick(nil, nil) == nil and IC.pick({ { id = "a" } }, { x = 0, y = 0, w = 1, h = 1 }) == nil)
ok("pick: nearest within reach", IC.pick({
  { id = "far", box = { x = 0, y = 0, w = 10, h = 10 }, reach = 50 },
  { id = "near", box = { x = 100, y = 0, w = 10, h = 10 }, reach = 50 },
}, { x = 130, y = 0, w = 5, h = 5 }) == "near")
ok("pick: none within reach", IC.pick({ { id = "a", box = { x = 0, y = 0, w = 10, h = 10 }, reach = 5 } },
  { x = 30, y = 0, w = 5, h = 5 }) == nil)
do -- onto: ink from empty canvas that touches a card is that card's (see "Touching a card")
  local cards = {
    { id = "left", box = { x = 0, y = 0, w = 100, h = 100 } },
    { id = "right", box = { x = 100, y = 0, w = 100, h = 100 } },
  }
  ok("onto of bad input", IC.onto(nil, nil) == nil and IC.onto(cards, { x = "a" }, 8) == nil
    and IC.onto({ { id = "a" } }, { x = 0, y = 0, w = 1, h = 1 }, 8) == nil)
  ok("onto: the card it overlaps most", IC.onto(cards, { x = 80, y = 40, w = 60, h = 4 }, 0) == "right")
  ok("onto: a level line just outside a card, within tol", IC.onto(cards, { x = -20, y = 50, w = 60, h = 0 }, 8)
    == "left")
  ok("onto: beyond tol touches nothing", IC.onto(cards, { x = -80, y = 50, w = 60, h = 0 }, 8) == nil)
  ok("onto: on a tie the later card (on top) wins", IC.onto(cards, { x = 90, y = 40, w = 20, h = 4 }, 0) == "right")
end
local st = { { { x = 50, y = 70 }, { x = 150, y = 90 } }, { { x = 60, y = 200 } } }
local dx, dy, w, h = IC.normalize(st, 24)
ok("normalize moves the ink to the pad", dx == -26 and dy == -46 and st[1][1].x == 24 and st[1][1].y == 24
  and st[2][1].y == 154 and w == 148 and h == 178, table.concat({ dx, dy, w, h }, " "))
local dx2, dy2 = IC.normalize(st, 24)
ok("normalize again moves nothing", dx2 == 0 and dy2 == 0)
ok("normalize of nothing", select(1, IC.normalize({}, 24)) == 0)
ok("reach of odd strokes is REACH", IC.reach({ "x", 3 }) == IC.T.REACH and IC.reach(nil) == IC.T.REACH)

-- Which ink cards take new writing (IC.takes): an answered one too when the
-- user answers by underlining (the next writing and its underline rethink
-- the answer in place), within the same reach as any ink card.
do
  local MM = IC.T.REACH / 12
  local fresh = { kind = "blank", text = "", ink = {} }
  local answered = { kind = "blank", text = "", ink = {}, answered = true }
  ok("takes: an unanswered ink card", IC.takes(fresh, { linked = 0 }) == true)
  ok("takes: an answered one only when answered cards join",
    IC.takes(answered, { linked = 1 }) == false and IC.takes(answered, { linked = 1, answered = true }) == true)
  ok("takes: one with an answer linked to it, the same",
    IC.takes(fresh, { linked = 1 }) == false and IC.takes(fresh, { linked = 1, answered = true }) == true)
  ok("takes: never a tilted card", IC.takes(fresh, { tilted = true, answered = true }) == false)
  ok("takes: never Claude's card or a card with a program",
    IC.takes({ kind = "claude", text = "" }, { answered = true }) == false
    and IC.takes({ kind = "blank", text = "root = Card([])" }, { answered = true }) == false)
  ok("takes: odd input takes nothing", IC.takes(nil) == false and IC.takes("x", {}) == false)
  -- Writing near an answered card joins it within 12 mm, and starts a new card further away.
  local box = { x = 0, y = 0, w = 400, h = 60 }
  local cands = { { id = "ink-a", box = box, reach = IC.T.REACH } }
  ok("join: writing 10 mm under an answered card joins it",
    IC.pick(cands, { x = 0, y = 60 + 10 * MM, w = 200, h = 50 }) == "ink-a")
  ok("join: writing 10 mm right of it joins it", IC.pick(cands, { x = 400 + 10 * MM, y = 0, w = 100, h = 50 }) == "ink-a")
  ok("join: 20 mm under it is a new card", IC.pick(cands, { x = 0, y = 60 + 20 * MM, w = 200, h = 50 }) == nil)
  ok("join: 20 mm left of it is a new card", IC.pick(cands, { x = -20 * MM - 100, y = 0, w = 100, h = 50 }) == nil)
end

T.done()
