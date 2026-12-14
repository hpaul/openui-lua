-- Checks hosts/koreader/canvas/card.lua without KOReader (fake painter and
-- bitmaps, tests/fake_koreader.lua): content-sized width (D6: FIT between
-- 320 and 800 px), a fixed width kept, a layout failure logged once and
-- shown as an error card (never an empty card), paint margins that cover the
-- layout's paint boxes and the ink, and render() keeping the scene in step.
-- The layout is the real e-ink layout, with the Clay module built for this
-- runtime (tools/clay/build.sh mac) when there is one.
--
-- Usage: luajit tests/canvas_card.lua   or   lua tests/canvas_card.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/canvas_lib.lua")
package.path = L.ROOT .. "/hosts/?.lua;" .. L.ROOT .. "/tests/?.lua;" .. package.path
local build = jit and "luajit" or (_VERSION == "Lua 5.5" and "lua" or nil)
if build then package.cpath = L.ROOT .. "/build/clay/" .. build .. "/?.so;" .. package.cpath end

require("fake_koreader").install()
local warns = {}
package.preload["logger"] = function()
  return {
    warn = function(...)
      local t = {}
      for i = 1, select("#", ...) do t[#t + 1] = tostring(select(i, ...)) end
      warns[#warns + 1] = table.concat(t, " ")
    end,
    info = function() end, dbg = function() end,
  }
end
-- Bitmaps that only remember their size.
package.preload["ffi/blitbuffer"] = function()
  local BB = { TYPE_BB8 = 8, COLOR_WHITE = 0xFF, COLOR_BLACK = 0, COLOR_GRAY = 0x80 }
  function BB.new(w, h, t)
    return { w = w, h = h, t = t, getWidth = function(s) return s.w end, getHeight = function(s) return s.h end,
      fill = function() end, paintRect = function() end, free = function(s) s.freed = true end }
  end
  return BB
end

-- The paper app's page sizes (the real module needs KOReader's widgets).
package.preload["koreader.paper_app"] = function() return { SCALE = 1.0, SPACE = 0.85, CHROME = 0.85, STATUS = 0.75 } end

local openui = require("openui")
local S = require("eink.canvas.scene")
local G = require("eink.canvas.geom")
local bleed = require("eink.bleed")
local card = require("koreader.canvas.card")
local layout = require("eink.layout")

local T = L.suite("canvas_card")
local ok = T.ok

local function read(path)
  local f = assert(io.open(L.ROOT .. "/" .. path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

local lib = assert(openui.library(read("examples/library/openui-chat.json")))
local clay = pcall(require, "openui_clay")

local function covers(lay, x0, y0, x1, y1)
  local b = lay.bleed
  return -b.l <= x0 and -b.t <= y0 and lay.w + b.r >= x1 and lay.h + b.b >= y1
end

-- 1. Content-sized cards (D6).
local fixtures = { "tests/fixtures/pages/cafe/1-try.oui", "tests/fixtures/pages/gallery/1-text.oui",
  "tests/fixtures/pages/gallery/3-data.oui", "tests/fixtures/pages/gallery/6-charts.oui" }
for _, path in ipairs(fixtures) do
  local c = S.card{ id = "fx", page = { text = read(path) } }
  local lay = card.layout(c, lib)
  ok(path .. ": width within FIT_MIN..FIT_MAX", lay.w >= S.FIT_MIN and lay.w <= S.FIT_MAX, lay.w)
  ok(path .. ": some items", #lay.items > 0, #lay.items)
  ok(path .. ": height at least MIN_H", lay.h >= card.MIN_H, lay.h)
  if clay then ok(path .. ": laid out without an error", lay.error == nil, lay.error) end
  local fb = bleed.card(lay.w, lay.h)
  ok(path .. ": margins at least the card frame's",
    lay.bleed.l >= fb.l and lay.bleed.t >= fb.t and lay.bleed.r >= fb.r and lay.bleed.b >= fb.b)
  local all = true
  for _, it in ipairs(lay.items) do
    local pb = it.pb
    if type(pb) == "table" and not covers(lay, pb.x, pb.y, pb.x + pb.w, pb.y + pb.h) then all = false end
  end
  ok(path .. ": margins cover every item's paint box", all)
end

-- A short card takes the minimum width, a fixed one keeps its width.
do
  local c = S.card{ id = "hi", page = { text = 'root = Card([t])\nt = TextContent("Hi")' } }
  local lay = card.layout(c, lib)
  ok("a short card: at least FIT_MIN wide", lay.w >= S.FIT_MIN and lay.w <= S.FIT_MAX, lay.w)
  if clay then ok("a short card: narrower than FIT_MAX", lay.w < S.FIT_MAX, lay.w) end
  local f = S.card{ id = "fixed", size = { w = 1168 }, page = { text = read(fixtures[1]) } }
  ok("a fixed width is kept", card.layout(f, lib).w == 1168)
  local wide = S.card{ id = "wide", size = { max_w = 1000 }, page = { text = read(fixtures[2]) } }
  ok("a max-width hint may go past FIT_MAX", card.layout(wide, lib).w <= 1000)
end

ok("type size follows the paper app", card.SCALE == 1.0 and card.SPACE == 0.85)

-- 2. A failing layout: logged once, shown as an error card.
do
  local real = layout.build
  layout.build = function() error("boom") end
  warns = {}
  local c = S.card{ id = "bad", page = { text = read(fixtures[1]) } }
  local a = card.layout(c, lib)
  local b = card.layout(c, lib)
  layout.build = real
  ok("a raising layout: an error card with text", a.error ~= nil and #a.items == 1 and a.framed)
  ok("a raising layout: the layout's own wording", a.items[1].ops[1].text == layout.ERROR_TEXT and layout.ERROR_TEXT ~= nil)
  ok("a raising layout: the card has a height", a.h >= card.MIN_H)
  ok("a raising layout: logged once with the reason", #warns == 1 and warns[1]:find("boom", 1, true) ~= nil,
    table.concat(warns, " | "))
  ok("the second layout is the same", b.error == a.error)
  -- An error page from the layout itself (env.log) is logged too.
  layout.build = function(root, env)
    env.log("openui layout: no Clay")
    return { items = { { id = 1, x = 0, y = 0, w = 10, h = 10, ops = {} } }, boxes = {}, bottom = 50, error = "no Clay" }
  end
  warns = {}
  local e = card.layout(S.card{ id = "bad2", page = { text = read(fixtures[1]) } }, lib)
  layout.build = real
  ok("an error page: its reason is logged once", #warns == 1 and warns[1]:find("no Clay", 1, true) ~= nil,
    table.concat(warns, " | "))
  ok("an error page: error kept", e.error == "no Clay")
end

-- 3. Ink beyond the content grows the height and the margins.
do
  local ink = { { { x = -30, y = 10, w = 6 }, { x = 900, y = 2000, w = 6 } } }
  local c = S.card{ id = "ink", page = { text = 'root = Card([t])\nt = TextContent("Hi")', ink = ink } }
  local lay = card.layout(c, lib)
  ok("ink: the card grows under the lowest ink", lay.h >= 2000 + 3, lay.h)
  ok("ink: margins reach the ink on the left and right", covers(lay, -33, 7, 903, 2003))
end

-- 4. render(): the scene follows the layout's size and margins; the bitmap is the paint rect.
do
  local scene = S.new()
  local c = S.add(scene, { id = "r", x = 100, y = 200, w = 500, h = 100,
    page = { text = 'root = Card([t])\nt = TextContent("Hi")', ink = { { { x = -40, y = 5, w = 6 } } } } })
  local bb, bytes = card.render(c, lib, scene)
  local pr = G.paint_rect(c)
  ok("render: the bitmap is the paint rect", bb.w == math.ceil(pr.w) and bb.h == math.ceil(pr.h), bb.w .. "x" .. bb.h)
  ok("render: bytes = w x h", bytes == bb.w * bb.h)
  ok("render: the scene's card took the layout's margins", c.bleed.l >= 43, c.bleed.l)
  ok("render: the paint box in the scene grew with it", c.pb.x <= 100 - 43, c.pb.x)
  local hits = S.query(scene, { x = 100 - 42, y = 205, w = 1, h = 1 })
  ok("render: the index finds the card at its ink", #hits == 1 and hits[1] == c)
end

T.done()
