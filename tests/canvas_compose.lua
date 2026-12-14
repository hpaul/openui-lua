-- Checks adapters/eink/canvas/compose.lua (the view shift between two
-- cameras: kept part and uncovered strips) and adapters/eink/canvas/arrange.lua
-- (cards in columns): strips and the kept part tile the view exactly, with no
-- overlap, for random shifts; a shift of a view or more, or of part of a
-- pixel, composes all; columns never overlap and keep the gap.
--
-- Usage: luajit tests/canvas_compose.lua   or   lua tests/canvas_compose.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/canvas_lib.lua")
local X = require("eink.canvas.compose")
local A = require("eink.canvas.arrange")
local S = require("eink.canvas.scene")
local G = require("eink.canvas.geom")
local bleed = require("eink.bleed")

local T = L.suite("canvas_compose")
local ok = T.ok

local function cam(x, y, w, h, s) return { x = x, y = y, w = w or 64, h = h or 48, scale = s or 1, ox = 0, oy = 16 } end

-- Every pixel of the view covered exactly once by keep's target and the strips.
local function tiles(sh, W, H)
  local cover = {}
  local function add(r)
    for y = r.y, r.y + r.h - 1 do
      for x = r.x, r.x + r.w - 1 do
        if x < 0 or y < 0 or x >= W or y >= H then return false end
        local k = y * W + x
        if cover[k] then return false end
        cover[k] = true
      end
    end
    return true
  end
  if sh.keep then
    local k = sh.keep
    if not add({ x = k.dx, y = k.dy, w = k.w, h = k.h }) then return false, "keep" end
    if k.sx + k.w > W or k.sy + k.h > H or k.sx < 0 or k.sy < 0 then return false, "keep source" end
  end
  for i, r in ipairs(sh.strips) do
    if not add(r) then return false, "strip " .. i end
  end
  local n = 0
  for _ in pairs(cover) do n = n + 1 end
  if sh.keep or #sh.strips > 0 then return n == W * H, "covered " .. n .. " of " .. W * H end
  return true
end

do -- simple shifts
  local sh = X.shift(cam(0, 0), cam(-10, 0))
  ok("right: dx", sh.dx == 10 and sh.dy == 0 and not sh.full)
  ok("right: one strip on the left", #sh.strips == 1 and sh.strips[1].x == 0 and sh.strips[1].w == 10 and sh.strips[1].h == 48)
  ok("right: keep", sh.keep.sx == 0 and sh.keep.dx == 10 and sh.keep.w == 54)
  sh = X.shift(cam(0, 0), cam(0, 7))
  ok("up: strip at the bottom", #sh.strips == 1 and sh.strips[1].y == 41 and sh.strips[1].h == 7)
  ok("up: keep from below", sh.keep.sy == 7 and sh.keep.dy == 0)
  sh = X.shift(cam(5, 5), cam(5, 5))
  ok("still: nothing to do", not sh.full and #sh.strips == 0 and sh.keep == nil)
  ok("a whole view: full", X.shift(cam(0, 0), cam(64, 0)).full)
  ok("more than a view: full", X.shift(cam(0, 0), cam(0, -100)).full)
  ok("part of a pixel: full", X.shift(cam(0, 0), cam(0.5, 0)).full)
  ok("another scale: full", X.shift(cam(0, 0), cam(0, 0, 64, 48, 2)).full)
  ok("another size: full", X.shift(cam(0, 0), cam(0, 0, 80, 48)).full)
  ok("no old camera: full", X.shift(nil, cam(0, 0)).full)
  ok("bad new camera: full, nothing", X.shift(cam(0, 0), { x = 0 / 0 }).full)
  local full = X.shift(cam(0, 0), cam(1000, 0))
  ok("full: one strip, the view", #full.strips == 1 and full.strips[1].w == 64 and full.strips[1].h == 48)
end

do -- random shifts tile the view
  local r = L.rng(7)
  local bad
  for i = 1, 400 do
    local W, H = r.int(8, 40), r.int(8, 40)
    local a = cam(r.int(-50, 50), r.int(-50, 50), W, H)
    local b = cam(a.x + r.int(-W, W), a.y + r.int(-H, H), W, H)
    local sh = X.shift(a, b)
    local good, why = tiles(sh, W, H)
    if sh.full and #sh.strips ~= 1 then good, why = false, "full without the view" end
    if not good then bad = i .. ": " .. tostring(why); break end
  end
  ok("400 random shifts tile the view exactly", bad == nil, bad)
end

do -- snap
  local c = X.snap(cam(1.4, -2.6))
  ok("snap rounds at scale 1", c.x == 1 and c.y == -3)
  local z = X.snap(cam(1.4, 2, 64, 48, 2))
  ok("snap keeps other scales", z.x == 1.4)
end

do -- columns
  local cards = {}
  local r = L.rng(3)
  for i = 1, 30 do cards[i] = { w = r.int(320, 800), h = r.int(100, 1500), bleed = { l = 10, t = 10, r = 15, b = 15 } } end
  local spots = A.columns(cards, { x = 100, y = -40, cols = 3, gap = 48 })
  ok("a spot per card", #spots == 30)
  local boxes = {}
  for i, c in ipairs(cards) do
    boxes[i] = G.paint_box({ x = spots[i].x, y = spots[i].y, w = c.w, h = c.h, bleed = c.bleed })
  end
  local overlap
  for i = 1, #boxes do
    for j = i + 1, #boxes do
      if G.overlaps(boxes[i], boxes[j], 47.9) then overlap = i .. "/" .. j end
    end
  end
  ok("no two paint boxes within the gap", overlap == nil, overlap)
  ok("the first starts at the area's top left", boxes[1].x == 100 and boxes[1].y == -40)
  local xs = {}
  for _, b in ipairs(boxes) do xs[b.x] = true end
  local n = 0
  for _ in pairs(xs) do n = n + 1 end
  ok("three columns", n == 3)
  ok("whole numbers", spots[7].x == math.floor(spots[7].x) and spots[7].y == math.floor(spots[7].y))
  local again = A.columns(cards, { x = 100, y = -40, cols = 3, gap = 48 })
  ok("deterministic", again[30].x == spots[30].x and again[30].y == spots[30].y)
  -- The column whose bottom is highest gets the next card.
  local s2 = A.columns({ { w = 10, h = 100 }, { w = 10, h = 10 }, { w = 10, h = 10 } }, { cols = 2, gap = 5 })
  ok("shortest column first", s2[3].x == s2[2].x and s2[3].y == 10 + 5)
  ok("junk does not raise", pcall(A.columns, { 1, "x", { w = 0 / 0 } }, { cols = "x" }))
  ok("nothing: no spots", #A.columns(nil, nil) == 0)
end

do -- right_of
  local scene = S.new()
  local x0, y0 = A.right_of(scene)
  ok("empty canvas: 0, 0", x0 == 0 and y0 == 0)
  S.add(scene, { id = "a", x = 0, y = 50, w = 400, h = 300 })
  local x, y = A.right_of(scene, 48)
  local pb = S.paint_box(scene, "a")
  ok("right of everything, a gap away", x == pb.x + pb.w + 48 and y == pb.y)
  ok("default gap is CARD_GAP", (A.right_of(scene)) == pb.x + pb.w + bleed.CARD_GAP)
end

T.done()
