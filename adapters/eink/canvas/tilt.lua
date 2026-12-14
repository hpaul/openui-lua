--[[
The rotate handle of a selected card (plan §19, phase P9): a round knob on a
short stem above the card's top edge, turned with the card. One finger on
the knob turns the card about its centre (D3: one finger); the angle follows
the finger's direction from the centre, and snaps to upright within SNAP_DEG.

  local T = require("eink.canvas.tilt")
  T.knob(card, rot)          -- canvas point of the knob's centre (rot: default the card's)
  T.stem(card, rot)          -- canvas points of the stem's two ends (card edge, knob)
  T.hit(card, x, y, tol)     -- whether canvas point (x, y) is on the knob (HIT_R + tol)
  T.reach(card, rot)         -- canvas rect the knob and stem cover at angle rot
                             -- (default the card's own), for redraws and refreshes
  T.outline(card, rot, gap)  -- the four canvas corners of the card's paint rect,
                             -- grown by gap, turned by rot (default the card's own)
  T.start(card, x, y)        -- a turn begins at canvas point (x, y): its state, or
                             -- nil when the point is too close to the centre
  T.move(st, x, y)           -- the finger is at (x, y): the card's new angle
  T.snap(deg)                -- an angle normalized, 0 within SNAP_DEG
  T.locked(card)             -- true: the pen does not write on this card (it is tilted)

Angles are degrees, clockwise on screen (y grows downward), as the card's
`rot` (eink.canvas.geom). The user may turn a card to any angle; a model's
`rotate` hint is clamped to scene.LIMITS.rot_hint instead (plan §19).

Pure Lua 5.1 / LuaJIT / 5.4+: no globals, no host calls; nothing here raises.
]]

local G = require("eink.canvas.geom")

local T = {}

local pi = math.pi
local atan2 = math.atan2 or math.atan -- Lua 5.4+ has math.atan(y, x) only

T.GAP = 56        -- px from the paint rect's top edge to the knob's centre (card-local)
T.KNOB_R = 18     -- px: the knob's drawn radius (a ring)
T.DOT_R = 6       -- px: the dot in the ring
T.HIT_R = 56      -- px: a finger this close to the knob's centre takes it (about 4.7 mm at 300 ppi)
T.LINE_W = 4      -- px: the width of the stem and the knob's ring
T.SNAP_DEG = 3    -- degrees: an angle this close to upright becomes upright
T.MIN_R = 32      -- px: closer to the card's centre the finger's direction is noise

local num = G.num

-- The card with angle rot (a shallow copy for the geometry only).
local function at(card, rot)
  if rot == nil or rot == card.rot then return card end
  return { x = card.x, y = card.y, w = card.w, h = card.h, rot = rot, bleed = card.bleed }
end

-- Card-local points: the stem's foot (the paint rect's top edge, centred) and the knob.
local function local_points(card)
  local pr = G.paint_rect(card)
  local mx = (card.w or 0) / 2
  return mx, pr.y, mx, pr.y - T.GAP
end

function T.knob(card, rot)
  local c = at(card, rot)
  local _, _, kx, ky = local_points(c)
  return G.to_canvas(c, kx, ky)
end

function T.stem(card, rot)
  local c = at(card, rot)
  local fx, fy, kx, ky = local_points(c)
  local ax, ay = G.to_canvas(c, fx, fy)
  local bx, by = G.to_canvas(c, kx, ky)
  return ax, ay, bx, by
end

function T.hit(card, x, y, tol)
  x, y = num(x), num(y)
  if not x or not y then return false end
  local kx, ky = T.knob(card)
  local r = T.HIT_R + (num(tol) or 0)
  local dx, dy = x - kx, y - ky
  return dx * dx + dy * dy <= r * r
end

function T.reach(card, rot)
  local ax, ay, bx, by = T.stem(card, rot)
  local r = T.KNOB_R + T.LINE_W
  local x0, y0 = math.min(ax, bx - r), math.min(ay, by - r)
  local x1, y1 = math.max(ax, bx + r), math.max(ay, by + r)
  local pad = T.LINE_W
  return G.outward({ x = x0 - pad, y = y0 - pad, w = x1 - x0 + 2 * pad, h = y1 - y0 + 2 * pad })
end

function T.outline(card, rot, gap)
  local c = at(card, rot)
  return G.corners(c, G.inflate(G.paint_rect(c), gap or 0))
end

function T.snap(deg)
  deg = G.norm_deg(deg)
  if deg > -T.SNAP_DEG and deg < T.SNAP_DEG then return 0 end
  return deg
end

-- The direction of (x, y) from the card's centre, in degrees, or nil.
local function direction(cx, cy, x, y)
  local dx, dy = x - cx, y - cy
  if dx * dx + dy * dy < T.MIN_R * T.MIN_R then return nil end
  return atan2(dy, dx) * 180 / pi
end

function T.start(card, x, y)
  x, y = num(x), num(y)
  if not x or not y then return nil end
  local f = G.frame(card)
  local a = direction(f.cx, f.cy, x, y)
  if not a then return nil end
  local rot0 = G.norm_deg(card.rot or 0)
  return { id = card.id, cx = f.cx, cy = f.cy, a0 = a, rot0 = rot0, rot = rot0 }
end

function T.move(st, x, y)
  x, y = num(x), num(y)
  if not st or not x or not y then return st and st.rot or 0 end
  local a = direction(st.cx, st.cy, x, y)
  if a then st.rot = T.snap(st.rot0 + a - st.a0) end
  return st.rot
end

function T.locked(card)
  return G.tilted(card)
end

return T
