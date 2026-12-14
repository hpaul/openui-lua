-- Checks the canvas pan viewer's host modules without KOReader, with fake
-- bitmaps: hosts/koreader/canvas/render.lua (shift + strips), cache.lua
-- (versions, LRU within a byte budget), viewer.lua (frames paced by the
-- refresh planner, one settle after the lift, palm rejection, idle card
-- renders) and input.lua (KOReader gestures to finger contacts).
--
-- The view is compared pixel by pixel with an oracle that knows nothing of
-- render.lua: for each view pixel, the top card whose paint rect holds that
-- canvas point gives the pixel, else paper. A seam (a strip composed at the
-- wrong place) or a leftover (a pixel a shift should have overwritten) makes
-- the two differ.
--
-- Usage: luajit tests/canvas_view.lua   or   lua tests/canvas_view.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/canvas_lib.lua")
package.path = L.ROOT .. "/hosts/?.lua;" .. package.path

local S = require("eink.canvas.scene")
local C = require("eink.canvas.camera")
local G = require("eink.canvas.geom")
local A = require("eink.canvas.arrange")
local R = require("eink.canvas.refresh")
local Tl = require("eink.canvas.tilt")
local cache = require("koreader.canvas.cache")
local render = require("koreader.canvas.render")
local viewer = require("koreader.canvas.viewer")
local input = require("koreader.canvas.input")

local T = L.suite("canvas_view")
local ok = T.ok

-- Fake bitmaps: whole-number pixels, 0 is paper. -----------------------------------------

local FB = { COLOR_WHITE = 0, TYPE_BB8 = "bb8", live = 0 }
local BBm = {}
BBm.__index = BBm
function FB.new(w, h, ty)
  local b = setmetatable({ w = w, h = h, type = ty, px = {} }, BBm)
  for i = 1, w * h do b.px[i] = 0 end
  FB.live = FB.live + 1
  return b
end
function FB.Color8(v) return 1000000 + v end
function BBm:getWidth() return self.w end
function BBm:getHeight() return self.h end
function BBm:free()
  if not self.freed then FB.live = FB.live - 1 end
  self.freed = true
end
function BBm:get(x, y) return self.px[y * self.w + x + 1] end
function BBm:fill(c) for i = 1, self.w * self.h do self.px[i] = c end end
function BBm:paintRect(x, y, w, h, c)
  local x0, y0 = math.max(0, x), math.max(0, y)
  local x1, y1 = math.min(self.w, x + w), math.min(self.h, y + h)
  for yy = y0, y1 - 1 do
    local row = yy * self.w + 1
    for xx = x0, x1 - 1 do self.px[row + xx] = c end
  end
end
local function clip(len, d, s, dsize, ssize)
  if d < 0 then s = s - d; len = len + d; d = 0 end
  if s < 0 then d = d - s; len = len + s; s = 0 end
  len = math.min(len, dsize - d, ssize - s)
  return len, d, s
end
function BBm:blitFrom(src, dx, dy, sx, sy, w, h)
  assert(src ~= self, "a blit onto itself")
  assert(not src.freed and not self.freed, "a freed bitmap")
  w, dx, sx = clip(w, dx, sx, self.w, src.w)
  h, dy, sy = clip(h, dy, sy, self.h, src.h)
  if w <= 0 or h <= 0 then return end
  for yy = 0, h - 1 do
    local drow, srow = (dy + yy) * self.w + dx + 1, (sy + yy) * src.w + sx + 1
    for xx = 0, w - 1 do self.px[drow + xx] = src.px[srow + xx] end
  end
end

-- A card's pixels: unique per card and per local point, never paper.
local index_of = {}
local function card_pixel(id, lx, ly) return index_of[id] * 100000 + ly * 300 + lx + 1 end

local renders = 0
local function render_card(c)
  renders = renders + 1
  local pr = G.paint_rect(c)
  local b = FB.new(math.ceil(pr.w), math.ceil(pr.h), "bb8")
  for y = 0, b.h - 1 do
    for x = 0, b.w - 1 do b.px[y * b.w + x + 1] = card_pixel(c.id, x, y) end
  end
  return b, b.w * b.h
end

local function make_scene(n, seed)
  local r = L.rng(seed)
  local scene = S.new()
  local list = {}
  for i = 1, n do list[i] = { w = r.int(60, 200), h = r.int(40, 260), bleed = { l = 3, t = 3, r = 5, b = 5 } } end
  local spots = A.columns(list, { x = 0, y = 0, cols = 5, gap = 12 })
  for i, e in ipairs(list) do
    local id = "c" .. i
    index_of[id] = i
    S.add(scene, { id = id, x = spots[i].x, y = spots[i].y, w = e.w, h = e.h, bleed = e.bleed, page = {} })
  end
  return scene
end

-- The oracle: what view pixel (x, y) must show at camera cam.
local function oracle(scene, cam, x, y, cached)
  local cx, cy = C.to_canvas(cam, x + cam.ox, y + cam.oy)
  for i = #scene.cards, 1, -1 do
    local c = scene.cards[i]
    if not cached or cached[c.id] then
      local pr = G.paint_rect(c)
      local bx, by = c.x + pr.x, c.y + pr.y
      if cx >= bx and cy >= by and cx < bx + math.ceil(pr.w) and cy < by + math.ceil(pr.h) then
        return card_pixel(c.id, cx - bx, cy - by)
      end
    end
  end
  return 0
end

local function mismatches(scene, view, cam)
  local bad = 0
  for y = 0, view.bb.h - 1 do
    for x = 0, view.bb.w - 1 do
      if view.bb:get(x, y) ~= oracle(scene, cam, x, y) then bad = bad + 1 end
    end
  end
  return bad
end

local function same(a, b)
  if a.w ~= b.w or a.h ~= b.h then return false end
  for i = 1, a.w * a.h do
    if a.px[i] ~= b.px[i] then return false end
  end
  return true
end

local VIEW = { x = 0, y = 32, w = 240, h = 192 }
local SCREEN = { x = 0, y = 0, w = 240, h = 256 }

local function new_cam(x, y)
  return C.new{ x = x or 0, y = y or 0, w = VIEW.w, h = VIEW.h, ox = VIEW.x, oy = VIEW.y }
end

-- render.lua --------------------------------------------------------------------------------

do
  local scene = make_scene(40, 11)
  local c = cache.new{ render = render_card, budget = 1e9 }
  for _, card in ipairs(scene.cards) do c:render(card) end
  local v = render.new{ BB = FB, type = "rgb", scene = scene, cache = c }
  local cam = new_cam(-20, -10)
  local st = v:full(cam)
  ok("full compose: one strip, cards blitted", st.full and st.strips == 1 and st.blits > 0)
  ok("full compose matches the oracle", mismatches(scene, v, v.cam) == 0)
  local r = L.rng(5)
  local bad, b = nil, S.bounds(scene)
  for i = 1, 120 do
    local nc = new_cam(v.cam.x, v.cam.y)
    local big = r.f() < 0.1
    nc.x = nc.x + (big and r.int(-600, 600) or r.int(-80, 80))
    nc.y = nc.y + (big and r.int(-600, 600) or r.int(-80, 80))
    C.clamp(nc, b)
    nc.x, nc.y = math.floor(nc.x), math.floor(nc.y)
    v:pan_to(nc)
    local m = mismatches(scene, v, nc)
    if m > 0 then bad = string.format("step %d at %d,%d: %d pixels", i, nc.x, nc.y, m); break end
  end
  ok("120 random pans (shift + strips, some jumps): no seams, no leftovers", bad == nil, bad)
  local fresh = render.new{ BB = FB, type = "rgb", scene = scene, cache = c }
  fresh:full(v.cam)
  ok("a shifted view equals a fresh compose", same(v.bb, fresh.bb))
  fresh:free()
  -- Missing cards: an outline, listed once.
  local empty = cache.new{ render = render_card }
  local v2 = render.new{ BB = FB, type = "rgb", scene = scene, cache = empty, grey = 7 }
  local st2 = v2:full(new_cam(0, 0))
  local outlined = 0
  for i = 1, v2.bb.w * v2.bb.h do if v2.bb.px[i] == 7 then outlined = outlined + 1 end end
  ok("uncached cards: listed as missing, no blits", #st2.missing > 0 and st2.blits == 0)
  ok("uncached cards: outlined in grey", outlined > 0)
  local ids = {}
  local dup = false
  for _, m in ipairs(st2.missing) do
    if ids[m.id] then dup = true end
    ids[m.id] = true
  end
  ok("each missing card listed once", not dup)
  -- area() after a render brings the card in.
  local first = st2.missing[1]
  empty:render(first)
  v2:area(v2:view_rect(first.pb))
  local shown = false
  for y = 0, v2.bb.h - 1 do
    for x = 0, v2.bb.w - 1 do
      if v2.bb:get(x, y) == oracle(scene, v2.cam, x, y) and v2.bb:get(x, y) ~= 0 then shown = true end
    end
  end
  ok("area() composes a card rendered later", shown)
  local still = v:pan_to(new_cam(v.cam.x, v.cam.y))
  ok("no move: nothing composed", still.strips == 0)
  v:free()
  v2:free()
  ok("view_rect off screen is nil", v:view_rect({ x = 1e6, y = 0, w = 1, h = 1 }) == nil)
end

-- cache.lua ---------------------------------------------------------------------------------

do
  local scene = make_scene(12, 3)
  local before = FB.live
  local c = cache.new{ render = render_card, budget = 60000 }
  local a, b2, d = scene.cards[1], scene.cards[2], scene.cards[3]
  ok("miss before a render", c:get(a) == nil)
  c:render(a)
  ok("hit after it", c:get(a) ~= nil)
  local bytes = c.bytes
  ok("bytes counted", bytes > 0)
  a.page.rev = 1
  ok("a new page rev is a miss", c:get(a) == nil and c.bytes == 0)
  c:render(a)
  S.resize(scene, a.id, a.w + 10, a.h)
  ok("a new size is a miss", c:get(a) == nil)
  c:render(a); c:render(b2); c:render(d)
  for _, card in ipairs(scene.cards) do c:render(card) end
  c:trim({ [a.id] = true })
  ok("trim: within the budget", c.bytes <= c.budget, c.bytes)
  ok("trim: the pinned card stays", c:get(a) ~= nil)
  ok("trim: something was evicted", c:stats().evicted > 0)
  c:get(scene.cards[12])
  c:clear()
  ok("clear frees everything", c.bytes == 0 and FB.live == before)
  local bad = cache.new{ render = function() error("no font") end }
  local bb, why = bad:render(a)
  ok("a failing render: nil and why, counted", bb == nil and tostring(why):find("no font") and bad:stats().failed == 1)
  local lru = cache.new{ render = render_card, budget = 1e9 }
  lru:render(scene.cards[4]); lru:render(scene.cards[5]); lru:render(scene.cards[6])
  lru:get(scene.cards[4])
  lru.budget = lru.bytes - 1
  lru:trim({})
  ok("LRU: the least recently used goes first", lru:has(scene.cards[4].id) and not lru:has(scene.cards[5].id))
  lru:clear()
end

-- viewer.lua ----------------------------------------------------------------------------------

local clock, timers, seq = 0, {}, 0
local function after(s, fn)
  seq = seq + 1
  timers[#timers + 1] = { at = clock + s, fn = fn, n = seq }
end
local function advance(to)
  while true do
    table.sort(timers, function(a, b) return a.at < b.at or (a.at == b.at and a.n < b.n) end)
    local f = timers[1]
    if not f or f.at > to then break end
    table.remove(timers, 1)
    clock = math.max(clock, f.at)
    f.fn()
  end
  clock = to
end

local function make_viewer(o)
  o = o or {}
  clock, timers = 0, {}
  local scene = o.scene or make_scene(40, 11)
  local c = cache.new{ render = render_card, budget = o.budget or 1e9 }
  if not o.cold then for _, card in ipairs(scene.cards) do c:render(card) end end
  local view = render.new{ BB = FB, type = "rgb", scene = scene, cache = c }
  local cam = new_cam(o.x or 100, o.y or 100)
  local log = { refresh = {}, settled = 0 }
  local near = false
  log.calls = {}
  local function note(name) return function(...) log.calls[#log.calls + 1] = { name, ... } end end
  local vw = viewer.new{
    scene = scene, cam = cam, view = view, cache = c, screen = SCREEN,
    settle = o.settle, now = function() return clock end, after = after,
    pen_near = function() return near end,
    hit = o.hit and function(x, y)
      local cx, cy = C.to_canvas(cam, x, y)
      local card = S.hit(scene, cx, cy, 0)
      return card and card.id or nil
    end or nil,
    linked = function(id) return S.linked(scene, id) end,
    pen_tip_hold = o.pen_tip_hold,
    out = {
      refresh = function(mode, rect, kind)
        log.refresh[#log.refresh + 1] = { t = clock, mode = mode, rect = rect, kind = kind }
      end,
      settled = function() log.settled = log.settled + 1 end,
      log = function() end,
      select = note("select"), tap = note("tap"), cancel_ink = note("cancel_ink"),
      lifted = note("lifted"), dropped = note("dropped"), delete = note("delete"), turned = note("turned"),
    },
  }
  vw:open()
  return { vw = vw, scene = scene, cam = cam, view = view, cache = c, log = log,
    near = function(v) near = v end }
end

-- A finger drag from (x, y) by (dx, dy) over `dur` s, a move every `dt` s, then (unless hold) a lift.
local function drag(h, x, y, dx, dy, dur, dt, hold)
  dt = dt or 0.02
  local tr = input.new()
  local function feed(g)
    for _, ev in ipairs(tr:events(g, clock)) do h.vw:input(ev) end
  end
  feed({ ges = "touch", pos = { x = x, y = y } })
  local n = math.floor(dur / dt)
  local moved = false
  for i = 1, n do
    advance(clock + dt)
    local px, py = x + dx * i / n, y + dy * i / n
    if moved or math.abs(px - x) >= 66 or math.abs(py - y) >= 66 then
      moved = true
      feed({ ges = "pan", pos = { x = px, y = py }, start_pos = { x = x, y = y } })
    end
  end
  if not hold then feed({ ges = "pan_release", pos = { x = x + dx, y = y + dy } }) end
end

local function frames(h)
  local out = {}
  for _, r in ipairs(h.log.refresh) do if r.kind == "pan" then out[#out + 1] = r end end
  return out
end
local function settles(h)
  local out = {}
  for _, r in ipairs(h.log.refresh) do if r.kind == "settle" then out[#out + 1] = r end end
  return out
end

for _, mode in ipairs({ "partial", "ui" }) do
  local h = make_viewer({ settle = mode })
  local x0, y0 = h.cam.x, h.cam.y
  drag(h, 120, 120, -100, -150, 1.2)
  local t_up = clock
  advance(clock + 2)
  local f, s = frames(h), settles(h)
  ok(mode .. ": several A2 frames", #f >= 3, #f)
  local gap_ok = true
  for i = 2, #f do
    if f[i].t - f[i - 1].t < R.T.PAN_FRAME_MS / 1000 - 1e-9 then gap_ok = false end
  end
  ok(mode .. ": frames at least PAN_FRAME_MS apart (one in flight)", gap_ok)
  local all_a2 = true
  for _, r in ipairs(f) do
    if r.mode ~= "a2" or r.rect.y ~= VIEW.y or r.rect.h ~= VIEW.h or r.rect.w ~= VIEW.w then all_a2 = false end
  end
  ok(mode .. ": frames are a2 of the whole view, inside the view", all_a2)
  ok(mode .. ": one settle", #s == 1)
  ok(mode .. ": the settle's mode is the setting", s[1] and s[1].mode == (mode == "ui" and "ui" or "partial"), s[1] and s[1].mode)
  ok(mode .. ": settle PAN_SETTLE after the lift and after the last frame's time",
    s[1] and s[1].t >= t_up + R.T.PAN_SETTLE - 1e-9 and s[1].t >= f[#f].t + R.T.PAN_FRAME_MS / 1000 - 1e-9)
  ok(mode .. ": the camera followed the finger", h.cam.x == x0 + 100 and h.cam.y == y0 + 150, h.cam.x .. "," .. h.cam.y)
  ok(mode .. ": the last frame shows the final camera", h.view.cam.x == h.cam.x and h.view.cam.y == h.cam.y)
  ok(mode .. ": the view matches the oracle", mismatches(h.scene, h.view, h.cam) == 0)
  ok(mode .. ": settled once (saved)", h.log.settled == 1)
  ok(mode .. ": metrics", h.vw.metrics.last and h.vw.metrics.last.frames == #f and h.vw.metrics.last.first ~= nil)
  local first_frame = f[1]
  ok(mode .. ": the first frame goes as soon as the pan starts", first_frame and first_frame.t <= t_up)
end

do -- the first frame goes in the same tick as the first pan
  local h = make_viewer()
  local tr = input.new()
  for _, ev in ipairs(tr:events({ ges = "touch", pos = { x = 100, y = 100 } }, clock)) do h.vw:input(ev) end
  advance(clock + 0.1)
  local t_pan = clock
  for _, ev in ipairs(tr:events({ ges = "pan", pos = { x = 100, y = 180 } }, clock)) do h.vw:input(ev) end
  local f = frames(h)
  ok("first frame at once (no wait for a timer)", #f == 1 and f[1].t == t_pan)
end

do -- a finger resting mid-pan: no settle
  local h = make_viewer()
  drag(h, 120, 120, 0, -120, 0.6, 0.02, true)
  advance(clock + 3)
  ok("finger resting: frames but no settle", #frames(h) >= 1 and #settles(h) == 0)
end

do -- palm: a finger landing while the pen is near does nothing
  local h = make_viewer()
  local x0, y0 = h.cam.x, h.cam.y
  h.near(true)
  drag(h, 120, 120, -120, -120, 1)
  advance(clock + 2)
  ok("palm: no frame, no settle", #h.log.refresh == 0)
  ok("palm: the camera stays", h.cam.x == x0 and h.cam.y == y0)
end

do -- the pen arrives mid-pan: the camera goes back
  local h = make_viewer()
  local x0, y0 = h.cam.x, h.cam.y
  local tr = input.new()
  local function feed(g) for _, ev in ipairs(tr:events(g, clock)) do h.vw:input(ev) end end
  feed({ ges = "touch", pos = { x = 100, y = 100 } })
  advance(clock + 0.1)
  feed({ ges = "pan", pos = { x = 100, y = 20 } })
  ok("pan moved the camera", h.cam.y ~= y0)
  h.near(true)
  advance(clock + 0.05)
  feed({ ges = "pan", pos = { x = 100, y = 10 } })
  advance(clock + 2)
  ok("pen near mid-pan: camera back where the contact started", h.cam.x == x0 and h.cam.y == y0)
  ok("pen near mid-pan: one settle", #settles(h) == 1)
  ok("the view shows the start again", mismatches(h.scene, h.view, h.cam) == 0)
  ok("metrics say cancelled", h.vw.metrics.last and h.vw.metrics.last.cancelled == true)
end

do -- a second finger cancels the contact (no two-finger pan, D3)
  local h = make_viewer()
  local x0, y0 = h.cam.x, h.cam.y
  local tr = input.new()
  local function feed(g) for _, ev in ipairs(tr:events(g, clock)) do h.vw:input(ev) end end
  feed({ ges = "touch", pos = { x = 100, y = 100 } })
  advance(clock + 0.05)
  feed({ ges = "two_finger_pan", pos = { x = 100, y = 10 } })
  advance(clock + 0.05)
  feed({ ges = "two_finger_pan_release", pos = { x = 100, y = 5 } })
  advance(clock + 2)
  ok("two fingers: no pan", h.cam.x == x0 and h.cam.y == y0 and #frames(h) == 0)
end

do -- page buttons
  local h = make_viewer()
  local y0 = h.cam.y
  h.vw:panBy(0, -150)
  advance(clock + 2)
  ok("panBy: one frame and one settle", #frames(h) == 1 and #settles(h) == 1)
  ok("panBy: the camera moved", h.cam.y == y0 + 150)
  ok("panBy: the view matches", mismatches(h.scene, h.view, h.cam) == 0)
end

do -- the camera cannot leave the content
  local h = make_viewer()
  drag(h, 120, 120, 5000, 5000, 0.5)
  advance(clock + 2)
  local v = C.view(h.cam)
  ok("clamped: some content stays in view", G.intersect(v, G.inflate(S.bounds(h.scene), v.w * 0.3)) ~= nil)
end

do -- cold cache: cards drawn when nothing moves, never during a pan
  renders = 0
  local h = make_viewer({ cold = true, x = 0, y = 0 })
  local opened = renders
  ok("open: the cards in view are drawn at once", opened > 0 and #h.vw:inView() > 0)
  local in_view_cached = true
  for _, c in ipairs(h.vw:inView()) do if not h.cache:get(c) then in_view_cached = false end end
  ok("open: every card in view cached", in_view_cached)
  local during
  local tr = input.new()
  local function feed(g) for _, ev in ipairs(tr:events(g, clock)) do h.vw:input(ev) end end
  feed({ ges = "touch", pos = { x = 120, y = 200 } })
  local r0 = renders
  for i = 1, 40 do
    advance(clock + 0.02)
    feed({ ges = "pan", pos = { x = 120, y = 200 - 8 * i } })
  end
  during = renders - r0
  feed({ ges = "pan_release", pos = { x = 120, y = -120 } })
  ok("no card is drawn while the finger moves", during == 0, during)
  advance(clock + 10)
  ok("after the settle the missing cards are drawn", renders > r0)
  local cached = true
  for _, c in ipairs(h.vw:inView()) do if not h.cache:get(c) then cached = false end end
  ok("after the idle work every card in view is cached", cached)
  ok("the view then matches the oracle", mismatches(h.scene, h.view, h.cam) == 0)
  local ui = 0
  for _, r in ipairs(h.log.refresh) do if r.mode == "ui" and r.kind == "stream" then ui = ui + 1 end end
  ok("drawn cards are refreshed with ui", ui > 0)
end

do -- a small budget: the cards on screen are never evicted
  local h = make_viewer({ cold = true, budget = 30000, x = 0, y = 0 })
  for k = 1, 4 do
    drag(h, 120, 120, -40 * k, -60, 0.5)
    advance(clock + 6)
  end
  local ok_view = true
  for _, c in ipairs(h.vw:inView()) do if not h.cache:get(c) then ok_view = false end end
  ok("small budget: the cards in view stay cached", ok_view)
  ok("small budget: the view matches", mismatches(h.scene, h.view, h.cam) == 0)
end

do -- a long random session: after every settle the view is exact
  local h = make_viewer({ budget = 1e9 })
  local r = L.rng(99)
  local bad
  for i = 1, 25 do
    drag(h, r.int(20, 220), r.int(40, 200), r.int(-300, 300), r.int(-300, 300), r.num(0.2, 1.2), r.pick({ 0.01, 0.02, 0.05 }))
    advance(clock + 1)
    local m = mismatches(h.scene, h.view, h.cam)
    if m > 0 or h.view.cam.x ~= h.cam.x or h.view.cam.y ~= h.cam.y then bad = i .. ": " .. m; break end
  end
  ok("25 random pans: view exact after each settle", bad == nil, bad)
  local f = frames(h)
  local gap_ok = true
  for i = 2, #f do
    if f[i].t - f[i - 1].t < R.T.PAN_FRAME_MS / 1000 - 1e-9 then gap_ok = false end
  end
  ok("25 random pans: never two frames within PAN_FRAME_MS", gap_ok)
  h.vw:close()
  local n = #h.log.refresh
  advance(clock + 5)
  ok("closed: nothing more is sent", #h.log.refresh == n)
end

-- Select and drag (phase P4) ---------------------------------------------------------------

local function calls(h, name)
  local out = {}
  for _, c in ipairs(h.log.calls) do if c[1] == name then out[#out + 1] = c end end
  return out
end
local function kinds(h, kind)
  local out = {}
  for _, r in ipairs(h.log.refresh) do if r.kind == kind then out[#out + 1] = r end end
  return out
end
-- The screen point at the centre of card id's layout box.
local function centre(h, id)
  local c = S.get(h.scene, id)
  local x, y = C.to_screen(h.cam, c.x + c.w / 2, c.y + c.h / 2)
  return math.floor(x), math.floor(y)
end
-- A card whose centre is in the view, the largest one.
local function card_in_view(h)
  local best
  for _, c in ipairs(h.scene.cards) do
    local x, y = centre(h, c.id)
    if x > VIEW.x + 30 and x < VIEW.x + VIEW.w - 30 and y > VIEW.y + 30 and y < VIEW.y + VIEW.h - 30
      and (not best or c.w * c.h > best.w * best.h) then
      best = c
    end
  end
  return best
end
-- One finger: down at x, y, held `still` s, then moved by dx, dy over `dur` s, then up.
local function finger(h, x, y, still, dx, dy, dur)
  h.vw:input({ src = "finger", phase = "down", x = x, y = y, t = clock, slot = 0 })
  advance(clock + still)
  local n = math.max(1, math.floor(dur / 0.02))
  for i = 1, n do
    advance(clock + 0.02)
    h.vw:input({ src = "finger", phase = "move", x = x + dx * i / n, y = y + dy * i / n, t = clock, slot = 0 })
  end
  h.vw:input({ src = "finger", phase = "up", x = x + dx, y = y + dy, t = clock, slot = 0 })
end

-- A screen point on empty canvas (no card under it), or nil.
local function empty_spot(h)
  for y = VIEW.y + 40, VIEW.y + VIEW.h - 40, 7 do
    for x = VIEW.x + 40, VIEW.x + VIEW.w - 40, 7 do
      if h.vw.ctx.hit(x, y) == nil then return x, y end
    end
  end
end
-- A double tap at x, y: by finger (then TAP_DELAY passes) or by the pen tip.
local function dtap(h, x, y, src)
  src = src or "finger"
  for i = 1, 2 do
    h.vw:input({ src = src, phase = "down", x = x, y = y, t = clock, slot = 0 })
    advance(clock + 0.05)
    h.vw:input({ src = src, phase = "up", x = x, y = y, t = clock, slot = 0 })
    if i == 1 then advance(clock + 0.15) end
  end
  advance(clock + 1)
end

do -- the rotate handle (P9): a finger on the carried card's knob turns it (drag frames), the lift reports it
  local h = make_viewer({ hit = true, x = 0, y = 0, settle = "full" })
  local c = card_in_view(h)
  local cx, cy = centre(h, c.id)
  finger(h, cx, cy, 0.6, 0, 0, 0.1)
  advance(clock + 1)
  ok("the card is carried", h.vw:carrying() and h.vw.selected == c.id and h.view.knob == true)
  local kx, ky = C.to_screen(h.cam, Tl.knob(c))
  ok("the knob is the selection's rotate handle", select(2, h.vw.ctx.hit(kx, ky)) == "turn")
  -- the finger goes round the centre from above it to its right: a quarter turn clockwise
  local ox, oy = C.to_screen(h.cam, c.x + c.w / 2, c.y + c.h / 2)
  local rad = oy - ky
  local drags0 = #kinds(h, "drag")
  h.vw:input({ src = "finger", phase = "down", x = kx, y = ky, t = clock, slot = 0 })
  for i = 1, 10 do
    advance(clock + 0.05)
    local a = (i * 9 - 90) * math.pi / 180
    h.vw:input({ src = "finger", phase = "move", x = ox + rad * math.cos(a), y = oy + rad * math.sin(a), t = clock, slot = 0 })
  end
  h.vw:input({ src = "finger", phase = "up", x = ox + rad, y = oy, t = clock, slot = 0 })
  advance(clock + 1)
  ok("a quarter turn", math.abs(c.rot - 90) < 1e-6, c.rot)
  ok("its paint box turned with it", math.abs(c.pb.w - G.paint_box(c).w) == 0 and c.pb.h >= c.w)
  local tr = calls(h, "turned")
  ok("the lift reports the angle", #tr == 1 and tr[1][2] == c.id and math.abs(tr[1][3] - 90) < 1e-6)
  ok("drag frames while it turned", #kinds(h, "drag") > drags0, #kinds(h, "drag") - drags0)
  ok("still carried, not moved", h.vw:carrying() and h.vw.drag.dx == 0 and h.vw.drag.dy == 0)
  -- a palm (the pen comes near) during a turn puts the angle back
  kx, ky = C.to_screen(h.cam, Tl.knob(c))
  h.vw:input({ src = "finger", phase = "down", x = kx, y = ky, t = clock, slot = 0 })
  advance(clock + 0.05)
  h.vw:input({ src = "finger", phase = "move", x = ox, y = oy + rad, t = clock, slot = 0 })
  ok("turning", math.abs(c.rot - 90) > 1)
  h.vw:input({ src = "tip", phase = "down", x = VIEW.x + 5, y = VIEW.y + 5, t = clock })
  ok("a palm puts the angle back", math.abs(c.rot - 90) < 1e-6 and #calls(h, "turned") == 1, c.rot)
  h.vw:input({ src = "tip", phase = "up", x = VIEW.x + 5, y = VIEW.y + 5, t = clock })
  advance(clock + 2)
  -- dropped tilted: it stays tilted where it shows
  dtap(h, cx, cy)
  ok("dropped, still tilted", not h.vw:carrying() and math.abs(c.rot - 90) < 1e-6 and #calls(h, "dropped") == 1)
end

local RMT = require("eink.canvas.remove").T
do -- decision B (user, 14 Dec): on a tilted card the delete mark sits at its turned top-right corner
  local h = make_viewer({ hit = true, x = 0, y = 0, settle = "full" })
  local c = card_in_view(h)
  local cv = C.view(h.cam)
  S.resize(h.scene, c.id, 60, 40)
  S.move(h.scene, c.id, cv.x + cv.w / 2 - c.w / 2, cv.y + cv.h / 2 - c.h / 2)
  S.rotate(h.scene, c.id, -20)
  h.vw:recompose()
  local cx, cy = centre(h, c.id)
  finger(h, cx, cy, 0.6, 0, 0, 0.1)
  advance(clock + 1)
  local tr = Tl.outline(c, nil, render.MARK_REACH)[2]
  local tx, ty = C.to_screen(h.cam, tr.x, tr.y)
  local v = C.screen_view(h.cam)
  local x = h.vw.cross and C.rect_to_screen(h.cam, h.vw.cross)
  local n, row = RMT.HIT, RMT.ROW
  ok("the turned corner is well in the view (the test's premise)", G.contains(G.inflate(v, -RMT.HIT / 2), tx, ty), tx .. "," .. ty)
  ok("tilted: the delete mark is centred on the turned top-right corner (within a row)",
    x and math.abs(x.x + n / 2 - tx) <= row and math.abs(x.y + n / 2 - ty) <= row,
    x and string.format("%d,%d vs corner %.0f,%.0f", x.x + n / 2, x.y + n / 2, tx, ty))
  ok("tilted: HIT px on the rows, inside the view", x and x.w == n and G.inside(x, v) and (x.y - v.y) % row == 0)
  dtap(h, cx, cy)
  advance(clock + 1)
end

do -- carry mode: a held finger picks a card up; it stays up; a double tap drops it in the scene, with one flash
  local h = make_viewer({ hit = true, x = 0, y = 0, settle = "full" })
  local c = card_in_view(h)
  local x0, y0, z0 = c.x, c.y, S.z(h.scene, c.id)
  local cx, cy = centre(h, c.id)
  local cam0 = { x = h.cam.x, y = h.cam.y }
  finger(h, cx, cy, 0.6, 40, 30, 1.0)
  advance(clock + 2)
  local sel, lifted = calls(h, "select"), calls(h, "lifted")
  ok("hold: the card is selected and picked up", sel[1] and sel[1][2] == c.id and lifted[1] and lifted[1][2][1] == c.id
    and h.vw:carrying())
  ok("the finger's lift does not drop it (carry mode)", #calls(h, "dropped") == 0 and c.x == x0 and h.vw.drag.dx == 40
    and h.vw.drag.dy == 30)
  local d = kinds(h, "drag")
  local gap_ok, all_a2, inside = true, true, true
  for i, r in ipairs(d) do
    if r.mode ~= "a2" then all_a2 = false end
    if i > 1 and r.t - d[i - 1].t < R.T.DRAG_FRAME_MS / 1000 - 1e-9 then gap_ok = false end
    if r.rect.y < VIEW.y or r.rect.y + r.rect.h > VIEW.y + VIEW.h or r.rect.y % 16 ~= 0 then inside = false end
  end
  ok("drag frames: A2, at least DRAG_FRAME_MS apart", #d >= 2 and all_a2 and gap_ok, #d)
  ok("drag frames stay in the view, on 16 px rows", inside)
  -- The delete mark: on the carried card's top-right corner, inside the view, 64 px, on 16 px rows.
  local x = h.vw.cross
  local xs = x and C.rect_to_screen(h.cam, x)
  ok("the delete mark shows, HIT px, inside the view, on 16 px rows", xs and xs.w == 64 and xs.h == 64
    and xs.x >= VIEW.x and xs.y >= VIEW.y and xs.x + 64 <= VIEW.x + VIEW.w and xs.y + 64 <= VIEW.y + VIEW.h
    and (xs.y - VIEW.y) % 16 == 0 and (xs.x - VIEW.x) % 16 == 0)
  local hx, hy = xs.x + 32, xs.y + 32
  local id, part = h.vw.ctx.hit(hx, hy)
  ok("a point in the delete mark hits it", id == c.id and part == "delete", tostring(id) .. " " .. tostring(part))
  local pid, ppart = h.vw.ctx.hit(cx + 40, cy + 30)
  ok("the carried card hits where it shows now", pid == c.id and ppart == "carried", tostring(pid) .. " " .. tostring(ppart))
  -- A single tap on empty canvas does nothing.
  local ex, ey = empty_spot(h)
  h.vw:input({ src = "finger", phase = "down", x = ex, y = ey, t = clock, slot = 0 })
  advance(clock + 0.05)
  h.vw:input({ src = "finger", phase = "up", x = ex, y = ey, t = clock, slot = 0 })
  advance(clock + 1.5)
  ok("a single tap does not drop", h.vw:carrying() and #calls(h, "dropped") == 0)
  local before = #h.log.refresh
  dtap(h, ex, ey)
  local dropped = calls(h, "dropped")
  ok("a double tap drops it where it shows (or nudged off the cards it covered)", dropped[1]
    and c.x == x0 + dropped[1][3] and c.y == y0 + dropped[1][4] and not h.vw:carrying(),
    string.format("%d,%d", c.x - x0, c.y - y0))
  local covers = false
  for _, o in ipairs(h.scene.cards) do
    if o.id ~= c.id and G.overlaps(o.pb, c.pb, 0) then covers = true end
  end
  ok("the dropped card covers no card", not covers)
  ok("and deselects; the delete mark goes", h.vw.selected == nil and h.vw.cross == nil)
  ok("the camera did not move", h.cam.x == cam0.x and h.cam.y == cam0.y)
  ok("the dropped card is on top", S.z(h.scene, c.id) == S.count(h.scene) and z0 <= S.count(h.scene))
  local after = {}
  for i = before + 1, #h.log.refresh do after[#after + 1] = h.log.refresh[i] end
  local flashes, others = 0, 0
  for _, r in ipairs(after) do
    if r.kind == "flash" and r.mode == "flashui" and r.rect.x == VIEW.x and r.rect.y == VIEW.y and r.rect.w == VIEW.w
      and r.rect.h == VIEW.h then
      flashes = flashes + 1
    elseif r.mode ~= "a2" then
      others = others + 1
    end
  end
  ok("the drop: one flashui of the whole view (setting full), no other settle", flashes == 1 and others == 0,
    flashes .. " flashes, " .. others .. " others")
  ok("after the drop the view equals the oracle", mismatches(h.scene, h.view, h.view.cam) == 0)
  -- The setting "ui": the drop's refresh of the view is ui.
  local h2 = make_viewer({ hit = true, x = 0, y = 0, settle = "ui" })
  local c2 = card_in_view(h2)
  local x2, y2 = centre(h2, c2.id)
  finger(h2, x2, y2, 0.6, 20, 0, 0.3)
  advance(clock + 1)
  local fx, fy = empty_spot(h2)
  dtap(h2, fx, fy)
  local f2 = kinds(h2, "flash")
  ok("setting ui: the drop's view refresh is ui", #f2 == 1 and f2[1].mode == "ui", #f2)
end

do -- a pan while carrying carries the card: it keeps its place on the screen
  local h = make_viewer({ hit = true, x = 0, y = 0 })
  local c = card_in_view(h)
  local cx, cy = centre(h, c.id)
  local sx0, sy0 = C.to_screen(h.cam, c.x, c.y)
  finger(h, cx, cy, 0.6, 0, 0, 0.02)
  advance(clock + 1)
  ok("picked up", h.vw:carrying())
  local camy = h.cam.y
  local ex, ey = empty_spot(h)
  drag(h, ex, VIEW.y + VIEW.h - 60, 0, -400, 1.0)
  advance(clock + 2)
  local moved = h.cam.y - camy
  ok("the finger on empty canvas panned", moved > 0, moved)
  ok("the carried card's offset follows the camera", h.vw.drag.dy == moved and h.view.lifted.dy == moved,
    tostring(h.vw.drag.dy))
  ex, ey = empty_spot(h)
  local odx, ody = h.vw.drag.dx, h.vw.drag.dy
  dtap(h, ex, ey, "tip")
  local sx, sy = C.to_screen(h.cam, c.x, c.y)
  local dd = calls(h, "dropped")[1]
  local nx, ny = dd and dd[3] - odx or 0, dd and dd[4] - ody or 0
  ok("dropped (pen double tap) at the same place on the screen (plus any nudge)", not h.vw:carrying()
    and sx == sx0 + nx and sy == sy0 + ny, string.format("%d,%d -> %d,%d, nudge %d,%d", sx0, sy0, sx, sy, nx, ny))
  ok("the view equals the oracle", mismatches(h.scene, h.view, h.view.cam) == 0)
end

do -- the cards that answer a card are carried with it (D15)
  local scene = make_scene(40, 11)
  local h0 = make_viewer({ hit = true, x = 0, y = 0, scene = scene })
  local c = card_in_view(h0)
  local other
  for _, o in ipairs(scene.cards) do if o.id ~= c.id and not other then other = o end end
  other.from = c.id
  local ox, oy = other.x, other.y
  local cx, cy = centre(h0, c.id)
  finger(h0, cx, cy, 0.6, -30, 50, 0.6)
  advance(clock + 1)
  local ex, ey = empty_spot(h0)
  dtap(h0, ex, ey)
  local d = calls(h0, "dropped")[1]
  ok("D15: both are in the drop", d and #d[2] == 2)
  ok("D15: the answer card moved with its card (or both were nudged together)", d and other.x == ox + d[3]
    and other.y == oy + d[4], string.format("%d,%d", other.x - ox, other.y - oy))
end

do -- the pen tip held still on a card picks it up (D4); the stroke it began is dropped
  local h = make_viewer({ hit = true, x = 0, y = 0 })
  local c = card_in_view(h)
  local x0 = c.x
  local cx, cy = centre(h, c.id)
  h.vw:input({ src = "tip", phase = "down", x = cx, y = cy, t = clock })
  advance(clock + 0.9)
  ok("pen tip hold: the stroke is dropped (cancel_ink), the card picked up",
    #calls(h, "cancel_ink") == 1 and calls(h, "lifted")[1] ~= nil and h.vw.selected == c.id)
  for i = 1, 10 do
    advance(clock + 0.03)
    h.vw:input({ src = "tip", phase = "move", x = cx + 6 * i, y = cy, t = clock })
  end
  h.vw:input({ src = "tip", phase = "up", x = cx + 60, y = cy, t = clock })
  advance(clock + 2)
  ok("pen drag: still carried", h.vw:carrying() and h.vw.drag.dx == 60)
  local ex, ey = empty_spot(h)
  dtap(h, ex, ey, "tip")
  ok("pen double tap: the card is put down where the pen took it", c.x == x0 + 60 or #calls(h, "dropped") == 1,
    c.x - x0)
  local h2 = make_viewer({ hit = true, x = 0, y = 0, pen_tip_hold = false })
  local c2 = card_in_view(h2)
  local x2, y2 = centre(h2, c2.id)
  h2.vw:input({ src = "tip", phase = "down", x = x2, y = y2, t = clock })
  advance(clock + 1.5)
  h2.vw:input({ src = "tip", phase = "up", x = x2, y = y2, t = clock })
  ok("pen tip hold off (the setting): nothing is lifted", #calls(h2, "lifted") == 0 and #calls(h2, "cancel_ink") == 0)
end

do -- no edge pan: a card held at the view's edge does not pan the canvas (user, 14 Dec)
  local h = make_viewer({ hit = true, x = 0, y = 0 })
  local c = card_in_view(h)
  local cx, cy = centre(h, c.id)
  local camx = h.cam.x
  h.vw:input({ src = "finger", phase = "down", x = cx, y = cy, t = clock, slot = 0 })
  advance(clock + 0.6)
  local ex = VIEW.x + VIEW.w - 10
  for i = 1, 10 do
    advance(clock + 0.02)
    h.vw:input({ src = "finger", phase = "move", x = cx + (ex - cx) * i / 10, y = cy, t = clock, slot = 0 })
  end
  advance(clock + 3)
  h.vw:input({ src = "finger", phase = "up", x = ex, y = cy, t = clock, slot = 0 })
  advance(clock + 2)
  ok("held at the edge: the canvas did not pan", h.cam.x == camx, h.cam.x - camx)
end

do -- a tap on the delete mark goes to out.delete; release ends carry mode
  local h = make_viewer({ hit = true, x = 0, y = 0 })
  local c = card_in_view(h)
  local cx, cy = centre(h, c.id)
  finger(h, cx, cy, 0.6, 0, 0, 0.02)
  advance(clock + 1)
  local xs = C.rect_to_screen(h.cam, h.vw.cross)
  h.vw:input({ src = "finger", phase = "down", x = xs.x + 30, y = xs.y + 30, t = clock, slot = 0 })
  advance(clock + 0.05)
  h.vw:input({ src = "finger", phase = "up", x = xs.x + 30, y = xs.y + 30, t = clock, slot = 0 })
  advance(clock + 1)
  local del = calls(h, "delete")
  ok("a finger tap on the delete mark: out.delete, the card still carried", del[1] and del[1][2] == c.id
    and h.vw:carrying())
  local rects = h.vw:release({ c.id })
  ok("release: carry mode, selection and mark end; it returns the rects to redraw", not h.vw:carrying()
    and h.vw.selected == nil and h.vw.cross == nil and h.vw.gs.lifted == nil and #rects >= 2)
  -- As the app deletes them: the area composed again, one refresh of the whole view.
  local area
  for _, r in ipairs(rects) do area = G.union(area, r) end
  S.remove(h.scene, c.id)
  h.vw:redraw(area, "flash")
  advance(clock + 2)
  local fl = kinds(h, "flash")
  ok("a delete while carrying: one refresh of the whole view in the settle mode (here partial; the carry's motion ended)", #fl == 1
    and fl[1].mode == "partial" and fl[1].rect.w == VIEW.w and fl[1].rect.h == VIEW.h, #fl .. " " .. tostring(fl[1] and fl[1].mode))
  ok("after the delete the view equals the oracle", mismatches(h.scene, h.view, h.view.cam) == 0)
  -- The card near the view's right edge: the mark is moved inside the view.
  local sc = S.new()
  index_of.edge = 99
  S.add(sc, { id = "edge", x = 150, y = 60, w = 200, h = 80, page = {} })
  local h2 = make_viewer({ hit = true, x = 0, y = 0, scene = sc })
  local right = S.get(sc, "edge")
  if right then
    h2.vw:select(right.id)
    local s2 = h2.vw.cross and C.rect_to_screen(h2.cam, h2.vw.cross)
    ok("a corner off screen: the mark is clamped into the view", s2 and s2.x + s2.w <= VIEW.x + VIEW.w and s2.x >= VIEW.x)
  else
    ok("a card off the right edge exists for the clamp check", false)
  end
end

do -- a move read late (behind a long render) but made before the hold time pans, never selects
  local h = make_viewer({ hit = true, x = 0, y = 0 })
  local c = card_in_view(h)
  local cx, cy = centre(h, c.id)
  local camx = h.cam.x
  local t0 = clock
  h.vw:input({ src = "finger", phase = "down", x = cx, y = cy, t = t0, slot = 0 })
  clock = t0 + 0.8 -- the loop was busy: nothing ran, the moves wait
  for i = 1, 6 do
    h.vw:input({ src = "finger", phase = "move", x = cx - 15 * i, y = cy, t = t0 + 0.02 * i, slot = 0 })
  end
  h.vw:input({ src = "finger", phase = "up", x = cx - 90, y = cy, t = t0 + 0.13, slot = 0 })
  advance(clock + 2)
  ok("a late-read move made before the hold time pans", h.cam.x ~= camx and h.vw.selected == nil
    and #calls(h, "lifted") == 0, tostring(h.vw.selected))
end

do -- a finger that moves at once on a card pans (D3); a palm during a carry drag puts the card back where it was
  local h = make_viewer({ hit = true, x = 0, y = 0 })
  local c = card_in_view(h)
  local cx, cy = centre(h, c.id)
  local camx = h.cam.x
  finger(h, cx, cy, 0.0, -90, 0, 0.5)
  advance(clock + 2)
  ok("a moving finger on a card pans", h.cam.x ~= camx and #calls(h, "lifted") == 0, h.cam.x - camx)
  local x0, y0 = c.x, c.y
  cx, cy = centre(h, c.id)
  h.vw:input({ src = "finger", phase = "down", x = cx, y = cy, t = clock, slot = 0 })
  advance(clock + 0.6)
  for i = 1, 10 do
    advance(clock + 0.02)
    h.vw:input({ src = "finger", phase = "move", x = cx + 5 * i, y = cy, t = clock, slot = 0 })
  end
  h.near(true)
  advance(clock + 0.02)
  h.vw:input({ src = "finger", phase = "move", x = cx + 60, y = cy, t = clock, slot = 0 })
  h.near(false)
  advance(clock + 2)
  ok("palm during a carry drag: the card goes back, still carried", h.vw:carrying() and h.vw.drag.dx == 0
    and h.vw.drag.dy == 0)
  local ex, ey = empty_spot(h)
  dtap(h, ex, ey)
  ok("then dropped in its old place", c.x == x0 and c.y == y0)
  ok("the view equals the oracle once settled", mismatches(h.scene, h.view, h.view.cam) == 0)
end

-- input.lua -----------------------------------------------------------------------------------

do
  local tr = input.new()
  local function names(list)
    local t = {}
    for i, e in ipairs(list) do t[i] = e.phase end
    return table.concat(t, ",")
  end
  ok("touch: down", names(tr:events({ ges = "touch", pos = { x = 1, y = 2 } }, 1)) == "down")
  ok("pan: move", names(tr:events({ ges = "pan", pos = { x = 1, y = 90 } }, 1.1)) == "move")
  ok("pan_release: move, up", names(tr:events({ ges = "pan_release", pos = { x = 1, y = 99 } }, 1.2)) == "move,up")
  tr:events({ ges = "touch", pos = { x = 1, y = 2 } }, 2)
  local sw = tr:events({ ges = "swipe", pos = { x = 1, y = 2 }, end_pos = { x = 300, y = 2 } }, 2.2)
  ok("swipe: move to end_pos, up", names(sw) == "move,up" and sw[1].x == 300)
  tr:events({ ges = "touch", pos = { x = 5, y = 5 } }, 3)
  ok("hold after a touch: nothing (the machine times holds)", names(tr:events({ ges = "hold", pos = { x = 5, y = 5 } }, 3.5)) == "")
  ok("hold_pan: move", names(tr:events({ ges = "hold_pan", pos = { x = 5, y = 90 } }, 3.6)) == "move")
  ok("hold_release: move, up", names(tr:events({ ges = "hold_release", pos = { x = 5, y = 95 } }, 3.7)) == "move,up")
  ok("a tap without touch: down, up", names(tr:events({ ges = "tap", pos = { x = 5, y = 5 } }, 4)) == "down,up")
  tr:events({ ges = "touch", pos = { x = 5, y = 5 } }, 5)
  ok("tap after touch: up", names(tr:events({ ges = "tap", pos = { x = 5, y = 5 } }, 5.1)) == "up")
  tr:events({ ges = "touch", pos = { x = 5, y = 5 } }, 6)
  ok("two fingers: cancel", names(tr:events({ ges = "two_finger_pan", pos = { x = 5, y = 50 } }, 6.1)) == "cancel")
  ok("two fingers: then nothing", #tr:events({ ges = "two_finger_pan", pos = { x = 5, y = 60 } }, 6.2) == 0)
  tr:events({ ges = "two_finger_pan_release", pos = { x = 5, y = 60 } }, 6.3)
  ok("after two fingers: a new touch is down", names(tr:events({ ges = "touch", pos = { x = 9, y = 9 } }, 7)) == "down")
  ok("a touch while down: cancel, down", names(tr:events({ ges = "touch", pos = { x = 9, y = 9 } }, 7.1)) == "cancel,down")
  ok("junk: nothing", #tr:events(nil, 1) == 0 and #tr:events({ ges = "pan" }, 1) == 0 and #tr:events({ ges = 3 }, 1) == 0)
  local all_slot0 = true
  for _, e in ipairs(sw) do if e.slot ~= 0 or e.src ~= "finger" then all_slot0 = false end end
  ok("events are finger contacts in slot 0", all_slot0)
end

T.done()
