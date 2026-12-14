-- Checks for the bleed bounds (adapters/eink/bleed.lua) against the shapes
-- adapters/eink/hand.lua really draws: for every kind, 5,000 seeds x 3 scales,
-- the furthest pixel outside the layout box (with the nib's reach, as
-- hosts/koreader/paint.lua draws it) stays within the bound, and the bound is
-- not wasteful (SLACK). Then the raster property for tilted cards (plan §19):
-- every pixel a rotated card's frame can set, bilinear spread included, lies
-- inside the card's paint box.
--
-- Usage: luajit tests/bleed.lua   or   lua tests/bleed.lua
-- SEEDS=<n> changes the seed count (default 5000).

local function script_dir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return path:match("^(.*)/[^/]*$") or "."
end
package.path = script_dir() .. "/?.lua;" .. package.path

local L = require("canvas_lib")
local B = require("eink.bleed")
local hand = require("eink.hand")
local T = require("eink.tokens")
local G = require("eink.canvas.geom")

local S = L.suite("bleed")
local ok = S.ok
local max, floor = math.max, math.floor

local SEEDS = tonumber(os.getenv("SEEDS") or "") or 5000
local SCALES = { 1, 0.75, 1.5 }

--- Most a bound may exceed the measured maximum (max over sides, px). The
--- plan asks for 2 px. Looser, with the reason: a ring's largest scale and
--- its widest point never coincide; a tick's and a slanted line's per-axis
--- bounds take each axis at its worst; a hatch line's length is bounded by
--- the diagonal.
local SLACK = { default = 2, ring = 7, tick = 3, line = 3, hatch = 6 }

-- A style scaled by s, as a host painting at scale s would use.
local function scaled(name, s)
  local st = T.style(name)
  local c = {}
  for k, v in pairs(st) do c[k] = v end
  c.unit = st.unit * s
  c.small_w = st.small_w * s
  c.small_h = st.small_h * s
  return c
end

-- Furthest distance outside box (x, y, w, h) per side, of polylines with a
-- nib reaching `reach` px past the centre line.
local function over(polys, x, y, w, h, reach, acc)
  for p = 1, #polys do
    local pts = polys[p]
    for i = 1, #pts - 1, 2 do
      local px, py = pts[i], pts[i + 1]
      acc.l = max(acc.l, x - px + reach); acc.r = max(acc.r, px + reach - (x + w))
      acc.t = max(acc.t, y - py + reach); acc.b = max(acc.b, py + reach - (y + h))
    end
  end
end

-- name, kind, bleed options, generator (s, seed, st) -> polys, x, y, w, h
local CASES = {
  { "frame card 600x400", "frame", function(s) return { w = 600 * s, h = 400 * s, r = T.radius.m } end, "frame",
    function(s, seed, st) return hand.sketch(0, 0, 600 * s, 400 * s, T.radius.m * s, st, seed), 0, 0, 600 * s, 400 * s end },
  { "frame field 1000x120", "frame", function(s) return { w = 1000 * s, h = 120 * s, r = T.radius.s } end, "frame",
    function(s, seed, st) return hand.sketch(0, 0, 1000 * s, 120 * s, T.radius.s * s, st, seed), 0, 0, 1000 * s, 120 * s end },
  { "frame checkbox 40", "frame", function(s) return { w = 40 * s, h = 40 * s, r = 6 } end, "frame",
    function(s, seed, st) return hand.sketch(0, 0, 40 * s, 40 * s, 6 * s, st, seed), 0, 0, 40 * s, 40 * s end },
  { "box 300x200 (rule)", "box", function(s) return { w = 300 * s, h = 200 * s } end, "rule",
    function(s, seed, st) return hand.box(0, 0, 300 * s, 200 * s, st, seed), 0, 0, 300 * s, 200 * s end },
  { "blob 40", "blob", function(s) return { w = 40 * s, h = 40 * s } end, "mark",
    function(s, seed, st) return hand.blob(0, 0, 40 * s, 40 * s, 20 * s, st, seed), 0, 0, 40 * s, 40 * s end },
  { "underline 300 (mark)", "underline", function(s) return { w = 300 * s } end, "mark",
    function(s, seed, st) return hand.line(0, 0, 300 * s, 0, st, seed), 0, 0, 300 * s, 0 end },
  { "rule 1000 (rule)", "rule", function(s) return { w = 1000 * s } end, "rule",
    function(s, seed, st) return hand.line(0, 0, 1000 * s, 0, st, seed), 0, 0, 1000 * s, 0 end },
  { "line 200x120 (mark)", "line", function(s) return { w = 200 * s, h = 120 * s } end, "mark",
    function(s, seed, st) return hand.line(0, 0, 200 * s, 120 * s, st, seed), 0, 0, 200 * s, 120 * s end },
  { "tick 42", "tick", function(s) return { s = 42 * s } end, "mark",
    function(s, seed, st) return hand.tick(0, 0, 42 * s, st, seed), 0, 0, 42 * s, 42 * s end },
  { "cross 42", "cross", function(s) return { s = 42 * s } end, "mark",
    function(s, seed, st) return hand.cross(0, 0, 42 * s, st, seed), 0, 0, 42 * s, 42 * s end },
  { "ring word 240x80", "ring", function(s) return { rx = 120 * s, ry = 40 * s } end, "mark",
    function(s, seed, st) return hand.ellipse(120 * s, 40 * s, 120 * s, 40 * s, st, seed), 0, 0, 240 * s, 80 * s end },
  { "ring dot r20", "ring", function(s) return { rx = 20 * s, ry = 20 * s } end, "mark",
    function(s, seed, st) return hand.ellipse(20 * s, 20 * s, 20 * s, 20 * s, st, seed), 0, 0, 40 * s, 40 * s end },
  { "wave 400 amp 10", "wave", function(s) return { w = 400 * s, amp = 10 * s } end, nil,
    function(s, seed) return { hand.wave(0, 10 * s, 400 * s, 10 * s, seed) }, 0, 0, 400 * s, 20 * s end },
  { "hatch 300x200", "hatch", function(s) return { w = 300 * s, h = 200 * s } end, "mark",
    function(s, seed, st) return hand.hatch(0, 0, 300 * s, 200 * s, T.hatch.gap * T.pen.fine * T.unit * s, T.hatch.angle, st, seed), 0, 0, 300 * s, 200 * s end },
}

local report = {}
for _, c in ipairs(CASES) do
  local name, kind, optf, stname, gen = c[1], c[2], c[3], c[4], c[5]
  local holds, worst_slack = true, -1e9
  local detail
  for _, s in ipairs(SCALES) do
    local o = optf(s)
    o.scale = s
    local pen = (kind == "blob" and 0) or (kind == "wave" and T.pen.fine) or T.pen.medium
    o.pen = pen
    local bound = B.of(kind, o)
    local reach = B.nib(pen * s, true)
    local st = stname and scaled(stname, s) or nil
    local acc = { l = -1e9, t = -1e9, r = -1e9, b = -1e9 }
    for i = 1, SEEDS do
      local polys, x, y, w, h = gen(s, hand.seed(kind .. "/" .. name .. "/" .. i), st)
      over(polys, x, y, w, h, reach, acc)
    end
    for _, k in ipairs({ "l", "t", "r", "b" }) do
      if acc[k] > bound[k] + 1e-9 then
        holds = false
        detail = string.format("scale %.2f side %s: measured %.2f > bound %d", s, k, acc[k], bound[k])
      end
    end
    local mb = max(bound.l, bound.t, bound.r, bound.b)
    local mm = max(acc.l, acc.t, acc.r, acc.b, 0)
    worst_slack = max(worst_slack, mb - mm)
    if s == 1 then
      report[#report + 1] = string.format("  %-22s measured l %5.1f t %5.1f r %5.1f b %5.1f | bound %2d %2d %2d %2d",
        name, max(0, acc.l), max(0, acc.t), max(0, acc.r), max(0, acc.b), bound.l, bound.t, bound.r, bound.b)
    end
  end
  ok(name .. ": the bound holds on every side (" .. SEEDS .. " seeds x 3 scales)", holds, detail)
  local slack = SLACK[kind] or SLACK.default
  ok(name .. ": the bound wastes at most " .. slack .. " px", worst_slack <= slack, string.format("%.2f", worst_slack))
end
if os.getenv("VERBOSE") then print(table.concat(report, "\n")) end

do -- card gap and helpers
  local c = B.card(600, 400)
  ok("CARD_GAP is at least twice the card-frame bleed and 48", B.CARD_GAP >= 2 * max(c.l, c.t, c.r, c.b) and B.CARD_GAP >= 48)
  local u = B.union({ l = 1, t = 5, r = 3, b = 0 }, { l = 4, t = 2, r = 3, b = 9 })
  ok("union per side", u.l == 4 and u.t == 5 and u.r == 3 and u.b == 9)
  local p = B.paint({ x = 10, y = 10, w = 100, h = 50 }, { l = 1, t = 2, r = 3, b = 4 })
  ok("paint rect", p.x == 9 and p.y == 8 and p.w == 104 and p.h == 56)
  local d, why = B.of("caret")
  ok("an unknown kind gets the generous default", why == "unknown" and d.l == B.DEFAULT)
  ok("nib reach: pressure swell and rounding", B.nib(3, true) == 2.5 and B.nib(3, false) == 2 and B.nib(0) == 0)
  local raised = 0
  for _, j in ipairs(L.JUNK) do
    local good = pcall(function()
      for _, k in ipairs({ "frame", "box", "blob", "line", "tick", "cross", "ring", "wave", "hatch", "text", j }) do
        local b = B.of(k, { w = j, h = j, s = j, rx = j, ry = j, amp = j, scale = j, pen = j, st = j, r = j, size = j, font = j })
        if not (b.l >= 0 and b.t >= 0 and b.r >= 0 and b.b >= 0) then error("negative bleed") end
      end
      B.of("frame", j)
      B.nib(j, j)
      B.rough(j, j, j, j)
    end)
    if not good then raised = raised + 1 end
  end
  ok("junk never raises and never gives a negative bleed", raised == 0, raised)
end

do -- tilted cards: every pixel the rotated frame can set lies in the paint box
  local r = L.rng(601)
  local bad, pixels = 0, 0
  local st = T.style("frame")
  for n = 1, 120 do
    local w, h = r.int(320, 1200), r.int(80, 1200)
    local card = { x = r.num(-3000, 3000), y = r.num(-3000, 3000), w = w, h = h,
      rot = r.pick({ r.num(-10, 10), r.num(-180, 180), 90, 45, 3 }), bleed = B.card(w, h) }
    local pb = G.paint_box(card)
    local f = G.frame(card)
    local polys = hand.sketch(0, 0, w, h, T.radius.m, st, hand.seed("tilt/" .. n))
    -- Rasterize as paint.stroke does: one square nib per pixel step.
    local nibw = max(T.pen.medium, floor(T.pen.medium * B.PRESSURE_MAX + 0.5))
    for _, pts in ipairs(polys) do
      for i = 1, #pts - 3, 2 do
        local x1, y1, x2, y2 = pts[i], pts[i + 1], pts[i + 2], pts[i + 3]
        local steps = max(1, math.ceil(max(math.abs(x2 - x1), math.abs(y2 - y1))))
        for k = 0, steps, 3 do
          local px = floor(x1 + (x2 - x1) * k / steps - nibw / 2 + 0.5)
          local py = floor(y1 + (y2 - y1) * k / steps - nibw / 2 + 0.5)
          -- The inked square [px, px + nibw) grown by one pixel (bilinear reach).
          local sq = { { px - 1, py - 1 }, { px + nibw + 1, py - 1 }, { px - 1, py + nibw + 1 }, { px + nibw + 1, py + nibw + 1 } }
          pixels = pixels + 1
          for _, q in ipairs(sq) do
            -- The upright bitmap holds the paint rect; ink outside it is clipped and never shows.
            local pr = G.paint_rect(card)
            local qx = math.min(math.max(q[1], pr.x - 1), pr.x + pr.w + 1)
            local qy = math.min(math.max(q[2], pr.y - 1), pr.y + pr.h + 1)
            local cx, cy = G.to_canvas(card, qx, qy, f)
            if cx < pb.x - 1e-9 or cy < pb.y - 1e-9 or cx > pb.x + pb.w + 1e-9 or cy > pb.y + pb.h + 1e-9 then bad = bad + 1 end
          end
        end
      end
    end
    -- And the frame's own ink lies inside the upright paint rect (nothing clipped).
    local pr = G.paint_rect(card)
    for _, pts in ipairs(polys) do
      for i = 1, #pts - 1, 2 do
        local x, y = pts[i], pts[i + 1]
        if x - 2.5 < pr.x or y - 2.5 < pr.y or x + 2.5 > pr.x + pr.w or y + 2.5 > pr.y + pr.h then bad = bad + 1 end
      end
    end
  end
  ok("tilted cards: every rotated frame pixel (bilinear spread too) is in the paint box (" .. pixels .. " nib squares)", bad == 0, bad)
end

S.done()
