--[[
Rectangles and card transforms for the infinite canvas.

  local G = require("eink.canvas.geom")
  G.rect(x, y, w, h)               -- { x =, y =, w =, h = }, or nil for bad numbers
  G.empty(r)                       -- true when r has no area
  G.union(a, b)                    -- the smallest rect holding both (either may be nil)
  G.intersect(a, b)                -- the overlap, or nil
  G.overlaps(a, b, gap)            -- positive-area overlap, after growing a by gap
  G.contains(r, x, y)              -- x in [r.x, r.x + r.w), the same for y
  G.inflate(r, l, t, rr, b)        -- r grown by l, t, rr, b (one number grows every side)
  G.outward(r)                     -- r with its edges rounded outward to whole units
  G.align(r, grid, bounds)         -- edges rounded outward to multiples of `grid`,
                                   -- then clipped to `bounds` when given
  G.norm_deg(d)                    -- an angle in degrees, in (-180, 180]
  G.frame(card)                    -- the card's transform: { ox, oy, cx, cy, c, s }
  G.to_local(card, x, y)           -- canvas point -> card-local point (inverse transform)
  G.to_canvas(card, lx, ly)        -- card-local point -> canvas point
  G.paint_rect(card)               -- the card-local paint rect: layout box + bleed
  G.corners(card, lr)              -- the canvas points of card-local rect lr's four
                                   -- corners (clockwise from top left), turned
  G.bounds_of(card, lr)            -- their axis-aligned bounds
  G.paint_box(card)                -- the canvas paint box: the axis-aligned bounds of
                                   -- the rotated paint rect, rounded outward, plus
                                   -- ROT_PAD on each side when the card is tilted
  G.hit_card(card, x, y, tol)      -- whether canvas point (x, y) lies on the card's
                                   -- layout box grown by tol; also the local point
  G.bitmap_origin(card)            -- card-local top left of its upright bitmap
  G.sample_map(card, box)          -- the inverse map that turns that bitmap into
                                   -- a bitmap of canvas rect box (openui_clay.rotate)

Coordinates. Canvas units are the card's own pixels at camera scale 1. A card
has an upright layout box (x, y, w, h) in canvas units; (x, y) is its top
left corner before tilt. A tilted card turns by `rot` degrees (clockwise on
screen, since y grows downward) about the centre of its layout box. Card-local
coordinates put (0, 0) at the top left of the upright layout box, so ink,
hit tests and layout inside a card never see the tilt (plan §19).

The paint box is what drawing may touch: clearing, refresh rects, card bitmaps,
the spatial index and placement use it, never the layout box (plan §17). For a
tilted card the host draws the card upright into a bitmap of the paint rect and
rotates that bitmap into the paint box. Bilinear sampling spreads ink by up to
one source pixel, which ROT_PAD covers.

Pure Lua 5.1 / LuaJIT / 5.4+: no globals, no host calls. Bad numbers (nil, NaN,
inf, strings) give nil or a safe default; nothing here raises.
]]

local js = require("openui.js")

local G = {}

local floor, ceil, min, max = math.floor, math.ceil, math.min, math.max
local sin, cos, pi = math.sin, math.cos, math.pi

--- px: the panel driver widens every refresh rect to this grid (the MTK
--- driver, plan §5.3); refreshes and things that are refreshed often sit on it.
G.GRID = 16

--- Pad, in canvas units, around the bounds of a tilted card's paint rect: the
--- one-pixel reach of bilinear sampling, turned (at most sqrt(2)), rounded up.
G.ROT_PAD = 2

--- Below this many degrees from upright a card is treated as upright, so a
--- float that should be 0 never makes a card blurry.
G.ROT_EPS = 1e-6

--- Largest coordinate magnitude accepted anywhere (matches scene.LIMITS.coord
--- with room for sizes).
G.MAX_COORD = 1e8

--- A finite number no larger than MAX_COORD, or nil.
local function num(v)
  if not js.is_finite(v) then return nil end
  if v > G.MAX_COORD or v < -G.MAX_COORD then return nil end
  return v
end
G.num = num

function G.rect(x, y, w, h)
  x, y, w, h = num(x), num(y), num(w), num(h)
  if not (x and y and w and h) or w < 0 or h < 0 then return nil end
  return { x = x, y = y, w = w, h = h }
end

--- A rect from any table with x, y, w, h, checked; nil when it is not one.
function G.check(r)
  if type(r) ~= "table" then return nil end
  return G.rect(r.x, r.y, r.w, r.h)
end

function G.empty(r)
  return r == nil or r.w <= 0 or r.h <= 0
end

function G.copy(r)
  return r and { x = r.x, y = r.y, w = r.w, h = r.h }
end

function G.union(a, b)
  if G.empty(a) then return G.copy(b) end
  if G.empty(b) then return G.copy(a) end
  local x0, y0 = min(a.x, b.x), min(a.y, b.y)
  local x1, y1 = max(a.x + a.w, b.x + b.w), max(a.y + a.h, b.y + b.h)
  return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end

--- The smallest rect that holds a and b (either may be nil). Unlike
--- G.union it keeps rects of no width or height (the box of a straight
--- vertical stroke). A new table, or nil when both are nil.
function G.hull(a, b)
  if not a then return G.copy(b) end
  if not b then return G.copy(a) end
  local x0, y0 = min(a.x, b.x), min(a.y, b.y)
  local x1, y1 = max(a.x + a.w, b.x + b.w), max(a.y + a.h, b.y + b.h)
  return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end

function G.intersect(a, b)
  if G.empty(a) or G.empty(b) then return nil end
  local x0, y0 = max(a.x, b.x), max(a.y, b.y)
  local x1, y1 = min(a.x + a.w, b.x + b.w), min(a.y + a.h, b.y + b.h)
  if x1 <= x0 or y1 <= y0 then return nil end
  return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end

--- Positive-area overlap of a and b, with a grown by `gap` on every side
--- (so two rects exactly `gap` apart do not overlap).
function G.overlaps(a, b, gap)
  gap = gap or 0
  return a.x - gap < b.x + b.w and b.x < a.x + a.w + gap
    and a.y - gap < b.y + b.h and b.y < a.y + a.h + gap
end

function G.contains(r, x, y)
  return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h
end

--- Whether rect a lies wholly inside rect b.
function G.inside(a, b)
  return a.x >= b.x and a.y >= b.y and a.x + a.w <= b.x + b.w and a.y + a.h <= b.y + b.h
end

function G.inflate(r, l, t, rr, b)
  if t == nil then t, rr, b = l, l, l end
  return { x = r.x - l, y = r.y - t, w = r.w + l + rr, h = r.h + t + b }
end

function G.outward(r)
  local x0, y0 = floor(r.x), floor(r.y)
  local x1, y1 = ceil(r.x + r.w), ceil(r.y + r.h)
  return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end

--- Edges rounded outward to multiples of `grid` (default G.GRID), then
--- clipped to `bounds` when given. Returns nil when nothing is left.
function G.align(r, grid, bounds)
  if G.empty(r) then return nil end
  grid = grid or G.GRID
  local x0 = floor(r.x / grid) * grid
  local y0 = floor(r.y / grid) * grid
  local x1 = ceil((r.x + r.w) / grid) * grid
  local y1 = ceil((r.y + r.h) / grid) * grid
  local out = { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
  if bounds then return G.intersect(out, bounds) end
  return out
end

function G.norm_deg(d)
  d = num(d) or 0
  d = d % 360
  if d > 180 then d = d - 360 end
  return d
end

--- Whether a card is tilted.
function G.tilted(card)
  local r = card.rot or 0
  return r > G.ROT_EPS or r < -G.ROT_EPS
end

--- The card's transform. ox, oy: canvas position of the local origin before
--- the turn; cx, cy: the turning centre in canvas units; c, s: cos and sin.
function G.frame(card)
  local w, h = card.w or 0, card.h or 0
  local cx, cy = card.x + w / 2, card.y + h / 2
  if not G.tilted(card) then
    return { ox = card.x, oy = card.y, cx = cx, cy = cy, c = 1, s = 0 }
  end
  local a = card.rot * pi / 180
  return { ox = card.x, oy = card.y, cx = cx, cy = cy, c = cos(a), s = sin(a) }
end

--- Card-local -> canvas: turn (lx, ly) about the box centre, then place it.
function G.to_canvas(card, lx, ly, f)
  f = f or G.frame(card)
  local dx, dy = card.x + lx - f.cx, card.y + ly - f.cy
  return f.cx + dx * f.c - dy * f.s, f.cy + dx * f.s + dy * f.c
end

--- Canvas -> card-local: the inverse turn.
function G.to_local(card, x, y, f)
  f = f or G.frame(card)
  local dx, dy = x - f.cx, y - f.cy
  local ux, uy = dx * f.c + dy * f.s, -dx * f.s + dy * f.c
  return f.cx + ux - card.x, f.cy + uy - card.y
end

--- The card-local paint rect: the layout box grown by the card's bleed.
function G.paint_rect(card)
  local b = card.bleed
  local l, t, r, bb = 0, 0, 0, 0
  if type(b) == "table" then l, t, r, bb = b.l or 0, b.t or 0, b.r or 0, b.b or 0 end
  return { x = -l, y = -t, w = (card.w or 0) + l + r, h = (card.h or 0) + t + bb }
end

--- The canvas points of card-local rect `lr`'s corners, clockwise from the
--- top left: { { x =, y = }, ... } (four).
function G.corners(card, lr, f)
  f = f or G.frame(card)
  local xs = { lr.x, lr.x + lr.w, lr.x + lr.w, lr.x }
  local ys = { lr.y, lr.y, lr.y + lr.h, lr.y + lr.h }
  local out = {}
  for i = 1, 4 do
    local px, py = G.to_canvas(card, xs[i], ys[i], f)
    out[i] = { x = px, y = py }
  end
  return out
end

--- Axis-aligned canvas bounds of a card-local rect `lr` on the card.
function G.bounds_of(card, lr, f)
  local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
  for _, p in ipairs(G.corners(card, lr, f)) do
    x0, y0, x1, y1 = min(x0, p.x), min(y0, p.y), max(x1, p.x), max(y1, p.y)
  end
  return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end

--- The canvas paint box (see the header).
function G.paint_box(card)
  local pr = G.paint_rect(card)
  if not G.tilted(card) then
    return G.outward({ x = card.x + pr.x, y = card.y + pr.y, w = pr.w, h = pr.h })
  end
  local b = G.outward(G.bounds_of(card, pr))
  return G.inflate(b, G.ROT_PAD)
end

--- The card-local top left of the card's upright bitmap: the paint rect's
--- corner rounded down to whole pixels (koreader.canvas.card paint).
function G.bitmap_origin(card)
  local pr = G.paint_rect(card)
  return floor(pr.x), floor(pr.y)
end

--- The inverse map that turns the card's upright bitmap into a bitmap of
--- canvas rect `box` (its paint box): for box pixel (x, y), the upright
--- bitmap is sampled at u = u0 + x dux + y duy, v = v0 + x dvx + y dvy,
--- in pixel units with pixel i's centre at i (openui_clay.rotate). Pixel
--- centres are mapped: box pixel (x, y) is canvas point (box.x + x + 0.5,
--- box.y + y + 0.5), turned back into card-local units.
--- Returns { u0, v0, dux, dvx, duy, dvy }.
function G.sample_map(card, box, f)
  f = f or G.frame(card)
  local bx, by = G.bitmap_origin(card)
  local lx, ly = G.to_local(card, box.x + 0.5, box.y + 0.5, f)
  -- to_local is linear in (x, y): one step right is (c, -s), one step down (s, c).
  return { lx - bx - 0.5, ly - by - 0.5, f.c, -f.s, f.s, f.c }
end

--- Whether canvas point (x, y) is on the card's layout box grown by `tol`.
--- Returns the answer and the card-local point.
function G.hit_card(card, x, y, tol)
  tol = tol or 0
  local lx, ly = G.to_local(card, x, y)
  local on = lx >= -tol and ly >= -tol and lx <= (card.w or 0) + tol and ly <= (card.h or 0) + tol
  return on, lx, ly
end

--- Distance between two rects (0 when they touch or overlap).
function G.distance(a, b)
  local dx = max(0, max(b.x - (a.x + a.w), a.x - (b.x + b.w)))
  local dy = max(0, max(b.y - (a.y + a.h), a.y - (b.y + b.h)))
  return math.sqrt(dx * dx + dy * dy)
end

return G
