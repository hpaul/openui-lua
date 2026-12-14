--[[
Ink map: a card's free handwriting grouped into lines and words, with ids,
so a model can point at "w7" (plan §15, set-of-mark prompting).

  local inkmap = require("eink.inkmap")
  local m = inkmap.build(strokes, opts)
  -- m.lines = { { id = "l1", box = { x, y, w, h }, words = { "w1", "w2" } }, ... }
  -- m.words = { { id = "w1", line = "l1", box = { x, y, w, h }, strokes = { 3, 1 } }, ... }
  -- m.xh, m.lh: the x-height and line height estimates, px
  -- m.next: the number the next new word id would get (for opts.prev)
  inkmap.word(m, id), inkmap.line(m, id)   -- a group by id, or nil

A stroke is a list of points { x =, y = } (extra fields are ignored).
Strokes are expected in writing order, as the pen delivers them and as
hosts/koreader/doc.lua stores them. Words list the indices of their strokes.

The rule:
  - strokes smaller than DOT both ways (i-dots, full stops) are set aside;
  - x-height = the 30th-percentile stroke height; line height = 1.6 x the
    median stroke height (each at least MIN_XH);
  - lines: walking strokes left to right, a stroke joins the line whose last
    stroke centre is within LINE_BAND x the line height (the nearest such
    line), or starts a new line; lines are then sorted by their median centre;
  - words: inside a line, strokes in x order; a horizontal gap past the
    right edge of the word so far larger than WORD_GAP x the x-height starts
    a new word;
  - a dot joins a word whose x-range is within DOT_REACH_X x-heights of it
    and whose box is within DOT_REACH_Y x-heights of it: the word of the
    stroke written just before it, else just after it, else the nearest
    (2 x the x distance + the distance to the word's top); a dot near no
    word is a word of its own.

How the numbers were chosen (evaluation scripts in the P0 scratch folder
realink/; real fixtures in tests/fixtures/ink/kobo-real.lua):
  - P0, synthetic handwriting (p0/h9, 300 pages a case, word gaps 0.75 +-
    0.2 x-height): WORD_GAP 0.35 got 96 % of words exactly right; the older
    0.45 x line height rule 19 %, an adaptive (Otsu) split 65-78 %.
  - P2, the user's real Kobo ink (15 pages, 92 words, marks and punctuation
    judged by eye from the rendered pages): the P0 rule got 72 (78 %). On
    this ink the gap between words is 1.14 x-heights at the median (10th
    percentile 0.62), and the widest gap inside a word reaches 0.71
    (90th percentile 0.54): capitals and t-bars are written apart. So
    WORD_GAP is 0.5 (0.5 and 0.55 tie), and dots follow writing order and
    may sit below their word (a question mark). Result: 81 of 92 (88 %).
    On the synthetic pages, whose gaps are tighter than this user's, the
    same rule gets 83 %. What still fails: a capital written far from the
    rest of its word, two words joined by a long t-bar, and lines of
    slanted writing that cross each other.
P5 re-tunes on more real pages before the marks feature ships.

Ids. Without opts.prev, ids follow reading order: lines top to bottom, words
left to right across lines, w1, w2, ... With opts.prev (the map of an
earlier build of the same card), a word whose strokes are mostly the same
strokes as an earlier word keeps that word's id, and new words get fresh
numbers after prev.next; so erasing a word removes only its id. Strokes are
matched by their `id` field when they have one, else by table identity.

Pure Lua: no globals, no host calls. Odd input (no points, missing or
non-finite numbers, not a table) gives empty groups, never an error.
]]

local T = require("eink.tokens")

local M = {}

local floor, max, min, abs = math.floor, math.max, math.min, math.abs

local MM = T.dpi / 25.4

M.T = {
  DOT = 1.6 * MM,      -- px: smaller than this both ways is a dot
  LINE_BAND = 0.6,     -- share of the line height
  WORD_GAP = 0.5,      -- share of the x-height (P0 synthetic: 0.35)
  XH_RANK = 0.3,       -- the x-height is this percentile of stroke heights
  LINE_FROM_MEDIAN = 1.6, -- line height = this x the median stroke height
  MIN_XH = 2 * MM,     -- px: smallest x-height and median height assumed
  DOT_REACH_X = 0.72,  -- x-heights: a dot this far left or right of a word's x-range joins it
  DOT_REACH_Y = 2,     -- x-heights: and this far above or below the word
  DOT_ORDER = 1,       -- 1: a dot prefers the word of the stroke written just
                       -- before or after it (strokes are in writing order)
  DOT_BOX = 1,         -- 1: "near" is measured to the word's box; 0: to its top (P0)
  KEEP_SHARE = 0.5,    -- with opts.prev: a word keeps an old id when more than
                       -- this share of both its strokes and the old word's match
}

M.LIMITS = {
  strokes = 2000,      -- strokes looked at
  points = 6000,       -- points of one stroke looked at
}

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

-- The box of one stroke, or nil when it has no usable point.
local function box(s)
  if type(s) ~= "table" then return nil end
  local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
  local n = min(#s, M.LIMITS.points)
  local any = false
  for i = 1, n do
    local p = s[i]
    if type(p) == "table" and finite(p.x) and finite(p.y) then
      any = true
      if p.x < x0 then x0 = p.x end
      if p.x > x1 then x1 = p.x end
      if p.y < y0 then y0 = p.y end
      if p.y > y1 then y1 = p.y end
    end
  end
  if not any then return nil end
  return { x0 = x0, y0 = y0, x1 = x1, y1 = y1, cx = (x0 + x1) / 2, cy = (y0 + y1) / 2, w = x1 - x0, h = y1 - y0 }
end

local function median(t)
  if #t == 0 then return 0 end
  local c = {}
  for i = 1, #t do c[i] = t[i] end
  table.sort(c)
  return c[floor((#c + 1) / 2)]
end

local function key_of(s)
  if type(s) == "table" and s.id ~= nil then return s.id end
  return s
end

-- Re-uses ids of `prev` for words whose stroke sets mostly match.
local function keep_ids(words, strokes, prev)
  local old_of = {}   -- stroke key -> old word id
  local old_n = {}    -- old word id -> number of strokes
  for _, W in ipairs(type(prev.words) == "table" and prev.words or {}) do
    if type(W) == "table" and type(W.keys) == "table" then
      old_n[W.id] = #W.keys
      for _, k in ipairs(W.keys) do old_of[k] = W.id end
    end
  end
  local cand = {}
  for wi, W in ipairs(words) do
    local count = {}
    for _, si in ipairs(W.strokes) do
      local id = old_of[key_of(strokes[si])]
      if id then count[id] = (count[id] or 0) + 1 end
    end
    for id, c in pairs(count) do
      if c > M.T.KEEP_SHARE * #W.strokes and c > M.T.KEEP_SHARE * (old_n[id] or 0) then
        cand[#cand + 1] = { wi = wi, id = id, c = c }
      end
    end
  end
  table.sort(cand, function(a, b)
    if a.c ~= b.c then return a.c > b.c end
    if a.wi ~= b.wi then return a.wi < b.wi end
    return tostring(a.id) < tostring(b.id)
  end)
  local used = {}
  for _, c in ipairs(cand) do
    if not used[c.id] and not words[c.wi].id then
      used[c.id] = true
      words[c.wi].id = c.id
    end
  end
  local n = type(prev.next) == "number" and prev.next or 1
  for _, W in ipairs(words) do
    if not W.id then
      W.id = "w" .. n
      n = n + 1
    end
  end
  return n
end

--- Lines and words of `strokes` (see the header).
function M.build(strokes, opts)
  opts = type(opts) == "table" and opts or {}
  local out = { lines = {}, words = {}, xh = 0, lh = 0, next = 1 }
  if type(strokes) ~= "table" then return out end
  local Bx, main, dots = {}, {}, {}
  local n = min(#strokes, M.LIMITS.strokes)
  for i = 1, n do
    local b = box(strokes[i])
    if b then
      Bx[i] = b
      if b.w < M.T.DOT and b.h < M.T.DOT then dots[#dots + 1] = i else main[#main + 1] = i end
    end
  end
  if #main == 0 and #dots > 0 then
    -- Only dots: each is its own word on one line, so ids still exist.
    main, dots = dots, {}
  end
  if #main == 0 then return out end
  local hs = {}
  for _, i in ipairs(main) do hs[#hs + 1] = Bx[i].h end
  table.sort(hs)
  local xh = max(hs[max(1, floor(#hs * M.T.XH_RANK))] or 0, M.T.MIN_XH)
  local lh = max(median(hs), M.T.MIN_XH) * M.T.LINE_FROM_MEDIAN
  out.xh, out.lh = xh, lh

  -- Lines: left to right, join the nearest line within the band.
  table.sort(main, function(a, b)
    if Bx[a].x0 ~= Bx[b].x0 then return Bx[a].x0 < Bx[b].x0 end
    return a < b
  end)
  local lines = {}
  for _, i in ipairs(main) do
    local best, bd
    for _, L in ipairs(lines) do
      local d = abs(Bx[i].cy - L.last_cy)
      if d <= M.T.LINE_BAND * lh and (not bd or d < bd) then best, bd = L, d end
    end
    if not best then
      best = { members = {}, last_cy = Bx[i].cy }
      lines[#lines + 1] = best
    end
    best.members[#best.members + 1] = i
    best.last_cy = Bx[i].cy
  end
  for li, L in ipairs(lines) do
    local cys = {}
    for _, i in ipairs(L.members) do cys[#cys + 1] = Bx[i].cy end
    L.cy = median(cys)
    L.order = li
  end
  table.sort(lines, function(a, b)
    if a.cy ~= b.cy then return a.cy < b.cy end
    return a.order < b.order
  end)

  -- Words: split a line at gaps wider than WORD_GAP x-heights.
  local split = M.T.WORD_GAP * xh
  local words = {}
  for li, L in ipairs(lines) do
    L.id = "l" .. li
    L.list = {}
    local cur, right
    for _, i in ipairs(L.members) do
      if cur and Bx[i].x0 - right <= split then
        cur.strokes[#cur.strokes + 1] = i
        right = max(right, Bx[i].x1)
      else
        cur = { strokes = { i }, line = L.id }
        right = Bx[i].x1
        L.list[#L.list + 1] = cur
        words[#words + 1] = cur
      end
    end
  end

  -- Dots join the nearest word that covers them; a dot near no word is a
  -- word of its own (a full stop, a stray tap), so no ink goes unnamed.
  local reach = M.T.DOT_REACH_X * xh
  local alone = {}
  local word_of = {}
  for _, W in ipairs(words) do
    for _, i in ipairs(W.strokes) do word_of[i] = W end
  end
  for _, d in ipairs(dots) do
    local best, bd
    for _, W in ipairs(words) do
      local x0, x1, y0, y1 = math.huge, -math.huge, math.huge, -math.huge
      for _, i in ipairs(W.strokes) do
        x0 = min(x0, Bx[i].x0); x1 = max(x1, Bx[i].x1)
        y0 = min(y0, Bx[i].y0); y1 = max(y1, Bx[i].y1)
      end
      local dx = max(0, x0 - Bx[d].cx, Bx[d].cx - x1)
      -- Near enough: measured to the word's box (a question mark's dot sits
      -- below it). Nearest: measured to the word's top (an i's dot sits
      -- above its own word, not in the box of the tall word beside it).
      local top = abs(Bx[d].cy - y0)
      local dy = top
      if M.T.DOT_BOX == 1 then dy = max(0, y0 - Bx[d].cy, Bx[d].cy - y1) end
      local dist = dx * 2 + top
      -- Strokes come in writing order: a dot is made just before or after
      -- a stroke of its own word, so a neighbour's word wins when near enough.
      -- (The stroke before counts more: a dot usually follows its stroke.)
      if M.T.DOT_ORDER == 1 then
        if word_of[d - 1] == W then dist = dist - 2e9 elseif word_of[d + 1] == W then dist = dist - 1e9 end
      end
      if dx < reach and dy < M.T.DOT_REACH_Y * xh and (not bd or dist < bd) then best, bd = W, dist end
    end
    if best then
      best.strokes[#best.strokes + 1] = d
    else
      alone[#alone + 1] = d
    end
  end
  for _, d in ipairs(alone) do
    -- The line whose middle is nearest, or a line of its own.
    local best, bd
    for _, L in ipairs(lines) do
      local dd = abs(Bx[d].cy - L.cy)
      if dd <= M.T.LINE_BAND * lh and (not bd or dd < bd) then best, bd = L, dd end
    end
    if not best then
      best = { members = {}, cy = Bx[d].cy, list = {}, order = #lines + 1 }
      lines[#lines + 1] = best
    end
    local W = { strokes = { d }, line = best, x0 = Bx[d].x0 }
    -- Keep the line's words in x order.
    local at = #best.list + 1
    for k, V in ipairs(best.list) do
      if Bx[V.strokes[1]].x0 > Bx[d].x0 then at = k break end
    end
    table.insert(best.list, at, W)
    words[#words + 1] = W
  end
  if #alone > 0 then
    -- Lines in reading order again, words in reading order across them.
    table.sort(lines, function(a, b)
      if a.cy ~= b.cy then return a.cy < b.cy end
      return a.order < b.order
    end)
    words = {}
    for li, L in ipairs(lines) do
      L.id = "l" .. li
      for _, W in ipairs(L.list) do
        W.line = L.id
        words[#words + 1] = W
      end
    end
  end

  -- Boxes, then ids.
  for _, W in ipairs(words) do
    local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
    table.sort(W.strokes)
    W.keys = {}
    for k, i in ipairs(W.strokes) do
      x0 = min(x0, Bx[i].x0); y0 = min(y0, Bx[i].y0)
      x1 = max(x1, Bx[i].x1); y1 = max(y1, Bx[i].y1)
      W.keys[k] = key_of(strokes[i])
    end
    W.box = { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
  end
  local nextn
  if type(opts.prev) == "table" then
    nextn = keep_ids(words, strokes, opts.prev)
  else
    for k, W in ipairs(words) do W.id = "w" .. k end
    nextn = #words + 1
  end

  for _, L in ipairs(lines) do
    local ids = {}
    local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
    for k, W in ipairs(L.list) do
      ids[k] = W.id
      x0 = min(x0, W.box.x); y0 = min(y0, W.box.y)
      x1 = max(x1, W.box.x + W.box.w); y1 = max(y1, W.box.y + W.box.h)
    end
    out.lines[#out.lines + 1] = { id = L.id, box = { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }, words = ids }
  end
  for _, W in ipairs(words) do
    out.words[#out.words + 1] = { id = W.id, line = W.line, box = W.box, strokes = W.strokes, keys = W.keys }
  end
  out.next = nextn
  return out
end

function M.word(m, id)
  if type(m) ~= "table" or type(m.words) ~= "table" then return nil end
  for _, W in ipairs(m.words) do
    if W.id == id then return W end
  end
  return nil
end

function M.line(m, id)
  if type(m) ~= "table" or type(m.lines) ~= "table" then return nil end
  for _, L in ipairs(m.lines) do
    if L.id == id then return L end
  end
  return nil
end

return M
