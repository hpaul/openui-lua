-- Checks whole-card tilt outside C (plan §19, phase P9): the rotate handle
-- (adapters/eink/canvas/tilt.lua: knob place, hit, turn by the finger's
-- direction, snap to upright, reach), the sample map geom gives the C module
-- (against to_local), the card cache's turned bitmaps (hosts/koreader/canvas/
-- cache.lua: made once per angle and pixel fraction, freed, counted, a failure
-- not retried) and the view (hosts/koreader/canvas/render.lua: a turned bitmap
-- blended at the paint box, pixel by pixel against an oracle; a turned
-- outline and knob inside render.reach).
--
-- Usage: luajit tests/canvas_tilt.lua   or   lua tests/canvas_tilt.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/canvas_lib.lua")
package.path = L.ROOT .. "/hosts/?.lua;" .. package.path

local G = require("eink.canvas.geom")
local S = require("eink.canvas.scene")
local C = require("eink.canvas.camera")
local Tl = require("eink.canvas.tilt")
local cache = require("koreader.canvas.cache")
local render = require("koreader.canvas.render")

local T = L.suite("canvas_tilt")
local ok = T.ok
local abs, floor, sqrt = math.abs, math.floor, math.sqrt
local BL = { l = 13, t = 13, r = 13, b = 13 }

local function card(x, y, w, h, rot, id)
  return { id = id or "c", x = x, y = y, w = w, h = h, rot = rot or 0, bleed = BL }
end
local function near(a, b, eps) return abs(a - b) <= (eps or 1e-6) end

-- The handle ---------------------------------------------------------------------------------

do -- upright: the knob is GAP above the paint rect's top edge, centred
  local c = card(100, 200, 400, 300)
  local kx, ky = Tl.knob(c)
  ok("upright knob centred above the card", near(kx, 300) and near(ky, 200 - 13 - Tl.GAP), kx .. "," .. ky)
  local ax, ay, bx, by = Tl.stem(c)
  ok("stem from the top edge to the knob", near(ax, 300) and near(ay, 187) and near(bx, kx) and near(by, ky))
  ok("knob hit at its centre and HIT_R away", Tl.hit(c, kx, ky) and Tl.hit(c, kx + Tl.HIT_R - 1, ky))
  ok("knob missed past HIT_R", not Tl.hit(c, kx + Tl.HIT_R + 1, ky))
  ok("knob hit with tolerance", Tl.hit(c, kx + Tl.HIT_R + 5, ky, 6))
end

do -- 90 degrees clockwise: the knob is to the right of the centre
  local c = card(0, 0, 400, 300, 90)
  local kx, ky = Tl.knob(c)
  -- centre (200, 150); the top edge's middle is 150 + 13 above the centre, turned to the right
  ok("90 degrees: knob right of the centre", near(kx, 200 + 150 + 13 + Tl.GAP) and near(ky, 150), kx .. "," .. ky)
  ok("knob(card, rot) uses the given angle", near(select(1, Tl.knob(card(0, 0, 400, 300), 90)), kx))
end

do -- a turn follows the finger's direction from the centre, and snaps to upright
  local c = card(0, 0, 400, 300)
  local kx, ky = Tl.knob(c) -- straight above the centre (200, 150)
  local st = Tl.start(c, kx, ky)
  ok("a turn starts on the knob", st ~= nil and st.rot0 == 0)
  -- a quarter turn clockwise: the finger right of the centre
  ok("quarter turn clockwise", near(Tl.move(st, 200 + 300, 150), 90))
  ok("quarter turn back", near(Tl.move(st, 200 - 300, 150), -90))
  -- 2 degrees off upright snaps to 0, 4 does not
  local function at(deg)
    local a = (deg - 90) * math.pi / 180
    return 200 + 300 * math.cos(a), 150 + 300 * math.sin(a)
  end
  ok("2 degrees snaps to upright", Tl.move(st, at(2)) == 0)
  ok("-2.9 degrees snaps to upright", Tl.move(st, at(-2.9)) == 0)
  ok("4 degrees stays", near(Tl.move(st, at(4)), 4, 1e-9))
  ok("half turn is 180", near(abs(Tl.move(st, at(180))), 180, 1e-9))
  -- the finger near the centre: its direction is noise, the angle stays
  local before = Tl.move(st, at(37))
  ok("near the centre the angle stays", Tl.move(st, 201, 151) == before)
  ok("a turn cannot start at the centre", Tl.start(c, 200, 150) == nil)
  -- from a tilted card, relative to where the finger landed
  local c2 = card(0, 0, 400, 300, 30)
  local st2 = Tl.start(c2, Tl.knob(c2))
  ok("a turn of a tilted card starts at its angle", near(Tl.move(st2, Tl.knob(c2)), 30, 1e-9))
  ok("turned 20 more", near(Tl.move(st2, Tl.knob(c2, 50)), 50, 1e-9))
end

do -- snap and junk
  ok("snap normalizes", near(Tl.snap(370), 10) and Tl.snap(-361) == 0 and Tl.snap(1.5) == 0)
  local raised = false
  for _, j in ipairs(L.JUNK) do
    local c = card(0, 0, 400, 300, 10)
    local fine = pcall(function()
      Tl.hit(c, j, j, j)
      local st = Tl.start(c, j, j)
      Tl.move(st, j, j)
      Tl.move(Tl.start(c, 0, -500), j, 5)
      Tl.snap(j)
    end)
    if not fine then raised = true end
  end
  ok("junk never raises", not raised)
  ok("a tilted card is locked for the pen, an upright one is not",
    Tl.locked(card(0, 0, 10, 10, 5)) and not Tl.locked(card(0, 0, 10, 10, 0)))
end

do -- reach holds the stem and the knob, render.reach the outline and the knob
  local r = L.rng(5)
  local bad, bad2 = 0, 0
  for _ = 1, 300 do
    local c = card(r.num(-500, 500), r.num(-500, 500), r.int(320, 800), r.int(96, 900), r.num(-180, 180))
    c.pb = G.paint_box(c)
    local q = Tl.reach(c)
    local ax, ay, bx, by = Tl.stem(c)
    local need = Tl.KNOB_R + Tl.LINE_W
    if not (G.contains(q, ax, ay) and G.contains(q, bx - need, by - need) and G.contains(q, bx + need - 1, by + need - 1)) then
      bad = bad + 1
    end
    local rr = render.reach(c, 0, 0, true)
    for _, p in ipairs(Tl.outline(c, nil, render.MARK_REACH)) do
      if not G.contains(rr, p.x, p.y) then bad2 = bad2 + 1 end
    end
    if not G.inside(q, rr) or not G.inside(c.pb, rr) then bad2 = bad2 + 1 end
  end
  ok("tilt.reach holds the stem and the knob (300 cards)", bad == 0, bad)
  ok("render.reach holds the paint box, the turned outline and the knob", bad2 == 0, bad2)
  local c = card(10, 20, 400, 300)
  c.pb = G.paint_box(c)
  local rr = render.reach(c, 5, -7)
  ok("render.reach upright: the paint box grown by MARK_REACH, shifted", rr.x == c.pb.x - render.MARK_REACH + 5
    and rr.y == c.pb.y - render.MARK_REACH - 7 and rr.w == c.pb.w + 2 * render.MARK_REACH)
end

-- The sample map --------------------------------------------------------------------------------

do -- box pixel (x, y) samples the upright bitmap where to_local says
  local r = L.rng(17)
  local bad = 0
  for _ = 1, 200 do
    local c = card(r.num(-1000, 1000), r.num(-1000, 1000), r.int(100, 800), r.int(50, 600), r.num(-180, 180))
    local box = G.paint_box(c)
    local m = G.sample_map(c, box)
    local bx, by = G.bitmap_origin(c)
    for _ = 1, 10 do
      local x, y = r.int(0, box.w - 1), r.int(0, box.h - 1)
      local lx, ly = G.to_local(c, box.x + x + 0.5, box.y + y + 0.5)
      local u, v = m[1] + x * m[3] + y * m[5], m[2] + x * m[4] + y * m[6]
      if not (near(u, lx - bx - 0.5, 1e-6) and near(v, ly - by - 0.5, 1e-6)) then bad = bad + 1 end
    end
    if abs(m[3]) > 1 + 1e-12 or abs(m[4]) > 1 + 1e-12 then bad = bad + 1 end
  end
  ok("sample map equals to_local at 2000 pixels", bad == 0, bad)
end

-- Fake bitmaps (canvas_lib): whole numbers, 0 is paper ---------------------------------------

local FB = L.fake_bitmaps()

local index_of = {}
local function pixel(id, lx, ly) return index_of[id] * 1000000 + (ly + 100) * 1500 + lx + 100 end

local function render_card(c)
  local pr = G.paint_rect(c)
  local b = FB.new(math.ceil(pr.w), math.ceil(pr.h), "bb8")
  for y = 0, b.h - 1 do
    for x = 0, b.w - 1 do b.px[y * b.w + x + 1] = pixel(c.id, x, y) end
  end
  return b, b.w * b.h
end

-- A fake turn: box pixel (x, y) takes the upright pixel nearest to where the
-- sample map points, or stays transparent (0) outside it.
local tilts = 0
local function tilt_card(c, up)
  tilts = tilts + 1
  local box = G.paint_box(c)
  local m = G.sample_map(c, box)
  local b = FB.new(box.w, box.h, "bb8a")
  for y = 0, box.h - 1 do
    for x = 0, box.w - 1 do
      local u = floor(m[1] + x * m[3] + y * m[5] + 0.5)
      local v = floor(m[2] + x * m[4] + y * m[6] + 0.5)
      if u >= 0 and v >= 0 and u < up.w and v < up.h then b.px[y * box.w + x + 1] = up.px[v * up.w + u + 1] end
    end
  end
  return b, box.w * box.h * 2
end

-- The cache ------------------------------------------------------------------------------------

do
  index_of.a, index_of.b = 1, 2
  local c = cache.new{ render = render_card, tilt = tilt_card }
  local a = card(10, 20, 60, 40, 0, "a")
  a.page = { rev = 1 }
  c:render(a)
  local up, turned = c:get(a)
  ok("upright: the upright bitmap, not turned", up and turned == false)
  local base = c:stats().bytes
  a.rot = 12
  tilts = 0
  local t1, tt = c:get(a)
  ok("tilted: a turned bitmap of the paint box", tt == true and t1 ~= up and t1.w == G.paint_box(a).w, t1 and t1.w)
  ok("its bytes counted", c:stats().bytes == base + t1.w * t1.h * 2 and c:stats().tilts == 1)
  ok("a second get keeps it", c:get(a) == t1 and tilts == 1)
  a.x, a.y = a.x + 5, a.y - 3
  ok("a whole-pixel move keeps it", c:get(a) == t1 and tilts == 1)
  a.x = a.x + 0.5
  local t2 = c:get(a)
  ok("a move by half a pixel makes a new one, the old is freed", t2 ~= t1 and t1.freed and tilts == 2)
  a.rot = 13
  local t3 = c:get(a)
  ok("another angle makes a new one", t3 ~= t2 and t2.freed and tilts == 3)
  a.rot = 0
  local u2, tt2 = c:get(a)
  ok("upright again: the upright bitmap, the turned one freed", u2 == up and tt2 == false and t3.freed and c:stats().bytes == base)
  a.rot = 20
  local t4 = c:get(a)
  a.page.rev = 2
  ok("a new version drops both", c:get(a) == nil and t4.freed and up.freed and c:stats().bytes == 0)
  -- a failing turn: shown upright, not tried again for the same key
  local fails = 0
  local c2 = cache.new{ render = render_card, tilt = function() fails = fails + 1; error("no module") end }
  local b = card(0, 0, 50, 50, 8, "b")
  b.page = { rev = 1 }
  local ub = c2:render(b)
  local g1, f1 = c2:get(b)
  local g2 = c2:get(b)
  ok("a failing turn shows upright, once tried", g1 == ub and f1 == false and g2 == ub and fails == 1
    and c2:stats().tilt_failed == 1 and tostring(c2:tiltError("b")):find("no module") ~= nil)
  local c3 = cache.new{ render = render_card }
  c3:render(b)
  local g3, f3 = c3:get(b)
  ok("without tilt: upright", g3 ~= nil and f3 == false)
  c2:clear(); c3:clear()
end

-- The view ---------------------------------------------------------------------------------------

do -- tilted cards blended at their paint boxes, pixel by pixel against an oracle
  local r = L.rng(23)
  local scene = S.new()
  local cards = {}
  for i = 1, 6 do
    local id = "t" .. i
    index_of[id] = 10 + i
    local col, row = (i - 1) % 3, floor((i - 1) / 3)
    local c = { id = id, x = 20 + col * 150 + r.num(0, 1), y = 20 + row * 150 + r.num(0, 1), w = r.int(50, 90), h = r.int(30, 80),
      rot = i == 1 and 0 or r.num(-180, 180), bleed = { l = 3, t = 3, r = 4, b = 4 }, page = { rev = 1 } }
    S.add(scene, c)
    cards[#cards + 1] = S.get(scene, id)
  end
  local c = cache.new{ render = render_card, tilt = tilt_card }
  for _, cc in ipairs(cards) do c:render(cc) end
  local cam = C.new{ x = 0, y = 0, w = 480, h = 320, ox = 0, oy = 0 }
  local v = render.new{ BB = FB, type = "rgb", scene = scene, cache = c }
  v:full(cam)
  -- the oracle: the top card whose turned (or upright) bitmap is not paper at that point
  local bad = 0
  for y = 0, 319 do
    for x = 0, 479 do
      local want = 0
      for k = #scene.cards, 1, -1 do
        local cc = scene.cards[k]
        local p = 0
        if G.tilted(cc) then
          local pb = cc.pb
          local bx, by = x + cam.x - pb.x, y + cam.y - pb.y
          if bx >= 0 and by >= 0 and bx < pb.w and by < pb.h then
            local m = G.sample_map(cc, pb)
            local u = floor(m[1] + bx * m[3] + by * m[5] + 0.5)
            local vv = floor(m[2] + bx * m[4] + by * m[6] + 0.5)
            local pr = G.paint_rect(cc)
            if u >= 0 and vv >= 0 and u < math.ceil(pr.w) and vv < math.ceil(pr.h) then p = pixel(cc.id, u, vv) end
          end
        else
          local pr = G.paint_rect(cc)
          local sx, sy = floor(cc.x + pr.x - cam.x + 0.5), floor(cc.y + pr.y - cam.y + 0.5)
          local u, vv = x - sx, y - sy
          if u >= 0 and vv >= 0 and u < math.ceil(pr.w) and vv < math.ceil(pr.h) then p = pixel(cc.id, u, vv) end
        end
        if p ~= 0 then want = p; break end
      end
      if v.bb:get(x, y) ~= want then bad = bad + 1 end
    end
  end
  ok("tilted cards blended at their paint boxes (480 x 320 pixels)", bad == 0, bad)
  ok("turned bitmaps go through alphablitFrom, upright ones through blitFrom",
    (v.bb.alphablits or 0) == 5 and (v.bb.blits or 0) >= 1, tostring(v.bb.alphablits) .. "/" .. tostring(v.bb.blits))

  -- a carried tilted card over another: the paper round it does not cover it
  local a, b = cards[2], cards[3]
  v.lifted = { ids = { a.id }, dx = floor(b.pb.x - a.pb.x), dy = floor(b.pb.y - a.pb.y) }
  v:full(cam)
  local seen_b = 0
  for y = b.pb.y, b.pb.y + b.pb.h - 1 do
    for x = b.pb.x, b.pb.x + b.pb.w - 1 do
      local p = v.bb:get(x - cam.x, y - cam.y)
      if p and p >= 1000000 * index_of[b.id] and p < 1000000 * (index_of[b.id] + 1) then seen_b = seen_b + 1 end
    end
  end
  ok("a carried tilted card leaves the card under it visible round its corners", seen_b > 0, seen_b)
  v.lifted = nil

  -- the selection: a turned dashed outline and the knob, all inside render.reach
  local sel = cards[4]
  v.selected, v.knob = sel.id, true
  v:full(cam)
  local reach = render.reach(sel, 0, 0, true)
  local inside, outside = 0, 0
  for y = 0, 319 do
    for x = 0, 479 do
      if v.bb:get(x, y) == v.mark then
        if G.contains(reach, x + cam.x, y + cam.y) then inside = inside + 1 else outside = outside + 1 end
      end
    end
  end
  ok("the outline and the knob are drawn", inside > 200, inside)
  ok("nothing of them outside render.reach", outside == 0, outside)
  local kx, ky = Tl.knob(sel)
  ok("the knob's dot is at the knob", v.bb:get(floor(kx - cam.x + 0.5), floor(ky - cam.y + 0.5)) == v.mark)
  -- composing an area again gives the same pixels as the full compose (no seam)
  local full = {}
  for i = 1, #v.bb.px do full[i] = v.bb.px[i] end
  local rv = v:view_rect(reach)
  v.bb:paintRect(rv.x, rv.y, rv.w, rv.h, 7)
  v:area(rv)
  local diff = 0
  for i = 1, #full do if v.bb.px[i] ~= full[i] then diff = diff + 1 end end
  ok("composing the selection's reach again equals the full compose", diff == 0, diff)
  v:free()
  c:clear()
end

T.done()
