-- Pixel regression test of the paint boxes (plan §17, point 5): a small
-- pure-Lua rasterizer of the layout's ops, with the same pixel rule as
-- hosts/koreader/paint.lua (each step of a stroke paints a square nib of
-- the pressure-swollen width, a fill paints scanline spans), draws every
-- fixture page at two scales, streamed and whole, and fails if any pixel
-- falls outside its item's paint box (item.pb) or the page's (page.pb).
-- Text has no glyphs here: each line's box (its words with their baseline
-- shift and size, and the bleed.lua text margins) must lie inside the paint
-- box; the glyph check against real fonts needs FreeType (plan §17, point 4).
--
-- Usage: luajit tests/eink_bleed_raster.lua   or   lua tests/eink_bleed_raster.lua

local function script_dir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return path:match("^(.*)/[^/]*$") or "."
end
local TESTS = script_dir()
package.path = TESTS .. "/?.lua;" .. TESTS .. "/../adapters/?.lua;" .. package.path

local harness = require("harness")
local openui = harness.openui
local T = require("eink.tokens")
local layout = require("eink.layout")
local clay = require("eink.clay")

local floor, ceil, max, min, abs, sqrt, sin = math.floor, math.ceil, math.max, math.min, math.abs, math.sqrt, math.sin

local pass, fail = 0, 0
local function ok(name, cond, detail)
  if cond then
    pass = pass + 1
  else
    fail = fail + 1
    print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
  end
end

if not clay.available() then
  print("eink_bleed_raster: the Clay module is not built for " .. _VERSION .. "; skipped")
  os.exit(1)
end

--- Calls px(x, y) for every pixel paint.stroke would set (paint.lua P.stroke).
local function stroke_pixels(pts, pen, taper, phase0, px)
  local total = 0
  if taper then
    for i = 1, #pts - 3, 2 do total = total + sqrt((pts[i + 2] - pts[i]) ^ 2 + (pts[i + 3] - pts[i + 1]) ^ 2) end
  end
  local phase = phase0 or ((pts[1] or 0) * 0.37 + (pts[2] or 0) * 0.71) % 6.283
  local run = 0
  for i = 1, #pts - 3, 2 do
    local x1, y1, x2, y2 = pts[i], pts[i + 1], pts[i + 2], pts[i + 3]
    local dx, dy = x2 - x1, y2 - y1
    local seg = sqrt(dx * dx + dy * dy)
    local n = max(1, ceil(max(abs(dx), abs(dy))))
    for k = 0, n do
      local w = pen
      if taper and total > 0 then
        local d = run + seg * k / n
        local t = d / total
        local e = min(1, t / 0.1, (1 - t) / 0.1)
        local pressure = 0.82 + 0.36 * (0.5 + 0.5 * sin(d / 47 + phase))
        w = max(1, floor(pen * (0.35 + 0.65 * e) * pressure + 0.5))
      end
      local x = floor(x1 + dx * k / n - w / 2 + 0.5)
      local y = floor(y1 + dy * k / n - w / 2 + 0.5)
      -- The nib's square: its corners and far edge are its extremes.
      px(x, y)
      px(x + w - 1, y + w - 1)
    end
    run = run + seg
  end
end

--- Calls px(x, y) for the first and last pixel of every span paint.fill sets.
local function fill_pixels(pts, px)
  local n = #pts / 2
  if n < 3 then return end
  local y0, y1 = math.huge, -math.huge
  for i = 2, #pts, 2 do y0, y1 = min(y0, pts[i]), max(y1, pts[i]) end
  for y = floor(y0), ceil(y1) do
    local yc = y + 0.5
    local xs = {}
    for i = 1, n do
      local j = i % n + 1
      local ax, ay, bx, by = pts[2 * i - 1], pts[2 * i], pts[2 * j - 1], pts[2 * j]
      if (ay <= yc and by > yc) or (by <= yc and ay > yc) then xs[#xs + 1] = ax + (yc - ay) * (bx - ax) / (by - ay) end
    end
    table.sort(xs)
    for k = 1, #xs - 1, 2 do
      local a, b = floor(xs[k] + 0.5), floor(xs[k + 1] + 0.5)
      if b > a then
        px(a, y)
        px(b - 1, y)
      end
    end
  end
end

local function inside(r, x, y) return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h end

--- Checks one page; returns the number of pixels or text boxes outside, and
--- the first one.
local function check_page(page, env)
  local bad, first = 0, nil
  for _, item in ipairs(page.items) do
    local pb = item.pb
    local function px(x, y)
      if not (pb and inside(pb, x, y) and inside(page.pb, x, y)) then
        bad = bad + 1
        first = first or ("item " .. tostring(item.id) .. " pixel " .. x .. "," .. y)
      end
    end
    for _, op in ipairs(item.ops) do
      if op.op == "stroke" and op.pts then
        stroke_pixels(op.pts, op.pen or T.pen.medium, op.taper ~= false, op.phase, px)
      elseif op.op == "fill" and op.pts then
        fill_pixels(op.pts, px)
      elseif op.op == "text" then
        local lh = env.line_height(op.role, op.font)
        local words = op.words or { { text = op.text, x = op.x, dy = 0, scale = 1 } }
        for _, w in ipairs(words) do
          local ww = env.text_width(w.text, op.role, op.bold, op.font) * (w.scale or 1)
          px(floor(w.x), floor(op.y + (w.dy or 0)))
          px(ceil(w.x + ww) - 1, ceil(op.y + (w.dy or 0) + lh) - 1)
        end
      end
    end
  end
  return bad, first
end

local chat = assert(openui.library(harness.read(harness.ROOT .. "/examples/library/openui-chat.json")))
local PAGES = {
  { "trip", harness.lib }, { "hotels", harness.lib },
  { "cafe/1-try", chat }, { "cafe/2-compare", chat }, { "cafe/3-practice", chat }, { "cafe/4-review", chat },
  { "gallery/1-text", chat }, { "gallery/2-forms", chat }, { "gallery/3-data", chat },
  { "gallery/4-more-forms", chat }, { "gallery/5-lists", chat }, { "gallery/6-charts", chat },
  { "gallery/7-shares", chat }, { "gallery/8-images", chat },
}
for _, p in ipairs(PAGES) do
  local text = harness.read(harness.ROOT .. "/tests/fixtures/pages/" .. p[1] .. ".oui")
  local s = openui.session{ library = p[2] }
  s:push(text)
  s:finish()
  for _, scale in ipairs({ 1, 0.6 }) do
    local env = {
      x = 48, y = 120, width = 1168, scale = scale, card = p[1],
      can_image = function() return true end,
      text_width = function(t, role) return #t * T.type[role].size * 0.5 end,
      line_height = function(role) return math.floor(T.type[role].size * 1.3) end,
    }
    local page = layout.build(s:root(), env)
    local bad, first = check_page(page, env)
    ok(p[1] .. " scale " .. scale .. ": every pixel inside its paint box", bad == 0, bad .. " outside, first " .. tostring(first))
  end
  -- Streamed: placeholders and half-written parts too.
  local ss = openui.session{ library = p[2] }
  local env = {
    x = 48, y = 120, width = 1168, whole = true, card = p[1],
    text_width = function(t, role) return #t * T.type[role].size * 0.5 end,
    line_height = function(role) return math.floor(T.type[role].size * 1.3) end,
  }
  local bad, first = 0, nil
  for i = 1, #text, 41 do
    ss:push(text:sub(i, i + 40))
    local b, f = check_page(layout.build(ss:root(), env), env)
    bad, first = bad + b, first or f
  end
  ok(p[1] .. " streamed: every pixel inside its paint box", bad == 0, bad .. " outside, first " .. tostring(first))
end

print(string.format("eink_bleed_raster: %d passed, %d failed  (%s)", pass, fail, _VERSION .. (jit and (" / " .. jit.version) or "")))
if fail > 0 then os.exit(1) end
