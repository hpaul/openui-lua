--[[
Bleed: how far a hand-drawn shape may reach outside its layout box.

  local B = require("eink.bleed")
  B.of(kind, o)        -- { l =, t =, r =, b = } whole px, an upper bound
  B.card(w, h)         -- the bleed of a card's frame (B.of("frame", ...))
  B.CARD_GAP           -- the gap between cards: at least twice the frame bleed
  B.nib(pen, taper)    -- px a stroke's pixels reach past its centre line
  B.rough(dx, dy, st)  -- px a rough stroke strays past its end points, per axis
  B.union(a, b)        -- the larger bleed per side
  B.paint(rect, bl)    -- the paint rect: rect grown by bleed bl

Kinds and the numbers in `o` (all optional; sizes in px as drawn):
  frame     hand.sketch      w, h; st = "frame"
  box       hand.box         w, h; st = "rule"
  blob      hand.blob        w, h; st = "mark", pen = 0 (a fill)
  line      hand.line        w, h (the end-to-end extent); st = "mark"
  underline hand.line        w; st = "mark"
  rule      hand.line        w, h; st = "rule"
  tick      hand.tick        s (its square)
  cross     hand.cross       s
  ring      hand.ellipse     rx, ry (the layout box is cx +- rx, cy +- ry)
  wave      hand.wave        w, amp (the layout box is y +- amp); pen = fine
  hatch     hand.hatch       w, h
  text      a line of text   size (px); a guess until P7 measures the fonts
Every kind also takes st (a style name or a T.style table), pen (nib px,
default T.pen.medium), taper (default true) and scale (default 1: a host
that paints a shape scaled by s passes s, and sizes as drawn).

Each value is the analytic bound of the formulas in adapters/eink/hand.lua,
rounded up (plan §17):
  - a rough stroke (hand.lua `stroke`) is a cubic Bezier whose four points
    are jittered by at most J = offset * roughness * gain * unit per axis,
    and whose two control points are also bowed by m, |m| <= bow * length
    across the line. The curve lies in the hull of its points, and the bow
    enters with the weight 3t(1-t) <= 0.75, so it strays at most
    J + 0.75 * bow * |d| past its end points on each axis (d the other axis'
    extent);
  - a frame (hand.sketch) pushes the outline out along its normals by
    amp * (0.7 sin + 0.3 sin) + bias + flick, bias <= 0.5 amp, flick <= 1.2
    amp in the last 8 % of each stroke. Both strokes end at the bottom right,
    so left and top get 1.5 amp and right and bottom 2.7 amp, unless the
    shape is so small or flat that a stroke's tail (the last 8 % plus the
    second stroke's OVER_SAMPLES) reaches round a corner to the top or left;
    a blob blends its tail back to its start, so it gets (1.5 + BLOB_FLICK)
    amp on every side;
  - a ring (hand.ellipse) scales its loop by at most 1 + 0.118 r and tilts it
    by at most 0.05 r radians;
  - a nib of `pen` px draws pixels w/2 + 0.5 px past the centre line, where w
    is the pen times the largest pressure swell (paint.lua P.stroke:
    0.82 + 0.36 = 1.18) when the stroke is tapered.
tests/bleed.lua measures 5,000 seeds of every kind at three scales and checks
the bound holds, and is not wasteful (MEASURED_SLACK).

Pure Lua: no globals, no host calls; bad numbers fall back to defaults, an
unknown kind gets DEFAULT on every side, and nothing raises.
]]

local T = require("eink.tokens")

local B = {}

local floor, ceil, max, min, sqrt, sin, abs = math.floor, math.ceil, math.max, math.min, math.sqrt, math.sin, math.abs

--- The largest pressure swell of a tapered stroke (hosts/koreader/paint.lua
--- P.stroke: pressure = 0.82 + 0.36 * (0.5 + 0.5 sin)).
B.PRESSURE_MAX = 1.18

--- The share of a frame stroke's points that get the lift flick (hand.lua
--- wobble_stroke: t > 0.92).
B.FLICK_TAIL = 0.08

--- A frame's second stroke stops up to this many outline samples short of
--- where the first one ended (hand.lua sketch: over = 2..6), and outline
--- samples are SAMPLE_PX apart (round_path), so on a small or flat shape a
--- stroke's tail, with its flick, can reach round the corner to the top.
B.OVER_SAMPLES = 6
B.SAMPLE_PX = 4

--- A blob blends its last tenth back onto its first point, which cancels
--- most of the flick: at most this share of amp is left of it.
B.BLOB_FLICK = 0.4

--- Bleed for a kind this module does not know: generous, so nothing ghosts.
B.DEFAULT = 16

--- Text overhang past the line box, as a share of the type size. A guess
--- until P7 measures each font slot with FreeType (plan §17 point 4, the
--- table adapters/eink/bleed_fonts.lua); a host may pass o.font = {l,t,r,b}.
B.TEXT_GUESS = { l = 0.08, t = 0.25, r = 0.2, b = 0.3 }

--- What P0 measured (§21, H6: 5,000 seeds, unit 3.125, px outside the
--- layout box, without the nib). For reference and for tests/bleed.lua.
B.MEASURED = {
  frame_card = { l = 6.5, t = 6.5, r = 10.7, b = 9.2 },
  frame_field = { l = 6.4, t = 6.6, r = 10.9, b = 9.5 },
  frame_checkbox = { l = 3.2, t = 3.2, r = 5.5, b = 3.3 },
  underline = { l = 5.0, t = 5.9, r = 5.0, b = 6.0 },
  rule = { l = 1.8, t = 1.8, r = 1.8, b = 1.8 },
  tick = { l = 0, t = 13.7, r = 10.7, b = 0 },
  cross = { l = 4.8, t = 4.8, r = 4.8, b = 4.8 },
  ring_word = { l = 8.7, t = 3.9, r = 5.4, b = 3.1 },
  ring_dot = { l = 0.7, t = 0.8, r = 0.4, b = 0.6 },
  wave = { l = 0, t = 2.0, r = 0, b = 2.0 },
  blob = { l = 1.3, t = 1.3, r = 1.3, b = 1.3 },
}

local DEFAULT_STYLE = {
  frame = "frame", box = "rule", blob = "mark", line = "mark", underline = "mark",
  rule = "rule", tick = "mark", cross = "mark", ring = "mark", hatch = "mark",
}

local function num(v, d)
  if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then return d end
  return v
end

local function pos(v, d)
  v = num(v, d)
  if v < 0 then return d end
  return v
end

local function style(st, kind)
  if type(st) == "table" then return st end
  if type(st) == "string" then return T.style(st) end
  return T.style(DEFAULT_STYLE[kind] or "mark")
end

local function sides(l, t, r, b)
  return { l = ceil(max(0, l) - 1e-9), t = ceil(max(0, t) - 1e-9), r = ceil(max(0, r) - 1e-9), b = ceil(max(0, b) - 1e-9) }
end

--- Px the pixels of a stroke reach past its centre line (see the header).
function B.nib(pen, taper)
  pen = pos(pen, T.pen.medium)
  if pen <= 0 then return 0 end
  local w = pen
  if taper ~= false then w = max(pen, floor(pen * B.PRESSURE_MAX + 0.5)) end
  return w / 2 + 0.5
end

-- hand.lua `stroke`: the jitter J and the bow per unit length, for a stroke
-- of length `len` in style st at scale s.
local function jitter(len, st, s)
  local unit = (st.unit or 1) * s
  local r = st.roughness or 1
  local lc = len / unit
  local gain
  if lc < 200 then gain = 1 elseif lc > 500 then gain = 0.4 else gain = -0.0016668 * lc + 1.233334 end
  local maxo = st.max_offset or 2
  local offset = maxo
  if offset * offset * 100 > lc * lc then offset = lc / 10 end
  local J = offset * r * gain * unit
  local bow = (st.bowing or 0) * maxo / 200 * r * gain
  return J, bow
end

--- How far a rough stroke with extents |dx|, |dy| strays past the box of its
--- end points: ex on the x axis, ey on the y axis.
function B.rough(dx, dy, st, s)
  st = style(st, "line")
  s = pos(s, 1)
  dx, dy = abs(num(dx, 0)), abs(num(dy, 0))
  local J, bow = jitter(sqrt(dx * dx + dy * dy), st, s)
  return J + 0.75 * bow * dy, J + 0.75 * bow * dx
end

-- Halved roughness for small shapes (hand.lua `sized`).
local function sized(st, w, h, s)
  if w * h < (st.small_w or 0) * s * (st.small_h or 0) * s then
    local c = {}
    for k, v in pairs(st) do c[k] = v end
    c.roughness = (st.roughness or 1) / 2
    return c
  end
  return st
end

local K = {}

function K.frame(o, st, s, n)
  local w, h = pos(o.w, 0), pos(o.h, 0)
  st = sized(st, w, h, s)
  local amp = (st.max_offset or 2) * (st.unit or 1) * s * (st.roughness or 1) * 0.7
  -- The tail of a stroke may reach the top (or the left) when the right (or
  -- bottom) side is shorter than the tail; corner radii are at most 1.3 r.
  local rmax = min(1.3 * pos(o.r, T.radius.m) * s, w / 2, h / 2)
  local tail = B.FLICK_TAIL * (w + h) + B.OVER_SAMPLES * B.SAMPLE_PX
  local lt_t = (tail >= h - 2 * rmax) and 2.7 or 1.5
  local lt_l = (tail >= w - 2 * rmax) and 2.7 or 1.5
  return sides(lt_l * amp + n, lt_t * amp + n, 2.7 * amp + n, 2.7 * amp + n)
end

function K.blob(o, st, s, n)
  local w, h = pos(o.w, 0), pos(o.h, 0)
  st = sized(st, w, h, s)
  local amp = (st.max_offset or 2) * (st.unit or 1) * s * (st.roughness or 1) * 0.35
  local e = (1.5 + B.BLOB_FLICK) * amp + n
  return sides(e, e, e, e)
end

function K.box(o, st, s, n)
  local w, h = pos(o.w, 0), pos(o.h, 0)
  st = sized(st, w, h, s)
  local ex_w, ey_w = B.rough(w, 0, st, s)   -- top and bottom
  local ex_h, ey_h = B.rough(0, h, st, s)   -- left and right
  local x, y = max(ex_w, ex_h) + n, max(ey_w, ey_h) + n
  return sides(x, y, x, y)
end

function K.line(o, st, s, n)
  local ex, ey = B.rough(pos(o.w, 0), pos(o.h, 0), st, s)
  return sides(ex + n, ey + n, ex + n, ey + n)
end
K.underline = K.line
K.rule = K.line

function K.cross(o, st, s, n)
  local z = pos(o.s, 42 * s)
  local ex, ey = B.rough(z, z, st, s)
  return sides(ex + n, ey + n, ex + n, ey + n)
end

function K.tick(o, st, s, n)
  local z = pos(o.s, 42 * s)
  -- The long leg: from the joint (x + 0.36..0.42 z, y + 0.9..0.98 z) to
  -- (x + 1.05..1.15 z, y - 0.12..0.22 z); the short leg from
  -- (x + 0.05 z, y + 0.5..0.58 z) to the joint. Bounds at the widest legs.
  local J2, bow2 = jitter(z * sqrt(0.79 * 0.79 + 1.2 * 1.2), st, s)
  local J1, bow1 = jitter(z * sqrt(0.37 * 0.37 + 0.48 * 0.48), st, s)
  local top = 0.22 * z + J2 + 0.75 * bow2 * 0.79 * z
  local right = 0.15 * z + J2 + 0.75 * bow2 * 1.2 * z
  local left = -0.05 * z + J1 + 0.75 * bow1 * 0.48 * z
  local bottom = max(-0.02 * z + J1 + 0.75 * bow1 * 0.37 * z, -0.02 * z + J2 + 0.75 * bow2 * 0.79 * z)
  return sides(max(0, left) + n, top + n, right + n, max(0, bottom) + n)
end

function K.ring(o, st, s, n)
  local rx, ry = pos(o.rx, 20 * s), pos(o.ry, 20 * s)
  st = sized(st, 2 * rx, 2 * ry, s)
  local r = st.roughness or 1
  local k = 1 + 0.118 * r
  local tilt = sin(min(0.05 * r, math.pi / 2))
  local x = k * (rx + ry * tilt) - rx
  local y = k * (ry + rx * tilt) - ry
  return sides(x + n, y + n, x + n, y + n)
end

function K.wave(o, _, _, n)
  local amp = pos(o.amp, 10)
  return sides(n, 0.2 * amp + n, n, 0.2 * amp + n)
end

function K.hatch(o, st, s, n)
  local w, h = pos(o.w, 0), pos(o.h, 0)
  local d = sqrt(w * w + h * h)
  local J, bow = jitter(d, st, s)
  local e = J + 0.75 * bow * d + n
  return sides(e, e, e, e)
end

function K.text(o, _, s, n)
  local size = pos(o.size, T.type.prose.size * s)
  local f = type(o.font) == "table" and o.font or B.TEXT_GUESS
  return sides(num(f.l, 0) * size, num(f.t, 0) * size, num(f.r, 0) * size, num(f.b, 0) * size)
end

--- The bleed of one shape (see the header). Returns the bleed and, for an
--- unknown kind, a second value "unknown".
function B.of(kind, o)
  o = type(o) == "table" and o or {}
  local f = K[kind]
  if not f then
    local d = B.DEFAULT
    return { l = d, t = d, r = d, b = d }, "unknown"
  end
  local s = pos(o.scale, 1)
  if s == 0 then s = 1 end
  local pen = o.pen
  if pen == nil then
    pen = (kind == "blob" and 0) or (kind == "wave" and T.pen.fine) or (kind == "text" and 0) or T.pen.medium
  end
  local n = B.nib(pos(pen, 0) * s, o.taper)
  return f(o, style(o.st, kind), s, n)
end

--- The bleed of a card's frame (a sketch with the frame style, medium pen).
function B.card(w, h, scale)
  return B.of("frame", { w = w or 600, h = h or 400, scale = scale })
end

--- Gap between cards: at least twice the largest card-frame bleed (plan
--- §17 point 3), and never under 48 px (the spacing token l).
B.CARD_GAP_MIN = 48
do
  local c = B.card(600, 400)
  B.CARD_GAP = max(B.CARD_GAP_MIN, 2 * max(c.l, c.t, c.r, c.b))
end

function B.union(a, b)
  if not a then return b end
  if not b then return a end
  return { l = max(a.l, b.l), t = max(a.t, b.t), r = max(a.r, b.r), b = max(a.b, b.b) }
end

function B.paint(rect, bl)
  return { x = rect.x - bl.l, y = rect.y - bl.t, w = rect.w + bl.l + bl.r, h = rect.h + bl.t + bl.b }
end

return B
