--[[
Ink cards (plan §6.1, phase P5): handwriting on empty canvas becomes a card
of its own, which is then asked about like a blank paper page.

  local IC = require("eink.canvas.inkcard")
  IC.bounds(strokes, dx, dy)     -- the box { x, y, w, h } of the strokes' points
                                 -- moved by dx, dy, or nil
  IC.reach(strokes)              -- px: how far from this card's ink new writing
                                 -- still joins it
  IC.pick(cards, box)            -- which ink card new strokes (canvas box `box`)
                                 -- join: cards = { { id =, box =, reach = }, ... }
                                 -- (box: the card's ink in canvas units); the
                                 -- nearest within its reach, or nil
  IC.takes(page, o)              -- whether an ink card takes new writing near it
                                 -- (o.tilted, o.linked, o.answered: see below)
  IC.normalize(strokes, pad)     -- moves the strokes (in place) so their box
                                 -- starts at (pad, pad); returns the move dx, dy
                                 -- and the card size w, h (ink box + pad round it)

The rule. New writing joins an ink card that is not answered yet (or, with
o.answered, one that is: the "underline" setting, where the user writes on
under an answered question and underlines again to rethink the answer in
place, koreader.canvas.answers) when the gap between the new strokes' box and the card's ink box is at most the
card's reach: REACH (12 mm, eink.pen's group reach: the same distance that
keeps strokes in one pen group) or LINE_REACH line heights of the card's
own writing (eink.inkmap's line height estimate), whichever is larger. So a
next word on the same line and the next line of a paragraph join the card,
and writing a few lines further away starts a new card.

Tuned on the user's real Kobo ink (tests/fixtures/ink/kobo-real.lua, six
pages written in the paper app): every page, fed stroke by stroke in
writing order, stays one card (tests/canvas_inkcard.lua), and two pages
side by side SEPARATE px apart stay two cards.

Pure Lua: no globals, no host calls; odd input gives nil or no move, never
an error.
]]

local pen = require("eink.pen")
local js = require("openui.js")
local inkmap = require("eink.inkmap")

local IC = {}

local floor, max, min, huge = math.floor, math.max, math.min, math.huge
local MM = pen.MM or (require("eink.tokens").dpi / 25.4)

IC.T = {
  REACH = pen.THRESHOLDS.group.reach * MM, -- px: 12 mm
  LINE_REACH = 1.5,  -- line heights of the card's writing
  PAD = 24,          -- px of paper round an ink card's ink (plan §6.1 INK_PAD)
  SEPARATE = 400,    -- px: the test's gap between two writings that stay apart
}

local finite = js.is_finite

function IC.bounds(strokes, dx, dy)
  dx, dy = finite(dx) and dx or 0, finite(dy) and dy or 0
  local x0, y0, x1, y1 = huge, huge, -huge, -huge
  for _, s in ipairs(type(strokes) == "table" and strokes or {}) do
    for _, p in ipairs(type(s) == "table" and s or {}) do
      if type(p) == "table" and finite(p.x) and finite(p.y) then
        local w = finite(p.w) and p.w / 2 or 0
        x0, y0 = min(x0, p.x - w), min(y0, p.y - w)
        x1, y1 = max(x1, p.x + w), max(y1, p.y + w)
      end
    end
  end
  if x0 == huge then return nil end
  return { x = x0 + dx, y = y0 + dy, w = x1 - x0, h = y1 - y0 }
end

function IC.reach(strokes)
  local r = IC.T.REACH
  local ok, m = pcall(inkmap.build, strokes)
  if ok and type(m) == "table" and finite(m.lh) then r = max(r, IC.T.LINE_REACH * m.lh) end
  return r
end

-- The gap between two boxes (0 when they touch or overlap).
local function gap(a, b)
  local dx = max(0, max(a.x - (b.x + b.w), b.x - (a.x + a.w)))
  local dy = max(0, max(a.y - (b.y + b.h), b.y - (a.y + a.h)))
  return math.sqrt(dx * dx + dy * dy)
end
IC.gap = gap

function IC.pick(cards, box)
  if type(cards) ~= "table" or type(box) ~= "table" or not (finite(box.x) and finite(box.y)
    and finite(box.w) and finite(box.h)) then
    return nil
  end
  local best, bd
  for i, c in ipairs(cards) do
    local b = type(c) == "table" and c.box
    if type(b) == "table" and finite(b.x) and finite(b.y) and finite(b.w) and finite(b.h) then
      local d = gap(b, box)
      local r = finite(c.reach) and c.reach or IC.T.REACH
      if d <= r and (not bd or d < bd) then best, bd = c, d end
    end
  end
  return best and best.id or nil
end

--- Whether ink card `page` takes new writing written near it (see "The
--- rule"): a blank card with no program, not tilted (o.tilted: its ink is in
--- turned coordinates), and not answered (page.answered, or o.linked cards
--- answer it) unless o.answered.
function IC.takes(page, o)
  if type(page) ~= "table" or page.kind ~= "blank" or page.text ~= "" then return false end
  o = type(o) == "table" and o or {}
  if o.tilted then return false end
  if o.answered == true then return true end
  return not page.answered and (finite(o.linked) and o.linked or 0) == 0
end

function IC.normalize(strokes, pad)
  pad = finite(pad) and pad or IC.T.PAD
  local b = IC.bounds(strokes)
  if not b then return 0, 0, 2 * pad, 2 * pad end
  local dx, dy = floor(pad - b.x + 0.5), floor(pad - b.y + 0.5)
  if dx ~= 0 or dy ~= 0 then
    for _, s in ipairs(strokes) do
      for _, p in ipairs(type(s) == "table" and s or {}) do
        if type(p) == "table" and finite(p.x) and finite(p.y) then p.x, p.y = p.x + dx, p.y + dy end
      end
    end
  end
  return dx, dy, math.ceil(b.w + 2 * pad), math.ceil(b.h + 2 * pad)
end

return IC
