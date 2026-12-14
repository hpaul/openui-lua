-- Checks openui_clay.rotate (native/clay/rotate.c, plan §19, P9): 0 degrees
-- copies exactly, 90/180/-90 degrees move every pixel exactly, a card's paint
-- box (eink.canvas.geom) holds every turned pixel, uniform greys stay, crisp
-- keeps black-and-white ink black and white, the string and address paths
-- agree (LuaJIT), and bad arguments raise instead of crashing (fuzzed).
--
-- Needs the module built for this runtime: tools/clay/build.sh mac (luajit,
-- Lua 5.5) and tools/clay/build.sh lua54 (Lua 5.4).
-- Usage: luajit tests/clay_rotate.lua   or   lua tests/clay_rotate.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/canvas_lib.lua")
local build = jit and "luajit" or (_VERSION == "Lua 5.5" and "lua") or (_VERSION == "Lua 5.4" and "lua54") or nil
if build then package.cpath = L.ROOT .. "/build/clay/" .. build .. "/?.so;" .. package.cpath end

local G = require("eink.canvas.geom")
local T = L.suite("clay_rotate")
local ok = T.ok

local loaded, clay = pcall(require, "openui_clay")
if not ok("module loads", loaded and type(clay.rotate) == "function", clay) then return T.done() end

local floor, char, byte = math.floor, string.char, string.byte
local MODES = { "crisp", "bilinear", "nearest" }

-- A w x h bitmap as a string, pixel (x, y) from fn(x, y).
local function bitmap(w, h, fn)
  local rows = {}
  for y = 0, h - 1 do
    local row = {}
    for x = 0, w - 1 do row[x + 1] = char(fn(x, y)) end
    rows[y + 1] = table.concat(row)
  end
  return table.concat(rows)
end

local function px(s, stride, step, x, y)
  local i = y * stride + x * step + 1
  return byte(s, i), step == 2 and byte(s, i + 1) or 255
end

-- Turns src (sw x sh) as card c's upright bitmap into c's paint box.
local function turn(c, src, sw, sh, mode, step)
  local pb = G.paint_box(c)
  local out = clay.rotate{ src = src, sw = sw, sh = sh, dw = pb.w, dh = pb.h, dstep = step or 2,
    map = G.sample_map(c, pb), mode = mode }
  return out, pb
end

local rng = L.rng(7).f
local noise = bitmap(37, 23, function() return floor(rng() * 256) end)

do -- 0 degrees: an exact copy, opaque, in every mode and both steps
  for _, mode in ipairs(MODES) do
    for _, step in ipairs({ 1, 2 }) do
      local out = clay.rotate{ src = noise, sw = 37, sh = 23, dw = 37, dh = 23, dstep = step,
        map = { 0, 0, 1, 0, 0, 1 }, mode = mode }
      local same = true
      for y = 0, 22 do
        for x = 0, 36 do
          local g, a = px(out, 37 * step, step, x, y)
          if g ~= byte(noise, y * 37 + x + 1) or a ~= 255 then same = false end
        end
      end
      ok("0 degrees copies exactly (" .. mode .. ", step " .. step .. ")", same)
    end
  end
end

do -- 90, -90 and 180 degrees: every pixel lands exactly where the geometry says
  local W, H = 40, 24
  local src = bitmap(W, H, function(x, y) return (x * 7 + y * 13) % 256 end)
  for _, rot in ipairs({ 90, -90, 180 }) do
    local c = { x = 100, y = -50, w = W, h = H, rot = rot, bleed = { l = 0, t = 0, r = 0, b = 0 } }
    for _, mode in ipairs(MODES) do
      local out, pb = turn(c, src, W, H, mode, 2)
      local bad, covered = 0, 0
      for j = 0, H - 1 do
        for i = 0, W - 1 do
          local cx, cy = G.to_canvas(c, i + 0.5, j + 0.5)
          local X, Y = floor(cx - pb.x), floor(cy - pb.y)
          local g, a = px(out, pb.w * 2, 2, X, Y)
          if g ~= byte(src, j * W + i + 1) or a ~= 255 then bad = bad + 1 end
        end
      end
      for Y = 0, pb.h - 1 do
        for X = 0, pb.w - 1 do
          local _, a = px(out, pb.w * 2, 2, X, Y)
          if a > 0 then covered = covered + 1 end
        end
      end
      ok(rot .. " degrees moves every pixel exactly (" .. mode .. ")", bad == 0, bad .. " wrong")
      ok(rot .. " degrees covers exactly the card (" .. mode .. ")", covered == W * H, covered)
    end
  end
end

do -- the paint box holds every turned pixel: its outer ring stays clear, and the ink is kept
  local W, H = 120, 70
  local bl = { l = 10, t = 10, r = 15, b = 15 }
  local sw, sh = W + bl.l + bl.r, H + bl.t + bl.b
  local black = bitmap(sw, sh, function() return 0 end)
  for _, rot in ipairs({ 0.5, 3, 6, 10, 37, -61, 133, 179.5 }) do
    local c = { x = 13.25, y = 7.5, w = W, h = H, rot = rot, bleed = bl }
    for _, mode in ipairs(MODES) do
      local out, pb = turn(c, black, sw, sh, mode, 2)
      local ring, ink, grey = 0, 0, 0
      for Y = 0, pb.h - 1 do
        for X = 0, pb.w - 1 do
          local g, a = px(out, pb.w * 2, 2, X, Y)
          if a > 0 and (X == 0 or Y == 0 or X == pb.w - 1 or Y == pb.h - 1) then ring = ring + 1 end
          ink = ink + a / 255
          if mode ~= "bilinear" and a > 0 and a < 255 then grey = grey + 1 end
          if a > 0 and g ~= 0 then grey = grey + 1 end
        end
      end
      local area = sw * sh
      ok(string.format("%g degrees: nothing reaches the paint box's edge (%s)", rot, mode), ring == 0, ring)
      ok(string.format("%g degrees: the ink is kept within 1%% (%s)", rot, mode), math.abs(ink - area) <= area * 0.01,
        string.format("%.0f of %d", ink, area))
      ok(string.format("%g degrees: black stays black, edges %s (%s)", rot, mode == "bilinear" and "blend" or "binary", mode),
        grey == 0, grey)
    end
  end
end

do -- uniform grey stays that grey inside; crisp keeps black-and-white ink binary
  local grey = bitmap(60, 40, function() return 160 end)
  local c = { x = 0, y = 0, w = 60, h = 40, rot = 7, bleed = { l = 0, t = 0, r = 0, b = 0 } }
  for _, mode in ipairs(MODES) do
    local out, pb = turn(c, grey, 60, 40, mode, 2)
    local off = 0
    for Y = 0, pb.h - 1 do
      for X = 0, pb.w - 1 do
        local g, a = px(out, pb.w * 2, 2, X, Y)
        if a == 255 and g ~= 160 then off = off + 1 end
      end
    end
    ok("uniform grey stays 160 (" .. mode .. ")", off == 0, off)
  end
  local strokes = bitmap(60, 40, function(x, y) return ((x % 9 < 3) or (y % 11 < 2)) and 0 or 255 end)
  local out, pb = turn(c, strokes, 60, 40, "crisp", 2)
  local mid, dark = 0, 0
  for Y = 0, pb.h - 1 do
    for X = 0, pb.w - 1 do
      local g, a = px(out, pb.w * 2, 2, X, Y)
      if a == 255 and g ~= 0 and g ~= 255 then mid = mid + 1 end
      if a == 255 and g == 0 then dark = dark + 1 end
    end
  end
  ok("crisp: black-and-white ink stays black and white", mid == 0, mid)
  ok("crisp: the strokes are there", dark > 400, dark)
  local bout = turn(c, strokes, 60, 40, "bilinear", 2)
  local bmid = 0
  for i = 1, #bout, 2 do
    local g, a = byte(bout, i), byte(bout, i + 1)
    if a == 255 and g ~= 0 and g ~= 255 then bmid = bmid + 1 end
  end
  ok("bilinear: the same ink has grey edges (the reason for crisp)", bmid > 100, bmid)
end

do -- one byte per pixel: paper (255) where nothing is behind
  local c = { x = 0, y = 0, w = 30, h = 20, rot = 20, bleed = { l = 0, t = 0, r = 0, b = 0 } }
  local out, pb = turn(c, bitmap(30, 20, function() return 0 end), 30, 20, "crisp", 1)
  ok("step 1: one byte per pixel", #out == pb.w * pb.h, #out)
  ok("step 1: corners are paper", byte(out, 1) == 255 and byte(out, #out) == 255)
end

do -- strides: a padded source and a padded destination give the same pixels
  local sw, sh, ss = 30, 20, 41
  local src = bitmap(ss, sh, function(x, y) return x < sw and (x * 5 + y * 3) % 256 or 77 end)
  local tight = bitmap(sw, sh, function(x, y) return (x * 5 + y * 3) % 256 end)
  local map = { -3.2, 2.7, 0.94, -0.34, 0.34, 0.94 }
  local a = clay.rotate{ src = src, sw = sw, sh = sh, sstride = ss, dw = 35, dh = 31, dstride = 80, dstep = 2, map = map }
  local b = clay.rotate{ src = tight, sw = sw, sh = sh, dw = 35, dh = 31, dstep = 2, map = map }
  local same = true
  for y = 0, 30 do
    if a:sub(y * 80 + 1, y * 80 + 70) ~= b:sub(y * 70 + 1, y * 70 + 70) then same = false end
  end
  ok("strides are honoured", same)
end

if jit then -- LuaJIT: the address path (what the host uses) equals the string path
  local ffi = require("ffi")
  local sw, sh = 50, 30
  local src = bitmap(sw, sh, function(x, y) return (x * x + y * 3) % 256 end)
  local sbuf = ffi.new("uint8_t[?]", #src)
  ffi.copy(sbuf, src, #src)
  local c = { x = 0, y = 0, w = sw, h = sh, rot = -12, bleed = { l = 0, t = 0, r = 0, b = 0 } }
  local pb = G.paint_box(c)
  local dbuf = ffi.new("uint8_t[?]", pb.w * pb.h * 2)
  local addr = function(p) return tonumber(ffi.cast("uintptr_t", p)) end
  clay.rotate{ src = addr(sbuf), sw = sw, sh = sh, dst = addr(dbuf), dw = pb.w, dh = pb.h, dstep = 2,
    map = G.sample_map(c, pb) }
  local s = turn(c, src, sw, sh, "crisp", 2)
  ok("address path equals the string path", ffi.string(dbuf, pb.w * pb.h * 2) == s)
end

do -- bad arguments raise; fuzzed maps and sizes never crash and fill the whole output
  local good = { src = noise, sw = 37, sh = 23, dw = 10, dh = 10, map = { 0, 0, 1, 0, 0, 1 } }
  local function with(k, v)
    local t = {}
    for kk, vv in pairs(good) do t[kk] = vv end
    t[k] = v
    return t
  end
  local cases = {
    { "no table", nil },
    { "no map", with("map", false) },
    { "short map", with("map", { 0, 0, 1 }) },
    { "map step over 1", with("map", { 0, 0, 2, 0, 0, 1 }) },
    { "NaN in map", with("map", { 0 / 0, 0, 1, 0, 0, 1 }) },
    { "huge map", with("map", { 1e300, 0, 1, 0, 0, 1 }) },
    { "zero width", with("sw", 0) },
    { "fractional size", with("dw", 2.5) },
    { "too large", with("dh", 1e6) },
    { "dstep 3", with("dstep", 3) },
    { "short src string", with("sh", 24) },
    { "stride under width", with("sstride", 36) },
    { "bad mode", with("mode", "bicubic") },
    { "bad src", with("src", {}) },
    { "zero address", with("src", 0) },
    { "bad dst", with("dst", "x") },
  }
  for _, case in ipairs(cases) do
    local fine = pcall(clay.rotate, case[2])
    ok("raises: " .. case[1], not fine)
  end
  local r = L.rng(99).f
  local crashed, short = 0, 0
  for _ = 1, 400 do
    local sw, sh = 1 + floor(r() * 40), 1 + floor(r() * 40)
    local dw, dh = 1 + floor(r() * 60), 1 + floor(r() * 60)
    local a = (r() * 2 - 1) * math.pi
    local map = { (r() * 2 - 1) * 200, (r() * 2 - 1) * 200, math.cos(a), -math.sin(a), math.sin(a), math.cos(a) }
    local step = r() < 0.5 and 1 or 2
    local fine, out = pcall(clay.rotate, { src = string.rep("\0", sw * sh), sw = sw, sh = sh, dw = dw, dh = dh,
      dstep = step, map = map, mode = MODES[1 + floor(r() * 3)] })
    if not fine then crashed = crashed + 1 elseif #out ~= dw * dh * step then short = short + 1 end
  end
  ok("400 random maps: no error", crashed == 0, crashed)
  ok("400 random maps: the whole output written", short == 0, short)
end

T.done()
