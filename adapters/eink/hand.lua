--[[
Seeded hand-drawn shapes for e-ink.

The line algorithm follows rough.js (MIT, https://github.com/rough-stuff/rough,
described in https://shihn.ca/posts/2020/roughjs-algorithms): a line is a
cubic curve whose ends and control points are jittered, with a slight bow
across its length, and frames draw each line twice.

Every function returns a list of polylines. A polyline is a flat array
{ x1, y1, x2, y2, ... } in device pixels. The same seed always gives the same
points, so redrawing a shape changes no pixels (no extra e-ink ghosting).

Pure Lua: no host calls, no globals, no bit operations. Runs unchanged on
Lua 5.1, LuaJIT and Lua 5.4+.
]]

local M = {}

local sqrt, sin, cos, pi = math.sqrt, math.sin, math.cos, math.pi
local floor, max, min, rad = math.floor, math.max, math.min, math.rad

local MOD = 2147483647 -- 2^31 - 1, the Park-Miller modulus

--- A seed from a string key, for example "trip/frame/0".
--- Products stay below 2^53, so the result is exact in every Lua.
function M.seed(key)
  local h = 7
  for i = 1, #key do
    h = (h * 31 + key:byte(i)) % MOD
  end
  if h == 0 then h = 1 end
  return h
end

--- A random function from a seed: Park-Miller "minimal standard" generator.
--- Returns numbers in [0, 1).
function M.rng(seed)
  local s = floor(seed) % MOD
  if s == 0 then s = MOD - 1 end
  return function()
    s = (s * 16807) % MOD
    return (s - 1) / (MOD - 1)
  end
end

--- Appends a sampled cubic Bezier curve to `out`.
local function bezier(out, x0, y0, x1, y1, x2, y2, x3, y3, n)
  for i = 0, n do
    local t = i / n
    local u = 1 - t
    local a, b, c, d = u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t
    out[#out + 1] = a * x0 + b * x1 + c * x2 + d * x3
    out[#out + 1] = a * y0 + b * y1 + c * y2 + d * y3
  end
end

--- One rough stroke from (x1, y1) to (x2, y2). `overlay` is the second,
--- calmer stroke of a double line. `fix1` and `fix2` keep an end exact, so
--- strokes of one mark (a tick) stay joined.
local function stroke(x1, y1, x2, y2, st, rnd, overlay, fix1, fix2)
  local unit = st.unit or 1
  local r = st.roughness or 1
  local dx, dy = x2 - x1, y2 - y1
  local len = sqrt(dx * dx + dy * dy)
  local lc = len / unit
  local gain
  if lc < 200 then
    gain = 1
  elseif lc > 500 then
    gain = 0.4
  else
    gain = -0.0016668 * lc + 1.233334
  end
  local maxo = st.max_offset or 2
  local offset = maxo
  if offset * offset * 100 > lc * lc then offset = lc / 10 end
  if overlay then offset = offset / 2 end
  local k = r * gain * unit
  local function j() return (rnd() * 2 - 1) * offset * k end
  local bow = (st.bowing or 0) * maxo / 200 * r * gain
  local mx = (rnd() * 2 - 1) * bow * dy
  local my = (rnd() * 2 - 1) * bow * -dx
  local d = 0.2 + rnd() * 0.2
  local sx, sy = x1 + j(), y1 + j()
  if fix1 then sx, sy = x1, y1 end
  local c1x, c1y = mx + x1 + dx * d + j(), my + y1 + dy * d + j()
  local c2x, c2y = mx + x1 + 2 * dx * d + j(), my + y1 + 2 * dy * d + j()
  local ex, ey = x2 + j(), y2 + j()
  if fix2 then ex, ey = x2, y2 end
  local out = {}
  bezier(out, sx, sy, c1x, c1y, c2x, c2y, ex, ey, max(4, floor(len / 6)))
  return out
end

--- Halves the roughness of small shapes, as Excalidraw does. `s` (default
--- 1) is the scale the shape is drawn at (eink.bleed bounds scaled shapes).
local function sized(st, w, h, s)
  s = s or 1
  if w * h < (st.small_w or 0) * s * (st.small_h or 0) * s then
    local c = {}
    for k, v in pairs(st) do c[k] = v end
    c.roughness = (st.roughness or 1) / 2
    return c
  end
  return st
end
M.sized = sized

local function line_into(out, x1, y1, x2, y2, st, rnd)
  out[#out + 1] = stroke(x1, y1, x2, y2, st, rnd, false)
  if (st.strokes or 1) > 1 then
    out[#out + 1] = stroke(x1, y1, x2, y2, st, rnd, true)
  end
end

--- A rough line.
function M.line(x1, y1, x2, y2, st, seed)
  local out = {}
  line_into(out, x1, y1, x2, y2, st, M.rng(seed))
  return out
end

--- A rough rectangle: four rough lines.
function M.box(x, y, w, h, st, seed)
  st = sized(st, w, h)
  local rnd = M.rng(seed)
  local out = {}
  line_into(out, x, y, x + w, y, st, rnd)
  line_into(out, x + w, y, x + w, y + h, st, rnd)
  line_into(out, x + w, y + h, x, y + h, st, rnd)
  line_into(out, x, y + h, x, y, st, rnd)
  return out
end

--- The ideal outline of a rounded rectangle, clockwise from the top edge,
--- sampled every ~4 px, with each point's outward normal. Each corner gets
--- its own radius. Returns px, py, nx, ny and the index where each corner's
--- arc starts (tr, br, bl, tl) and how many points an arc has.
local function round_path(x, y, w, h, radii)
  local px, py, nx, ny = {}, {}, {}, {}
  local marks = {}
  local function add(ax, ay, ux, uy)
    local i = #px + 1
    px[i], py[i], nx[i], ny[i] = ax, ay, ux, uy
  end
  local function side(x1, y1, x2, y2, ux, uy)
    local n = max(1, floor(sqrt((x2 - x1) ^ 2 + (y2 - y1) ^ 2) / 4))
    for i = 0, n - 1 do
      local t = i / n
      add(x1 + (x2 - x1) * t, y1 + (y2 - y1) * t, ux, uy)
    end
  end
  local function arc(name, cx, cy, r, a0)
    marks[name] = #px + 1
    local n = max(2, floor(r * pi / 2 / 4))
    marks[name .. "_n"] = n
    for i = 0, n - 1 do
      local a = a0 + pi / 2 * i / n
      add(cx + r * cos(a), cy + r * sin(a), cos(a), sin(a))
    end
  end
  local rtl, rtr, rbr, rbl = radii[1], radii[2], radii[3], radii[4]
  side(x + rtl, y, x + w - rtr, y, 0, -1)
  arc("tr", x + w - rtr, y + rtr, rtr, -pi / 2)
  side(x + w, y + rtr, x + w, y + h - rbr, 1, 0)
  arc("br", x + w - rbr, y + h - rbr, rbr, 0)
  side(x + w - rbr, y + h, x + rbl, y + h, 0, 1)
  arc("bl", x + rbl, y + h - rbl, rbl, pi / 2)
  side(x, y + h - rbl, x, y + rtl, -1, 0)
  arc("tl", x + rtl, y + rtl, rtl, pi)
  return px, py, nx, ny, marks
end

local function corner_radii(r, w, h, rnd)
  local radii = {}
  for i = 1, 4 do radii[i] = min(r * (0.6 + rnd() * 0.7), w / 2, h / 2) end
  return radii
end

--- One pen stroke along outline points `idx` (a list of indices), pushed
--- out along the normals by a slow wobble: about one bow per stroke plus a
--- faster ripple, and a small flick at the end where the pen lifts.
local function wobble_stroke(px, py, nx, ny, idx, amp, rnd)
  local p1, p2 = rnd() * 2 * pi, rnd() * 2 * pi
  local f1, f2 = 0.6 + rnd() * 0.8, 2.5 + rnd() * 1.5
  local bias = (rnd() * 2 - 1) * amp * 0.5
  local flick = (rnd() * 2 - 1) * amp * 1.2
  local n = #idx
  local pts = {}
  for i = 1, n do
    local j = idx[i]
    local t = (i - 1) / max(1, n - 1)
    local d = amp * (0.7 * sin(2 * pi * f1 * t + p1) + 0.3 * sin(2 * pi * f2 * t + p2)) + bias
    if t > 0.92 then d = d + flick * (t - 0.92) / 0.08 end
    pts[#pts + 1] = px[j] + nx[j] * d
    pts[#pts + 1] = py[j] + ny[j] * d
  end
  return pts
end

--- A hand-drawn box, the way people draw one: two strokes that both start
--- at the top-left corner. The first goes along the top and down the right
--- side; the second goes down the left side and along the bottom, and runs
--- a little past where the first one ended. Corners get uneven radii.
--- Pair it with a tapered pen (thin where the pen lands and lifts).
function M.sketch(x, y, w, h, r, st, seed)
  st = sized(st, w, h)
  local rnd = M.rng(seed)
  local px, py, nx, ny, m = round_path(x, y, w, h, corner_radii(r, w, h, rnd))
  local n = #px
  local amp = (st.max_offset or 2) * (st.unit or 1) * (st.roughness or 1) * 0.7
  local split = m.br + floor(m.br_n * (0.3 + rnd() * 0.4))
  local over = 2 + floor(rnd() * 5)
  local a, b = {}, {}
  for j = m.tl, n do a[#a + 1] = j end
  for j = 1, split do a[#a + 1] = j end
  for j = m.tl + floor(rnd() * 2), split - over, -1 do b[#b + 1] = j end
  return { wobble_stroke(px, py, nx, ny, a, amp, rnd), wobble_stroke(px, py, nx, ny, b, amp, rnd) }
end

--- A closed, gently wobbling rounded shape to fill: a hand-inked blob.
function M.blob(x, y, w, h, r, st, seed)
  st = sized(st, w, h)
  local rnd = M.rng(seed)
  local px, py, nx, ny = round_path(x, y, w, h, corner_radii(r, w, h, rnd))
  local amp = (st.max_offset or 2) * (st.unit or 1) * (st.roughness or 1) * 0.35
  local idx = {}
  for j = 1, #px do idx[j] = j end
  local pts = wobble_stroke(px, py, nx, ny, idx, amp, rnd)
  -- Close the loop smoothly: blend the last tenth back onto the first point.
  local count = #pts / 2
  local tail = max(1, floor(count / 10))
  for i = count - tail + 1, count do
    local t = (i - (count - tail)) / tail
    pts[2 * i - 1] = pts[2 * i - 1] * (1 - t) + pts[1] * t
    pts[2 * i] = pts[2 * i] * (1 - t) + pts[2] * t
  end
  return { pts }
end

--- A hand circling something: one loop that starts near the top left,
--- goes round once and ends a little past its start, spiralling outward so
--- the ends do not meet. The loop is slightly tilted and egg-shaped, and
--- boxier when it is wide (a superellipse), as a hand circles a phrase.
--- `rx` and `ry` are the half-sizes of the loop.
function M.ellipse(cx, cy, rx, ry, st, seed)
  st = sized(st, 2 * rx, 2 * ry)
  local rnd = M.rng(seed)
  local r = st.roughness or 1
  local aspect = rx / math.max(1, ry)
  local n = 2 + math.min(1.0, math.max(0, (aspect - 1) * 0.3)) -- 2 = ellipse, higher = boxier
  local tilt = (rnd() * 2 - 1) * 0.05 * r
  local ct, stl = cos(tilt), sin(tilt)
  local start = pi * (1.15 + rnd() * 0.25) -- top left, in screen coordinates
  local sweep = 2 * pi + 0.35 + rnd() * 0.3
  local egg, p1 = (0.025 + rnd() * 0.03) * r, rnd() * 2 * pi
  local ripple, p2 = (0.008 + rnd() * 0.01) * r, rnd() * 2 * pi
  local grow = (0.05 + rnd() * 0.04) * r -- how far the end lies outside the start
  local count = max(32, floor(2 * pi * sqrt((rx * rx + ry * ry) / 2) / 5))
  local e = 2 / n
  local pts = {}
  for i = 0, count do
    local t = i / count
    local a = start + sweep * t
    local c, s = cos(a), sin(a)
    local ux = (c < 0 and -1 or 1) * math.abs(c) ^ e
    local uy = (s < 0 and -1 or 1) * math.abs(s) ^ e
    local k = (1 - grow / 2) + grow * t + egg * sin(a + p1) + ripple * sin(3 * a + p2)
    local x, y = rx * ux * k, ry * uy * k
    pts[#pts + 1] = cx + x * ct - y * stl
    pts[#pts + 1] = cy + x * stl + y * ct
  end
  return { pts }
end

--- A tick in a square of side `s` at (x, y). The long stroke overshoots
--- the square a little, as a quick hand tick does.
function M.tick(x, y, s, st, seed)
  local rnd = M.rng(seed)
  local jx, jy = x + s * (0.36 + rnd() * 0.06), y + s * (0.9 + rnd() * 0.08)
  return {
    stroke(x + s * 0.05, y + s * (0.5 + rnd() * 0.08), jx, jy, st, rnd, false, false, true),
    stroke(jx, jy, x + s * (1.05 + rnd() * 0.1), y - s * (0.12 + rnd() * 0.1), st, rnd, false, true, false),
  }
end

--- A cross in a square of side `s` at (x, y).
function M.cross(x, y, s, st, seed)
  local rnd = M.rng(seed)
  return {
    stroke(x, y, x + s, y + s, st, rnd, false),
    stroke(x + s, y, x, y + s, st, rnd, false),
  }
end

--- An exclamation mark in a box of height `s` at (x, y): a stroke and a dot.
function M.bang(x, y, s, st, seed)
  local rnd = M.rng(seed)
  local cx = x + s * 0.2
  local dot = {}
  for i = 0, 8 do
    local a = i / 8 * 2 * pi
    dot[#dot + 1] = cx + s * 0.05 * cos(a)
    dot[#dot + 1] = y + s * 0.95 + s * 0.05 * sin(a)
  end
  return { stroke(cx, y, cx, y + s * 0.7, st, rnd, false), dot }
end

--- Parallel rough lines inside a rectangle, at `angle` degrees, `gap` apart.
function M.hatch(x, y, w, h, gap, angle, st, seed)
  local rnd = M.rng(seed)
  local a = rad(angle)
  local ux, uy = cos(a), sin(a) -- along the lines
  local nx, ny = -uy, ux -- across the lines
  local lo, hi
  for _, p in ipairs({ { x, y }, { x + w, y }, { x, y + h }, { x + w, y + h } }) do
    local d = p[1] * nx + p[2] * ny
    lo = lo and min(lo, d) or d
    hi = hi and max(hi, d) or d
  end
  local out = {}
  local d = lo + gap / 2
  while d < hi do
    -- The line p(t) = n*d + u*t, clipped to the rectangle.
    local px, py = nx * d, ny * d
    local t0, t1 = -1e9, 1e9
    local ok = true
    for _, c in ipairs({ { ux, px, x, x + w }, { uy, py, y, y + h } }) do
      local du, p0, a0, a1 = c[1], c[2], c[3], c[4]
      if du == 0 then
        if p0 < a0 or p0 > a1 then ok = false end
      else
        local ta, tb = (a0 - p0) / du, (a1 - p0) / du
        if ta > tb then ta, tb = tb, ta end
        t0, t1 = max(t0, ta), min(t1, tb)
      end
    end
    if ok and t1 - t0 > 2 then
      out[#out + 1] = stroke(px + ux * t0, py + uy * t0, px + ux * t1, py + uy * t1, st, rnd, false)
    end
    d = d + gap
  end
  return out
end

--- The "still writing" pen mark: a cursive scribble of loops in the box
--- (x, y, w, h), drawn up to `step` of `steps`. Each step shows a longer
--- part of the same scribble, so the mark seems to be written live.
function M.scribble(x, y, w, h, step, steps, seed)
  local rnd = M.rng(seed)
  local loops = 4
  local a = w / (2 * pi * loops + 2)
  local b = min(h * 0.42, a * 1.7)
  local amp = {}
  for i = 1, loops + 1 do amp[i] = 0.85 + rnd() * 0.3 end
  local upto = 2 * pi * loops * max(0, min(1, step / steps))
  local pts = {}
  local n = max(2, floor(upto / 0.15))
  for i = 0, n do
    local th = upto * i / n
    local k = amp[floor(th / (2 * pi)) + 1] or 1
    pts[#pts + 1] = x + a * (th + 1) - b * k * sin(th)
    pts[#pts + 1] = y + h * 0.6 - b * k * (1 - cos(th)) * 0.9
  end
  return { pts }
end

--- A loose pencil wave of length `w` along y = `y`, about `amp` high: the
--- squiggle a person draws for "text goes here" before writing it.
function M.wave(x, y, w, amp, seed)
  local rnd = M.rng(seed)
  local phase = rnd() * 2 * pi
  local n = max(2, floor(w / max(1, amp * 0.8)))
  local pts = {}
  for i = 0, n do
    local px = x + w * i / n
    pts[#pts + 1] = px
    pts[#pts + 1] = y + amp * (0.8 + rnd() * 0.4) * sin(phase + (px - x) / max(1, amp) * 0.9)
  end
  return pts
end

return M
