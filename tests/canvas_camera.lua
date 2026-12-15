-- Checks for the canvas camera and geometry (adapters/eink/canvas/camera.lua,
-- geom.lua): screen <-> canvas round trips at scale 1 and at other scales
-- (D10: zoom-ready), rect transforms that cover, clamping, 16 px alignment,
-- and card transforms with tilt (plan §19): round trips, paint boxes and hit
-- tests on rotated cards against a brute-force polygon test.
--
-- Usage: luajit tests/canvas_camera.lua   or   lua tests/canvas_camera.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
local C = require("eink.canvas.camera")
local G = require("eink.canvas.geom")

local S = L.suite("canvas_camera")
local ok = S.ok
local abs, floor = math.abs, math.floor

-- Screen <-> canvas ----------------------------------------------------------

do
  local r = L.rng(11)
  local bad = 0
  for _ = 1, 10000 do
    local cam = C.new{ x = r.int(-100000, 100000), y = r.int(-100000, 100000), w = 1264, h = 1600,
      ox = r.int(0, 64), oy = r.int(0, 80) }
    local x, y = r.int(-200000, 200000), r.int(-200000, 200000)
    local sx, sy = C.to_screen(cam, x, y)
    local bx, by = C.to_canvas(cam, sx, sy)
    if bx ~= x or by ~= y or sx ~= floor(sx) or sy ~= floor(sy) then bad = bad + 1 end
  end
  ok("scale 1: round trip exact on integers (10,000 points)", bad == 0, bad)
end

do
  local r = L.rng(12)
  local exact_bad, near_bad = 0, 0
  for _, s in ipairs({ 0.25, 0.5, 2, 4 }) do
    for _ = 1, 2000 do
      local cam = C.new{ x = r.int(-1e5, 1e5), y = r.int(-1e5, 1e5), scale = s, w = 1264, h = 1600, ox = 0, oy = 64 }
      local x, y = r.int(-1e5, 1e5), r.int(-1e5, 1e5)
      local bx, by = C.to_canvas(cam, C.to_screen(cam, x, y))
      if bx ~= x or by ~= y then exact_bad = exact_bad + 1 end
    end
  end
  for _, s in ipairs({ 0.75, 1.5, 3, 0.3 }) do
    for _ = 1, 2000 do
      local cam = C.new{ x = r.num(-1e5, 1e5), y = r.num(-1e5, 1e5), scale = s, w = 1264, h = 1600 }
      local x, y = r.num(-1e5, 1e5), r.num(-1e5, 1e5)
      local bx, by = C.to_canvas(cam, C.to_screen(cam, x, y))
      if abs(bx - x) > 1e-6 or abs(by - y) > 1e-6 then near_bad = near_bad + 1 end
    end
  end
  ok("powers-of-two scales: round trip exact", exact_bad == 0, exact_bad)
  ok("other scales: round trip within 1e-6", near_bad == 0, near_bad)
end

do -- rect_to_screen covers the exact image and adds less than a pixel per side
  local r = L.rng(13)
  local bad = 0
  for _ = 1, 5000 do
    local s = r.pick({ 1, 0.5, 2, 0.75, 1.5, 3 })
    local cam = C.new{ x = r.num(-5000, 5000), y = r.num(-5000, 5000), scale = s, w = 1264, h = 1600, ox = 16, oy = 48 }
    local rect = { x = r.num(-6000, 6000), y = r.num(-6000, 6000), w = r.num(0, 900), h = r.num(0, 900) }
    local sr = C.rect_to_screen(cam, rect)
    local x0, y0 = C.to_screen(cam, rect.x, rect.y)
    local x1, y1 = C.to_screen(cam, rect.x + rect.w, rect.y + rect.h)
    if sr.x > x0 or sr.y > y0 or sr.x + sr.w < x1 or sr.y + sr.h < y1 then bad = bad + 1 end
    if x0 - sr.x >= 1 or y0 - sr.y >= 1 or sr.x + sr.w - x1 >= 1 or sr.y + sr.h - y1 >= 1 then bad = bad + 1 end
    local back = C.rect_to_canvas(cam, { x = x0, y = y0, w = x1 - x0, h = y1 - y0 })
    if abs(back.x - rect.x) > 1e-6 or abs(back.w - rect.w) > 1e-6 then bad = bad + 1 end
  end
  ok("rect transforms cover, round outward by < 1 px, and invert", bad == 0, bad)
end

do -- view, pan
  local cam = C.new{ x = 100, y = -50, w = 1264, h = 1600 }
  local v = C.view(cam)
  ok("view at scale 1", v.x == 100 and v.y == -50 and v.w == 1264 and v.h == 1600)
  C.pan(cam, 30, -40)
  ok("finger right shows canvas further left", cam.x == 70 and cam.y == -10)
  C.pan(cam, -30, 40)
  ok("pan and back is exact", cam.x == 100 and cam.y == -50)
  local z = C.new{ x = 0, y = 0, w = 1264, h = 1600, scale = 2 }
  C.pan(z, 100, 0)
  ok("scale 2: a 100 px pan moves the view by 50 canvas units", z.x == -50)
  ok("scale 2: the view is half as big", C.view(z).w == 632)
end

do -- clamp keeps some of the content in view
  local r = L.rng(14)
  local bad = 0
  for _ = 1, 3000 do
    local s = r.pick({ 1, 0.5, 2 })
    local cam = C.new{ x = r.num(-1e6, 1e6), y = r.num(-1e6, 1e6), w = 1264, h = 1600, scale = s }
    local b = { x = r.num(-5000, 5000), y = r.num(-5000, 5000), w = r.num(1, 8000), h = r.num(1, 8000) }
    C.clamp(cam, b)
    local v = C.view(cam)
    local ox = math.min(v.x + v.w, b.x + b.w) - math.max(v.x, b.x)
    local oy = math.min(v.y + v.h, b.y + b.h) - math.max(v.y, b.y)
    local need_x = math.min(b.w, (1 - C.PAST) * v.w) - 1e-6
    local need_y = math.min(b.h, (1 - C.PAST) * v.h) - 1e-6
    if ox < need_x or oy < need_y then bad = bad + 1 end
  end
  ok("clamp leaves at least 30 % of a view of content in view", bad == 0, bad)
  local cam = C.new{ x = 5, y = 7, w = 100, h = 100 }
  C.clamp(cam, nil)
  ok("clamp with no content changes nothing", cam.x == 5 and cam.y == 7)
end

do -- look_at
  local cam = C.new{ x = 0, y = 0, w = 1264, h = 1600 }
  C.look_at(cam, { x = 1000, y = 2000, w = 400, h = 300 })
  local v = C.view(cam)
  ok("look_at centres the rect", v.x + v.w / 2 == 1200 and v.y + v.h / 2 == 2150)
  ok("look_at at scale 1 keeps whole units", cam.x == floor(cam.x) and cam.y == floor(cam.y))
end

do -- 16 px alignment of refresh rects
  local r = L.rng(15)
  local bad, big = 0, 0
  for _ = 1, 5000 do
    local cam = C.new{ x = r.int(-3000, 3000), y = r.int(-3000, 3000), w = 1264, h = 1600, ox = 0, oy = 80,
      scale = r.pick({ 1, 1, 1, 0.5, 2 }) }
    local rect = { x = r.num(-4000, 4000), y = r.num(-4000, 4000), w = r.num(0, 700), h = r.num(0, 700) }
    local a = C.refresh_rect(cam, rect, 16)
    local s = C.rect_to_screen(cam, rect)
    local clip = G.intersect(s, C.screen_view(cam))
    if (a == nil) ~= (clip == nil) then bad = bad + 1 end
    if a and clip then
      if a.x % 16 ~= 0 or a.y % 16 ~= 0 or a.w % 16 ~= 0 or a.h % 16 ~= 0 then bad = bad + 1 end
      if not G.inside(clip, a) then bad = bad + 1 end
      if a.w > clip.w + 30 or a.h > clip.h + 30 then big = big + 1 end
      if not G.inside(a, C.screen_view(cam)) then bad = bad + 1 end
    end
  end
  ok("refresh rects: aligned to 16, cover the rect, inside the view", bad == 0, bad)
  ok("refresh rects: never more than 30 px larger per axis", big == 0, big)
end

do -- encode / decode and junk
  local cam = C.new{ x = 12, y = -34, scale = 1, w = 1264, h = 1600 }
  local back = C.decode(C.encode(cam), 1264, 1600)
  ok("camera encode/decode round trip", back.x == 12 and back.y == -34 and back.scale == 1)
  local raised = 0
  for _, j in ipairs(L.JUNK) do
    local good = pcall(function()
      local c = C.new{ x = j, y = j, scale = j, w = j, h = j, ox = j, oy = j }
      C.pan(c, j, j)
      C.decode({ x = j, scale = j })
      C.decode(j)
      if not (c.scale > 0 and c.x == c.x and c.w >= 1) then error("bad camera") end
    end)
    if not good then raised = raised + 1 end
  end
  ok("junk camera input never raises and gives a usable camera", raised == 0, raised)
  ok("scale is clamped", C.new{ scale = 1000 }.scale == C.LIMITS.scale.max and C.new{ scale = -2 }.scale == 1)
end

-- Card transforms (§19) -------------------------------------------------------

local function card(x, y, w, h, rot, bl)
  return { x = x, y = y, w = w, h = h, rot = rot or 0, bleed = bl or { l = 13, t = 13, r = 13, b = 13 } }
end

do
  local r = L.rng(21)
  local bad = 0
  for _ = 1, 5000 do
    local c = card(r.num(-5e4, 5e4), r.num(-5e4, 5e4), r.num(1, 1200), r.num(1, 2000), r.num(-180, 180))
    local lx, ly = r.num(-50, c.w + 50), r.num(-50, c.h + 50)
    local x, y = G.to_canvas(c, lx, ly)
    local bx, by = G.to_local(c, x, y)
    if abs(bx - lx) > 1e-6 or abs(by - ly) > 1e-6 then bad = bad + 1 end
  end
  ok("tilted card: local -> canvas -> local round trip", bad == 0, bad)
  local c = card(100, 200, 600, 400, 0)
  local x, y = G.to_canvas(c, 7, 9)
  ok("upright card: local + top left, exact", x == 107 and y == 209)
  local c90 = card(0, 0, 600, 400, 90)
  local tx, ty = G.to_canvas(c90, 0, 0)
  ok("90 degrees turns the top left corner clockwise on screen", abs(tx - 500) < 1e-9 and abs(ty - (-100)) < 1e-9, tx .. "," .. ty)
end

do -- paint box holds the rotated paint rect's corners, upright paint box exact
  local up = card(10, 20, 600, 400, 0, { l = 8, t = 9, r = 13, b = 11 })
  local pb = G.paint_box(up)
  ok("upright paint box = layout box + bleed", pb.x == 2 and pb.y == 11 and pb.w == 621 and pb.h == 420)
  local r = L.rng(22)
  local bad = 0
  for _ = 1, 5000 do
    local c = card(r.num(-1e4, 1e4), r.num(-1e4, 1e4), r.num(1, 1200), r.num(1, 1600), r.num(-180, 180),
      { l = r.int(0, 20), t = r.int(0, 20), r = r.int(0, 20), b = r.int(0, 20) })
    local b = G.paint_box(c)
    local pr = G.paint_rect(c)
    local inner = G.tilted(c) and G.inflate(b, -G.ROT_PAD) or b
    for _, p in ipairs({ { pr.x, pr.y }, { pr.x + pr.w, pr.y }, { pr.x, pr.y + pr.h }, { pr.x + pr.w, pr.y + pr.h } }) do
      local x, y = G.to_canvas(c, p[1], p[2])
      if x < inner.x - 1e-6 or y < inner.y - 1e-6 or x > inner.x + inner.w + 1e-6 or y > inner.y + inner.h + 1e-6 then
        bad = bad + 1
      end
    end
    if b.x ~= floor(b.x) or b.w ~= floor(b.w) then bad = bad + 1 end
  end
  ok("tilted paint box holds the rotated paint rect, padded, whole units", bad == 0, bad)
  ok("norm_deg", G.norm_deg(370) == 10 and G.norm_deg(-190) == 170 and G.norm_deg(180) == 180
    and G.norm_deg(-180) == 180 and G.norm_deg(0 / 0) == 0)
end

do -- hit test on tilted cards against a brute-force polygon test
  local function inside_poly(c, x, y, tol)
    -- The four corners of the layout box grown by tol, then a point-in-convex test.
    local pts = {}
    for _, p in ipairs({ { -tol, -tol }, { c.w + tol, -tol }, { c.w + tol, c.h + tol }, { -tol, c.h + tol } }) do
      local px, py = G.to_canvas(c, p[1], p[2])
      pts[#pts + 1] = { px, py }
    end
    local sign = 0
    for i = 1, 4 do
      local a, b = pts[i], pts[i % 4 + 1]
      local cr = (b[1] - a[1]) * (y - a[2]) - (b[2] - a[2]) * (x - a[1])
      if abs(cr) > 1e-6 then
        local s = cr > 0 and 1 or -1
        if sign == 0 then sign = s elseif s ~= sign then return false end
      end
    end
    return true
  end
  local r = L.rng(23)
  local bad, tested = 0, 0
  for _ = 1, 400 do
    local c = card(r.num(-2000, 2000), r.num(-2000, 2000), r.num(50, 900), r.num(50, 900), r.num(-180, 180))
    local tol = r.pick({ 0, 6, 12 })
    local pb = G.paint_box(c)
    for _ = 1, 50 do
      local x, y = r.num(pb.x - 40, pb.x + pb.w + 40), r.num(pb.y - 40, pb.y + pb.h + 40)
      local want = inside_poly(c, x, y, tol)
      local got = G.hit_card(c, x, y, tol)
      -- Skip points within 1e-4 of an edge, where float rounding may go either way.
      local lx, ly = G.to_local(c, x, y)
      local edge = math.min(abs(lx + tol), abs(ly + tol), abs(lx - c.w - tol), abs(ly - c.h - tol)) < 1e-4
      if not edge then
        tested = tested + 1
        if want ~= got then bad = bad + 1 end
      end
    end
  end
  ok("hit test on tilted cards equals the polygon test (" .. tested .. " points)", bad == 0, bad)
end

do -- rects
  ok("union with nil", G.union(nil, { x = 1, y = 2, w = 3, h = 4 }).w == 3)
  -- hull: like union, but a rect of no width (a vertical stroke's box) still counts.
  local line = { x = 10, y = 0, w = 0, h = 50 }
  local h = G.hull(line, { x = 0, y = 60, w = 5, h = 5 })
  ok("hull keeps a rect of no width", h.x == 0 and h.y == 0 and h.w == 10 and h.h == 65)
  local hc = G.hull(nil, line)
  ok("hull with nil: a copy", hc ~= line and hc.x == 10 and hc.w == 0 and hc.h == 50 and G.hull(nil, nil) == nil)
  ok("intersect disjoint", G.intersect({ x = 0, y = 0, w = 10, h = 10 }, { x = 10, y = 0, w = 5, h = 5 }) == nil)
  ok("overlaps with gap", G.overlaps({ x = 0, y = 0, w = 10, h = 10 }, { x = 14, y = 0, w = 5, h = 5 }, 5)
    and not G.overlaps({ x = 0, y = 0, w = 10, h = 10 }, { x = 15, y = 0, w = 5, h = 5 }, 5))
  local a = G.align({ x = 17, y = 31, w = 1, h = 2 }, 16)
  ok("align rounds outward", a.x == 16 and a.y == 16 and a.w == 16 and a.h == 32)
  ok("rect refuses NaN", G.rect(0 / 0, 0, 1, 1) == nil and G.rect(0, 0, -1, 1) == nil)
end

S.done()
