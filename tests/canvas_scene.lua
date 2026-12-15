-- Checks for the canvas scene (adapters/eink/canvas/scene.lua): z-order and
-- by_id after add, remove and raise; paint boxes and the index kept in step;
-- queries and hit tests (tilted cards too) against a linear scan; linked
-- cards (D15); layout hints (D6, §3.8, §19); encode -> decode round trip;
-- bad input clamped or dropped, never raised, including a fuzz run of
-- 10,000 random index tables.
--
-- Usage: luajit tests/canvas_scene.lua   or   lua tests/canvas_scene.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
local Sc = require("eink.canvas.scene")
local G = require("eink.canvas.geom")
local I = require("eink.canvas.index")

local S = L.suite("canvas_scene")
local ok = S.ok

-- by_id, z-order, index and paint boxes all agree.
local function consistent(scene)
  local n = 0
  for id, i in pairs(scene.by_id) do
    n = n + 1
    if not scene.cards[i] or scene.cards[i].id ~= id then return false, "by_id " .. tostring(id) end
  end
  if n ~= #scene.cards then return false, "by_id count" end
  if I.count(scene.index) ~= #scene.cards then return false, "index count" end
  for _, c in ipairs(scene.cards) do
    local r = I.get(scene.index, c.id)
    local pb = G.paint_box(c)
    if not r or r.x ~= pb.x or r.y ~= pb.y or r.w ~= pb.w or r.h ~= pb.h then return false, "index rect " .. c.id end
  end
  return true
end

local function ids(list)
  local out = {}
  for i, c in ipairs(list) do out[i] = c.id end
  return table.concat(out, ",")
end

do -- add, remove, raise
  local scene = Sc.new()
  for i = 1, 5 do Sc.add(scene, { id = "c" .. i, x = i * 100, y = 0, w = 400, h = 300 }) end
  ok("add keeps order", ids(scene.cards) == "c1,c2,c3,c4,c5")
  Sc.raise(scene, "c2")
  ok("raise puts on top", ids(scene.cards) == "c1,c3,c4,c5,c2" and Sc.z(scene, "c2") == 5)
  Sc.remove(scene, "c3")
  ok("remove keeps the rest in order", ids(scene.cards) == "c1,c4,c5,c2")
  Sc.add(scene, { id = "c9", x = 0, y = 0, w = 400, h = 300 }, 1)
  ok("add at z 1 goes to the bottom", ids(scene.cards) == "c9,c1,c4,c5,c2")
  ok("duplicate id refused", Sc.add(scene, { id = "c1" }) == nil)
  local good, why = consistent(scene)
  ok("by_id, index and paint boxes consistent", good, why)
  local rev = scene.rev
  Sc.move(scene, "c1", 5000, 5000)
  ok("move bumps rev and the index", scene.rev > rev and #Sc.query(scene, { x = 4990, y = 4990, w = 30, h = 30 }) == 1)
  ok("a removed id is gone", Sc.get(scene, "c3") == nil and Sc.z(scene, "c3") == nil and not Sc.raise(scene, "c3"))
end

do -- random operations keep everything consistent; queries equal a linear scan, in z-order
  local r = L.rng(201)
  local bad, qbad, hbad = 0, 0, 0
  for _ = 1, 200 do
    local scene = Sc.new()
    local next_id = 0
    for _ = 1, 120 do
      local op = r.f()
      if op < 0.45 or #scene.cards == 0 then
        next_id = next_id + 1
        Sc.add(scene, { id = "k" .. next_id, x = r.int(-3000, 3000), y = r.int(-3000, 3000),
          w = r.int(320, 1200), h = r.int(0, 1500), rot = r.f() < 0.3 and r.num(-15, 15) or 0 },
          r.f() < 0.2 and r.int(1, #scene.cards + 1) or nil)
      elseif op < 0.6 then
        Sc.remove(scene, scene.cards[r.int(1, #scene.cards)].id)
      elseif op < 0.75 then
        Sc.raise(scene, scene.cards[r.int(1, #scene.cards)].id)
      elseif op < 0.85 then
        local c = scene.cards[r.int(1, #scene.cards)]
        Sc.move(scene, c.id, c.x + r.int(-500, 500), c.y + r.int(-500, 500))
      elseif op < 0.93 then
        Sc.resize(scene, scene.cards[r.int(1, #scene.cards)].id, r.int(320, 1200), r.int(0, 2000))
      else
        Sc.rotate(scene, scene.cards[r.int(1, #scene.cards)].id, r.num(-30, 30))
      end
    end
    local good = consistent(scene)
    if not good then bad = bad + 1 end
    for _ = 1, 20 do
      local q = { x = r.int(-4000, 4000), y = r.int(-4000, 4000), w = r.int(1, 2000), h = r.int(1, 2000) }
      local want = {}
      for _, c in ipairs(scene.cards) do
        if c.pb.w > 0 and c.pb.h > 0 and G.overlaps(c.pb, q, 0) then want[#want + 1] = c.id end
      end
      if ids(Sc.query(scene, q)) ~= table.concat(want, ",") then qbad = qbad + 1 end
      -- Hit test: the top card whose (tilted) layout box holds the point.
      local x, y, tol = r.num(-4000, 4000), r.num(-4000, 4000), r.pick({ 0, 12 })
      local top
      for k = #scene.cards, 1, -1 do
        if G.hit_card(scene.cards[k], x, y, tol) then
          top = scene.cards[k]
          break
        end
      end
      local got, lx, ly = Sc.hit(scene, x, y, tol)
      if got ~= top then hbad = hbad + 1 end
      if got then
        local bx, by = G.to_canvas(got, lx, ly)
        if math.abs(bx - x) > 1e-6 or math.abs(by - y) > 1e-6 then hbad = hbad + 1 end
      end
    end
  end
  ok("random operations stay consistent", bad == 0, bad)
  ok("query equals a linear scan, bottom to top", qbad == 0, qbad)
  ok("hit equals a top-down linear scan, local point inverts", hbad == 0, hbad)
end

do -- hit test on a tilted card uses the inverse transform
  local scene = Sc.new()
  Sc.add(scene, { id = "t", x = 0, y = 0, w = 600, h = 100, rot = 30 })
  -- The card's right end turned down: (580, 50) local is about (531, 225) on the canvas.
  local x, y = G.to_canvas(Sc.get(scene, "t"), 580, 50)
  local c, lx, ly = Sc.hit(scene, x, y)
  ok("tilted card hit far along its turned length", c and c.id == "t" and math.abs(lx - 580) < 1e-6 and math.abs(ly - 50) < 1e-6)
  ok("the upright box's corner is not on the tilted card", Sc.hit(scene, 590, 5) == nil)
end

do -- linked cards (D15)
  local scene = Sc.new()
  Sc.add(scene, { id = "ink", x = 0, y = 0, w = 400, h = 300 })
  Sc.add(scene, { id = "a1", x = 500, y = 0, w = 400, h = 300, from = "ink" })
  Sc.add(scene, { id = "a2", x = 0, y = 400, w = 400, h = 300, from = "ink" })
  Sc.add(scene, { id = "x", x = 0, y = 800, w = 400, h = 300, from = "a1" })
  ok("linked: the answers to a card", table.concat(Sc.linked(scene, "ink"), ",") == "a1,a2")
  ok("linked: an answer card alone", #Sc.linked(scene, "a2") == 0)
  ok("a card is never its own answer", Sc.card({ id = "s", from = "s" }).from == nil)
  ok("shift moves several", Sc.shift(scene, { "a1", "a2", "nope" }, 10, 20) == 2 and Sc.get(scene, "a1").x == 510)
end

do -- layout hints (§3.8, D6, §19)
  local size, rot, ignored = Sc.sizing({ width = "half", padding = "4px", rotate = "40deg" }, 1264)
  ok("width half", size.w == 560, size.w)
  ok("rotate hint clamped to the named limit", rot == Sc.LIMITS.rot_hint)
  ok("unknown keys reported", #ignored == 1 and ignored[1] == "padding")
  size = Sc.sizing({ ["max-width"] = "50%", ["min-width"] = "400px" }, 1264)
  ok("min/max width from % and px", size.min_w == 400 and size.max_w == 632 and size.w == nil)
  size = Sc.sizing({ width = "99999px" }, 1264)
  ok("width clamped (to FULL)", size.w == Sc.full_w(1264), size.w)
  size = Sc.sizing({ ["min-width"] = 900, ["max-width"] = 500 }, 1264)
  ok("max below min is raised to min", size.max_w == 900)
  size = Sc.sizing(nil)
  ok("no hint: content-sized FIT between the defaults", size.min_w == Sc.FIT_MIN and size.max_w == Sc.FIT_MAX and size.w == nil)
  local _, _, ig = Sc.sizing({ width = "wide", rotate = "x" }, 1264)
  ok("bad values ignored and reported", #ig == 2)
  -- FULL: the screen width less two margins (1168 on the 1264 px portrait screen).
  ok("FULL follows the screen width", Sc.full_w(1264) == 1264 - 2 * Sc.MARGIN and Sc.full_w(1680) == 1680 - 2 * Sc.MARGIN,
    Sc.full_w(1264))
  size = Sc.sizing({ width = 1100 }, 1264)
  ok("a width hint past FIT_MAX is honoured", size.w == 1100, size.w)
  size = Sc.sizing({ width = 5000 }, 1264)
  ok("a width hint past FULL is clamped to FULL", size.w == Sc.full_w(1264), size.w)
  size = Sc.sizing({ width = "full" }, 1264)
  ok("width full is FULL", size.w == 1168, size.w)
  size = Sc.sizing({ width = "full" }, 1680)
  ok("width full follows a turned screen", size.w == 1584, size.w)
  size = Sc.sizing({ ["max-width"] = 3000, ["min-width"] = "200%" }, 1264)
  ok("min and max width hints are clamped to FULL too", size.max_w == 1168 and size.min_w == 1168, size.min_w)
  size = Sc.sizing({ rotate = 3 }, 1264)
  ok("no width hint: content-sized up to FIT_MAX", size.w == nil and size.max_w == Sc.FIT_MAX, size.max_w)
end

do -- encode -> decode round trip
  local scene = Sc.new()
  local page = { id = "kobo-1", text = "root = Card([])" }
  Sc.add(scene, { id = "kobo-1", x = -120, y = 640, w = 560, h = 812, page = page })
  Sc.add(scene, { id = "ab-2", x = 700, y = 640, w = 400, h = 300, rot = -6, from = "kobo-1", size = { w = 400 } })
  local t = Sc.encode(scene, { x = 3, y = 4, scale = 1 })
  ok("encode: layout key and camera", t.layout == "canvas" and t.cam.x == 3)
  ok("encode: no page records in the index", t.cards[1].page == nil)
  local back, cam, dropped = Sc.decode(t, { ["kobo-1"] = page })
  local a, b = Sc.get(back, "kobo-1"), Sc.get(back, "ab-2")
  ok("decode: cards, order and fields", a and b and back.cards[1] == a and a.x == -120 and a.h == 812
    and b.rot == -6 and b.from == "kobo-1" and b.size.w == 400 and #dropped == 0)
  ok("decode: page records joined by id", a.page == page and b.page == nil)
  ok("decode: camera", cam.x == 3 and cam.y == 4 and cam.scale == 1)
  local again = Sc.encode(back, { x = 3, y = 4, scale = 1 })
  local same = #again.cards == #t.cards
  for i, e in ipairs(t.cards) do
    local f = again.cards[i]
    for _, k in ipairs({ "id", "x", "y", "w", "h", "rot", "from" }) do
      if e[k] ~= f[k] then same = false end
    end
  end
  ok("encode -> decode -> encode is stable", same)
end

do -- bad input: clamped or dropped, never raised
  local C = Sc.card({ id = "b", x = 1e300, y = 0 / 0, w = -5, h = 1e9, rot = 725, bleed = { l = 0 / 0, t = -3, r = 1e9 } })
  ok("clamped coordinates", C.x == Sc.LIMITS.coord and C.y == 0 and C.w == 0 and C.h == Sc.LIMITS.card_h)
  ok("normalized angle", C.rot == 5)
  ok("clamped bleed", C.bleed.r == Sc.LIMITS.bleed and C.bleed.t == 0 and C.bleed.l > 0)
  ok("no id, no card", Sc.card({ x = 1 }) == nil and Sc.card("x") == nil and Sc.card({ id = "" }) == nil
    and Sc.card({ id = string.rep("x", 65) }) == nil)
  ok("numeric id becomes a string", Sc.card({ id = 7 }).id == "7")
  local scene = Sc.new()
  local added = 0
  for i = 1, Sc.LIMITS.cards + 1 do
    if Sc.add(scene, { id = "n" .. i, x = (i % 50) * 500, y = math.floor(i / 50) * 400, w = 320, h = 200 }) then
      added = added + 1
    end
  end
  ok("the 2,001st card is refused", added == Sc.LIMITS.cards and #scene.cards == Sc.LIMITS.cards)
  local raised = 0
  for _, j in ipairs(L.JUNK) do
    local good = pcall(function()
      Sc.move(scene, "n1", j, j)
      Sc.resize(scene, "n2", j, j)
      Sc.rotate(scene, "n3", j)
      Sc.set_bleed(scene, "n4", { l = j, t = j, r = j, b = j })
      Sc.hit(scene, j, j, j)
      Sc.query(scene, { x = j, y = j, w = j, h = j })
      Sc.shift(scene, j, j, j)
      Sc.sizing({ width = j, rotate = j, ["min-width"] = j }, j)
      Sc.raise(scene, j)
      Sc.remove(scene, j)
      Sc.linked(scene, j)
    end)
    if not good then raised = raised + 1 end
  end
  ok("junk to every call never raises", raised == 0, raised)
  local good, why = consistent(scene)
  ok("still consistent after junk", good, why)
end

do -- fuzz: 10,000 random index tables
  local r = L.rng(202)
  local function junk(depth)
    local k = r.f()
    if k < 0.15 then return r.num(-1e8, 1e8) end
    if k < 0.25 then return r.pick(L.JUNK) end
    if k < 0.35 then return tostring(r.int(-100, 100)) end
    if k < 0.4 then return nil end
    if k < 0.5 and depth < 3 then
      local t = {}
      for i = 1, r.int(0, 5) do t[i] = junk(depth + 1) end
      return t
    end
    if k < 0.6 then return "kobo-" .. r.int(1, 30) end
    return r.int(-5000, 5000)
  end
  local raised, total = 0, 0
  for _ = 1, 10000 do
    local t = { layout = junk(1), cam = r.f() < 0.5 and { x = junk(2), y = junk(2), scale = junk(2) } or junk(1) }
    local cards = {}
    for i = 1, r.int(0, 12) do
      if r.f() < 0.1 then
        cards[i] = junk(1)
      else
        cards[i] = { id = r.f() < 0.8 and ("kobo-" .. r.int(1, 20)) or junk(2), x = junk(2), y = junk(2), w = junk(2),
          h = junk(2), rot = junk(2), from = junk(2), size = r.f() < 0.3 and { w = junk(3), min_w = junk(3), max_w = junk(3) } or junk(2),
          bleed = junk(2), page = junk(2) }
      end
    end
    t.cards = r.f() < 0.95 and cards or junk(1)
    local good, scene = pcall(Sc.decode, t)
    if not good then
      raised = raised + 1
      if raised < 3 then print("  " .. tostring(scene)) end
    else
      total = total + #scene.cards
      if not consistent(scene) then raised = raised + 1 end
      for _, c in ipairs(scene.cards) do
        if c.x ~= c.x or c.y ~= c.y or c.w ~= c.w or c.h ~= c.h or c.rot ~= c.rot or type(c.id) ~= "string" then
          raised = raised + 1
        end
      end
    end
  end
  ok("10,000 random index tables decode without an error (" .. total .. " cards kept)", raised == 0, raised)
end

S.done()
