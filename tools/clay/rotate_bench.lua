-- Times openui_clay.rotate per card and measures how each sampling mode
-- keeps a card's look (plan §19, P9). Development tooling; nothing ships.
--
--   luajit tools/clay/rotate_bench.lua   (times the address path, as the host uses it)
--   lua tools/clay/rotate_bench.lua      (times the string path)
--
-- The test card is drawn analytically: hand-drawn strokes as binary pixels
-- (koreader.paint stroke stamps squares, no anti-aliasing), small text-like
-- strokes anti-aliased (FreeType text is), and a grey fill. The reference
-- for a tilted card is the same drawing evaluated at the turned positions
-- with 4 x 4 supersampling: what a perfect rotation would show.
--
-- Columns: mae = mean |out - reference| over the card's pixels; a2 = pixels
-- whose black/white (threshold 128, what an A2 frame shows) differs from
-- the reference's, per 100 reference ink pixels; fringe = mid greys
-- (33..222) outside the grey fill, per 100 reference ink pixels (these are
-- what A2 turns black or white while panning); mass = total darkness
-- against the reference (1 = the strokes kept their weight); fill = mean
-- |out - 170| inside the grey fill. "dither" is bilinear, then an ordered
-- 4 x 4 Bayer dither of the pixels on an ink edge (3 x 3 range >= 128).

local root = (debug.getinfo(1, "S").source:match("^@(.*)/tools/clay/[^/]*$") or ".")
package.path = root .. "/adapters/?.lua;" .. package.path
local build = jit and "luajit" or (_VERSION == "Lua 5.5" and "lua") or (_VERSION == "Lua 5.4" and "lua54")
package.cpath = root .. "/build/clay/" .. build .. "/?.so;" .. package.cpath
local clay = require("openui_clay")
local G = require("eink.canvas.geom")

local floor, sqrt, min, max, abs = math.floor, math.sqrt, math.min, math.max, math.abs
local byte, char = string.byte, string.char
local ffi = jit and require("ffi")

-- The drawing ------------------------------------------------------------------------------

local function capsules(w, h, seed)
  local s = seed
  local function rnd()
    s = (s * 16807) % 2147483647
    return (s - 1) / 2147483646
  end
  local hand, text = {}, {}
  -- a hand-drawn frame and a few long strokes, 3 px nib
  hand[#hand + 1] = { 12, 12, w - 12, 14, 1.5 }
  hand[#hand + 1] = { w - 12, 14, w - 14, h - 12, 1.5 }
  hand[#hand + 1] = { w - 14, h - 12, 12, h - 14, 1.5 }
  hand[#hand + 1] = { 12, h - 14, 12, 12, 1.5 }
  for _ = 1, 6 do
    hand[#hand + 1] = { 30 + rnd() * (w - 60), 30 + rnd() * (h - 60), 30 + rnd() * (w - 60), 30 + rnd() * (h - 60), 1.5 }
  end
  -- lines of "text": short strokes, 2 px wide, anti-aliased
  local y = 40
  while y < h * 0.55 do
    local x = 30
    while x < w - 60 do
      local gw = 6 + rnd() * 10
      text[#text + 1] = { x, y, x + gw * 0.3, y + 18, 1.0 }
      text[#text + 1] = { x + gw * 0.3, y + 18, x + gw, y + 2, 1.0 }
      x = x + gw + (rnd() < 0.2 and 14 or 3)
    end
    y = y + 34
  end
  return hand, text, { x = w * 0.15, y = h * 0.65, w = w * 0.5, h = h * 0.2 }
end

local function on_capsule(list, x, y)
  for i = 1, #list do
    local c = list[i]
    local ax, ay, bx, by, r = c[1], c[2], c[3], c[4], c[5]
    local dx, dy = bx - ax, by - ay
    local t = ((x - ax) * dx + (y - ay) * dy) / (dx * dx + dy * dy + 1e-9)
    t = t < 0 and 0 or (t > 1 and 1 or t)
    local ex, ey = x - ax - t * dx, y - ay - t * dy
    if ex * ex + ey * ey <= r * r then return true end
  end
  return false
end

-- Grey at card point (x, y); with `no_hand` the hand strokes are left out
-- (the upright bitmap draws them binary, centre sampled).
local function shade(d, x, y, no_hand)
  if (not no_hand and on_capsule(d.hand, x, y)) or on_capsule(d.text, x, y) then return 0 end
  local f = d.fill
  if x >= f.x and x < f.x + f.w and y >= f.y and y < f.y + f.h then return 170 end
  return 255
end

local function upright(d, w, h)
  local px = {}
  for j = 0, h - 1 do
    for i = 0, w - 1 do
      local v
      if on_capsule(d.hand, i + 0.5, j + 0.5) then
        v = 0 -- binary, centre sampled
      else
        local sum = 0
        for sy = 0, 3 do
          for sx = 0, 3 do sum = sum + shade(d, i + (sx + 0.5) / 4, j + (sy + 0.5) / 4, true) end
        end
        v = floor(sum / 16 + 0.5)
      end
      px[j * w + i + 1] = char(v)
    end
  end
  return table.concat(px)
end

-- The ideal turned card in its paint box (4 x 4 supersampled), and the ink mask.
local function reference(d, c, pb)
  local out, f = {}, G.frame(c)
  for Y = 0, pb.h - 1 do
    for X = 0, pb.w - 1 do
      local sum, n = 0, 0
      for sy = 0, 3 do
        for sx = 0, 3 do
          local lx, ly = G.to_local(c, pb.x + X + (sx + 0.5) / 4, pb.y + Y + (sy + 0.5) / 4, f)
          if lx >= 0 and ly >= 0 and lx < c.w and ly < c.h then
            sum, n = sum + shade(d, lx, ly), n + 1
          end
        end
      end
      out[Y * pb.w + X + 1] = n > 0 and (sum + 255 * (16 - n)) / 16 or 255
    end
  end
  return out
end

local BAYER = { 0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5 }

local function dither(g, w, h)
  local out = {}
  for Y = 0, h - 1 do
    for X = 0, w - 1 do
      local v = g[Y * w + X + 1]
      local lo, hi = v, v
      for yy = max(0, Y - 1), min(h - 1, Y + 1) do
        for xx = max(0, X - 1), min(w - 1, X + 1) do
          local q = g[yy * w + xx + 1]
          if q < lo then lo = q end
          if q > hi then hi = q end
        end
      end
      if hi - lo >= 128 then
        local t = (BAYER[(Y % 4) * 4 + (X % 4) + 1] + 0.5) * 16
        v = v >= t and 255 or 0
      end
      out[Y * w + X + 1] = v
    end
  end
  return out
end

local function measure(out, ref, pb, c)
  local mae, n, a2, fringe, ink, mass, rmass, fill, fn = 0, 0, 0, 0, 0, 0, 0, 0, 0
  local d = c.drawing
  local f = G.frame(c)
  for Y = 0, pb.h - 1 do
    for X = 0, pb.w - 1 do
      local i = Y * pb.w + X + 1
      local o, r = out[i], ref[i]
      mae, n = mae + abs(o - r), n + 1
      if (o < 128) ~= (r < 128) then a2 = a2 + 1 end
      if r < 128 then ink = ink + 1 end
      mass, rmass = mass + (255 - o), rmass + (255 - r)
      local lx, ly = G.to_local(c, pb.x + X + 0.5, pb.y + Y + 0.5, f)
      local fl = d.fill
      local in_fill = lx >= fl.x + 3 and lx < fl.x + fl.w - 3 and ly >= fl.y + 3 and ly < fl.y + fl.h - 3
      if in_fill and not on_capsule(d.hand, lx, ly) and not on_capsule(d.text, lx, ly)
        and abs(r - 170) < 1 then
        fill, fn = fill + abs(o - 170), fn + 1
      elseif o > 32 and o < 223 and not in_fill then
        fringe = fringe + 1
      end
    end
  end
  ink = max(1, ink)
  return { mae = mae / n, a2 = 100 * a2 / ink, fringe = 100 * fringe / ink, mass = rmass > 0 and mass / rmass or 1, fill = fill / max(1, fn) }
end

local function greys(s, step)
  local g = {}
  for i = 1, #s / step do g[i] = byte(s, (i - 1) * step + 1) end
  return g
end

-- Timing ---------------------------------------------------------------------------------------

local function median(t)
  table.sort(t)
  return t[floor((#t + 1) / 2)]
end

local function time_one(src, sw, sh, c, mode, runs)
  local pb = G.paint_box(c)
  local map = G.sample_map(c, pb)
  local job = { sw = sw, sh = sh, dw = pb.w, dh = pb.h, dstep = 2, map = map, mode = mode }
  local keep
  if ffi then
    local sbuf = ffi.new("uint8_t[?]", #src)
    ffi.copy(sbuf, src, #src)
    local dbuf = ffi.new("uint8_t[?]", pb.w * pb.h * 2)
    keep = { sbuf, dbuf }
    job.src, job.dst = tonumber(ffi.cast("uintptr_t", sbuf)), tonumber(ffi.cast("uintptr_t", dbuf))
  else
    job.src = src
  end
  clay.rotate(job)
  local t = {}
  for k = 1, runs do
    local t0 = os.clock()
    clay.rotate(job)
    t[k] = (os.clock() - t0) * 1000
  end
  keep = nil
  return median(t), pb
end

print(string.format("openui_clay.rotate, %s, %s path, median of 25 runs, dstep 2 (grey + alpha, BB8A)",
  _VERSION .. (jit and (" / " .. jit.version) or ""), ffi and "address" or "string"))
print("size        angle  -> paint box      crisp  bilinear  nearest   (ms)")
for _, sz in ipairs({ { 600, 400 }, { 1264, 800 } }) do
  local sw, sh = sz[1], sz[2]
  local src = string.rep("\255", sw * sh)
  for _, rot in ipairs({ 3, 6, 10, 30 }) do
    local c = { x = 0, y = 0, w = sw, h = sh, rot = rot, bleed = { l = 0, t = 0, r = 0, b = 0 } }
    local row = {}
    local pb
    for _, mode in ipairs({ "crisp", "bilinear", "nearest" }) do
      local ms
      ms, pb = time_one(src, sw, sh, c, mode, 25)
      row[#row + 1] = string.format("%7.2f", ms)
    end
    print(string.format("%4dx%-4d  %4d deg -> %4dx%-4d  %s", sw, sh, rot, pb.w, pb.h, table.concat(row, "   ")))
  end
end

-- Quality ----------------------------------------------------------------------------------------

local W, H = 360, 240
local hand, text, fillr = capsules(W, H, 11)
local nofill = { x = -10, y = -10, w = 0, h = 0 }
local drawings = {
  { "hand strokes (binary)", { hand = hand, text = {}, fill = nofill } },
  { "text (anti-aliased)", { hand = {}, text = text, fill = nofill } },
  { "grey fill", { hand = {}, text = {}, fill = fillr } },
}
for _, dd in ipairs(drawings) do
  local drawing = dd[2]
  local src = upright(drawing, W, H)
  print("")
  print(string.format("quality, %dx%d test card: %s", W, H, dd[1]))
  print("angle  mode       mae    a2/100ink  fringe/100ink (reference)  mass   fill")
  for _, rot in ipairs({ 3, 6, 10 }) do
    local c = { x = 0, y = 0, w = W, h = H, rot = rot, bleed = { l = 0, t = 0, r = 0, b = 0 }, drawing = drawing }
    local pb = G.paint_box(c)
    local ref = reference(drawing, c, pb)
    local rm = measure(ref, ref, pb, c)
    local outs = {}
    for _, mode in ipairs({ "crisp", "bilinear", "nearest" }) do
      outs[mode] = greys(clay.rotate{ src = src, sw = W, sh = H, dw = pb.w, dh = pb.h, dstep = 1,
        map = G.sample_map(c, pb), mode = mode }, 1)
    end
    outs.dither = dither(outs.bilinear, pb.w, pb.h)
    for _, mode in ipairs({ "crisp", "bilinear", "nearest", "dither" }) do
      local m = measure(outs[mode], ref, pb, c)
      print(string.format("%3d    %-9s %5.2f   %8.1f   %11.1f (%5.1f)       %5.3f  %5.2f", rot, mode, m.mae, m.a2, m.fringe,
        rm.fringe, m.mass, m.fill))
    end
  end
end
