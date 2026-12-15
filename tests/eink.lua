-- Checks for the e-ink adapter (adapters/eink/): seeded shapes are
-- deterministic and stay near their geometry, the batching rules hold, and
-- the trip example lays out fully, the same way every time.
--
-- Usage: luajit tests/eink.lua   or   lua tests/eink.lua
-- The last line prints a checksum of every point of the trip example and the
-- digest of the whole layout of every example (tests/eink_digest.lua); both
-- must be the same under both interpreters.

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
local TESTS = L.TESTS
package.path = TESTS .. "/?.lua;" .. TESTS .. "/../adapters/?.lua;" .. package.path

local harness = require("harness")
local openui = harness.openui
local T = require("eink.tokens")
local hand = require("eink.hand")
local layout = require("eink.layout")
local batcher = require("eink.batcher")

local S = L.suite("eink")
local ok = S.ok

local function same(a, b)
  if #a ~= #b then return false end
  for i = 1, #a do
    if #a[i] ~= #b[i] then return false end
    for j = 1, #a[i] do
      if a[i][j] ~= b[i][j] then return false end
    end
  end
  return true
end

local function bounds(polys)
  local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
  for _, p in ipairs(polys) do
    for i = 1, #p, 2 do
      x0, x1 = math.min(x0, p[i]), math.max(x1, p[i])
      y0, y1 = math.min(y0, p[i + 1]), math.max(y1, p[i + 1])
    end
  end
  return x0, y0, x1, y1
end

-- Random numbers -------------------------------------------------------------
do
  local r = hand.rng(hand.seed("x"))
  local lo, hi = 1, 0
  for _ = 1, 10000 do
    local v = r()
    lo, hi = math.min(lo, v), math.max(hi, v)
  end
  ok("rng range", lo >= 0 and hi < 1, lo .. " " .. hi)
  ok("seed differs by key", hand.seed("trip/frame/0") ~= hand.seed("trip/frame/1"))
  ok("seed never zero", hand.seed("") ~= 0)
end

-- Shapes ---------------------------------------------------------------------
do
  local frame = T.style("frame")
  local a = hand.box(100, 100, 800, 300, frame, 42)
  local b = hand.box(100, 100, 800, 300, frame, 42)
  local c = hand.box(100, 100, 800, 300, frame, 43)
  ok("box same seed same points", same(a, b))
  ok("box other seed other points", not same(a, c))
  ok("box double stroke", #a == 8, tostring(#a))
  local x0, y0, x1, y1 = bounds(a)
  -- Jitter stays within a few rough.js offsets (2 css px x unit, plus bowing).
  local slack = 4 * T.rough.max_offset * T.unit + 0.01 * 800
  ok("box stays near its rectangle",
    x0 > 100 - slack and y0 > 100 - slack and x1 < 900 + slack and y1 < 400 + slack,
    string.format("%.1f %.1f %.1f %.1f slack %.1f", x0, y0, x1, y1, slack))
  local wobble = math.max(math.abs(x0 - 100), math.abs(y0 - 100))
  ok("box is not ruler-straight", wobble > 0.5, tostring(wobble))

  local flat = hand.line(0, 0, 500, 0, T.style("data"), 1)
  local fx0, fy0, fx1, fy1 = bounds(flat)
  ok("data style keeps points exact", fy0 == 0 and fy1 == 0 and fx0 == 0 and fx1 == 500)

  local e = hand.ellipse(500, 500, 200, 60, T.style("mark"), 7)
  ok("ellipse is one open stroke", #e == 1 and #e[1] > 48)
  local ex0, ey0, ex1, ey1 = bounds(e)
  ok("ellipse near its size", ex1 - ex0 > 360 and ex1 - ex0 < 460 and ey1 - ey0 > 100 and ey1 - ey0 < 150)

  local t = hand.tick(0, 0, 48, T.style("mark"), 3)
  local tx, ty = t[1][#t[1] - 1], t[1][#t[1]]
  ok("tick strokes join", t[2][1] == tx and t[2][2] == ty)

  local hatch = hand.hatch(0, 0, 300, 200, 4 * T.pen.fine * 3, T.hatch.angle, T.style("rule"), 9)
  ok("hatch has lines", #hatch > 5, tostring(#hatch))

  local s1 = hand.scribble(0, 0, 120, 60, 2, 8, 5)
  local s8 = hand.scribble(0, 0, 120, 60, 8, 8, 5)
  ok("scribble grows by step", #s8[1] > #s1[1])
  ok("scribble keeps its start", s1[1][1] == s8[1][1] and s1[1][2] == s8[1][2])
end

-- Batching -------------------------------------------------------------------
do
  local b = batcher.new{ interval = 1.5 }
  ok("nothing due at start", not b:due(0))
  b:add{ added = { 1 }, changed = {}, removed = {}, stable = false }
  ok("first content due at once", b:due(0))
  b:take(0, false) -- nothing visible yet (an empty Stack)
  b:add{ added = { 2 }, changed = { 1 }, removed = {}, stable = false }
  ok("still due until something shows", b:due(0.05))
  b:take(0.05, true)
  b:add{ added = { 3 }, changed = {}, removed = {}, stable = false }
  ok("batched while streaming", not b:due(1.0))
  ok("due after the interval", b:due(1.6))
  b:add{ added = { 4 }, changed = {}, removed = { 4 }, stable = false }
  local m = b:take(1.6, true)
  ok("added then removed drops out", #m.added == 1 and m.added[1] == 3 and #m.removed == 0)
  b:add{ added = {}, changed = {}, removed = {}, stable = true }
  ok("end of stream is due", b:due(1.7))
  local _, final = b:take(1.7, true)
  ok("end batch is final", final == true)
  b:add{ added = {}, changed = { 3 }, removed = {}, stable = true }
  ok("input after the stream is due at once", b:due(1.71))
  local _, final2 = b:take(1.71, true)
  ok("only one final batch", final2 == false)

  local old = { [1] = { x = 0, y = 0, w = 10, h = 10 }, [2] = { x = 0, y = 20, w = 10, h = 10 } }
  local new = { [1] = { x = 0, y = 0, w = 10, h = 10 }, [2] = { x = 0, y = 30, w = 10, h = 10 } }
  local r = batcher.region(old, new, { added = {}, changed = {}, removed = {} }, 2)
  ok("moved box is refreshed", r and r.y == 18 and r.h == 24, r and (r.y .. " " .. r.h))
  ok("no change no region", batcher.region(new, new, { added = {}, changed = {}, removed = {} }, 2) == nil)
end

-- Layout of the trip example -------------------------------------------------
local checksum = 0
do
  local text = harness.read(harness.ROOT .. "/tests/fixtures/pages/trip.oui")
  -- A fake host: every character is half the font size wide.
  local env = {
    x = 48, y = 120, width = 1168,
    text_width = function(s, role) return #s * T.type[role].size * 0.5 end,
    line_height = function(role) return math.floor(T.type[role].size * 1.3) end,
  }
  local s = openui.session{ library = harness.lib }
  s:push(text)
  s:finish()
  local p1 = layout.build(s:root(), env)
  local p2 = layout.build(s:root(), env)
  local count = 0
  for _ in pairs(s.nodes) do count = count + 1 end
  local boxed = 0
  for _ in pairs(p1.boxes) do boxed = boxed + 1 end
  -- Stack is the only node without its own item: it draws nothing.
  ok("every drawable node has a box", boxed == count - 1, boxed .. " of " .. count)
  ok("nothing skipped", next(p1.skipped) == nil)
  ok("fits the Libra page", p1.bottom < 1680 - 120, tostring(p1.bottom))
  local same_ops = #p1.items == #p2.items
  for i = 1, math.min(#p1.items, #p2.items) do
    local a, b = p1.items[i].ops, p2.items[i].ops
    if #a ~= #b then same_ops = false end
    for k = 1, math.min(#a, #b) do
      if a[k].op == "stroke" and not same({ a[k].pts }, { b[k].pts }) then same_ops = false end
    end
  end
  ok("layout is deterministic", same_ops)

  -- Streamed one character at a time, the final layout equals the batch one.
  local s2 = openui.session{ library = harness.lib }
  for i = 1, #text do s2:push(text:sub(i, i)) end
  s2:finish()
  local p3 = layout.build(s2:root(), env)
  local equal = #p3.items == #p1.items
  for i = 1, math.min(#p1.items, #p3.items) do
    local a, b = p1.items[i], p3.items[i]
    if a.y ~= b.y or a.h ~= b.h or #a.ops ~= #b.ops then equal = false end
  end
  ok("streamed layout equals batch layout", equal)

  -- Unknown components are skipped, their children kept.
  local s3 = openui.session{ library = harness.lib }
  s3:push('root = Stack([Separator(), Text("still here")])')
  s3:finish()
  local p4 = layout.build(s3:root(), env)
  local kept = false
  for _, it in ipairs(p4.items) do
    for _, op in ipairs(it.ops) do
      if op.text == "still here" then kept = true end
    end
  end
  ok("text after an unknown component kept", kept)

  -- Rows: the hotel example is a 2 x 2 grid of cards.
  local s5 = openui.session{ library = harness.lib }
  s5:push(harness.read(harness.ROOT .. "/tests/fixtures/pages/hotels.oui"))
  s5:finish()
  ok("hotels parse without errors", #s5:errors() == 0)
  env.scale = 0.6
  local p5 = layout.build(s5:root(), env)
  env.scale = nil
  local cards = {}
  for _, n in pairs(s5.nodes) do
    if n.type == "Card" then cards[n.statement] = p5.boxes[n.id] end
  end
  local a, b, c = cards.lido, cards.rosas, cards.farol
  ok("row cards side by side", a and b and a.y == b.y and b.x > a.x + a.w)
  ok("row cards share one height", a and b and a.h == b.h)
  ok("second row below the first", a and c and c.y > a.y + a.h and c.x == a.x)
  ok("row cards fill the width", a and b and math.abs((b.x + b.w) - (a.x + 1168)) <= 1)
  ok("hotels nothing skipped", next(p5.skipped) == nil)

  -- Streaming (env.whole): rows keep their columns, unfinished components
  -- wait in a dashed place, and text shows whole lines only.
  local hotels = harness.read(harness.ROOT .. "/tests/fixtures/pages/hotels.oui")
  env.scale = 0.6
  local final_w = cards.lido and cards.lido.w
  local cut = hotels:find("rosas = Card", 1, true) - 1 -- lido written, rosas not yet
  local s6 = openui.session{ library = harness.lib }
  s6:push(hotels:sub(1, cut))
  env.whole = true
  local p6 = layout.build(s6:root(), env)
  local lido
  for _, n in pairs(s6.nodes) do
    if n.statement == "lido" then lido = p6.boxes[n.id] end
  end
  ok("streamed card already has its final width", lido and lido.w == final_w,
    tostring(lido and lido.w) .. " vs " .. tostring(final_w))
  ok("a place is held for the card still to come", p6.boxes["await:rosas"] ~= nil)
  local mid = hotels:find("Pool, 3 min", 1, true) -- inside the lido card's statement
  local s7 = openui.session{ library = harness.lib }
  s7:push(hotels:sub(1, mid))
  local p7 = layout.build(s7:root(), env)
  local drawn_text = false
  for _, it in ipairs(p7.items) do
    for _, op in ipairs(it.ops) do
      if op.op == "text" and op.text:find("96", 1, true) then drawn_text = true end
    end
  end
  ok("an unfinished card is not drawn", not drawn_text)
  env.whole, env.scale = nil, nil

  -- The café lesson uses the official OpenUI library: every step lays out
  -- with nothing skipped.
  local chat = assert(openui.library(harness.read(harness.ROOT .. "/examples/library/openui-chat.json")))
  local pages = { "cafe/1-try", "cafe/2-compare", "cafe/3-practice", "cafe/4-review", "gallery/1-text",
    "gallery/2-forms", "gallery/3-data", "gallery/4-more-forms", "gallery/5-lists", "gallery/6-charts",
    "gallery/7-shares", "gallery/8-images" }
  local seen = {}
  for _, step in ipairs(pages) do
    local sc = openui.session{ library = chat }
    local text = harness.read(harness.ROOT .. "/tests/fixtures/pages/" .. step .. ".oui")
    sc:push(text)
    sc:finish()
    local pc = layout.build(sc:root(), env)
    for _, n in pairs(sc.nodes) do seen[n.type] = true end
    -- Streamed with env.whole at every 40th character: never raises.
    local ss = openui.session{ library = chat }
    env.whole = true
    local fine = true
    for i = 1, #text, 40 do
      ss:push(text:sub(i, i + 39))
      local okb, err = pcall(layout.build, ss:root(), env)
      if not okb then fine = false; print("  " .. step .. " at " .. i .. ": " .. tostring(err)) end
    end
    env.whole = nil
    ok(step .. " streams without errors", fine)
    local skipped = {}
    for name in pairs(pc.skipped) do skipped[#skipped + 1] = name end
    ok(step .. " parses", #sc:errors() == 0)
    ok(step .. " nothing skipped", #skipped == 0, table.concat(skipped, ", "))
  end
  -- Coverage: every component of the official chat library appears in an
  -- example and is drawn.
  local missing = {}
  local spec = harness.openui.json.decode(harness.read(harness.ROOT .. "/examples/library/openui-chat.json"))
  local comps = harness.openui.js.get(spec, "components")
  for _, name in ipairs(comps.keys) do
    -- Slice is in the library, but no signature accepts it as a child, so a
    -- valid program cannot contain it (checked in openui-chat.json).
    if not seen[name] and name ~= "Slice" then missing[#missing + 1] = name end
  end
  ok("examples use all " .. #comps.keys .. " chat components", #missing == 0, table.concat(missing, ", "))

  for _, it in ipairs(p1.items) do
    for _, op in ipairs(it.ops) do
      if op.pts then
        for i = 1, #op.pts do checksum = checksum + op.pts[i] * ((i % 7) + 1) end
      end
    end
  end
end

-- Layout rules: seeds, numbers from the model, what taps carry ---------------
do
  local chat = assert(openui.library(harness.read(harness.ROOT .. "/examples/library/openui-chat.json")))
  local function fake_env(y)
    return {
      x = 48, y = y, width = 1168,
      text_width = function(s, role) return #s * T.type[role].size * 0.5 end,
      line_height = function(role) return math.floor(T.type[role].size * 1.3) end,
    }
  end
  local function root_of(name)
    local s = openui.session{ library = chat }
    s:push(harness.read(harness.ROOT .. "/tests/fixtures/pages/" .. name .. ".oui"))
    s:finish()
    return s:root()
  end

  -- Seeds come from names and indexes, never from position (so LuaJIT and
  -- Lua 5.3+ agree, which write a float seed differently): laid out 40 px
  -- lower, every point of every page moves by exactly 40 px.
  local moved, where = true, nil
  local taps = {}
  for _, name in ipairs({ "cafe/1-try", "cafe/2-compare", "cafe/3-practice", "cafe/4-review", "gallery/1-text",
    "gallery/2-forms", "gallery/3-data", "gallery/4-more-forms", "gallery/5-lists", "gallery/6-charts",
    "gallery/7-shares", "gallery/8-images" }) do
    local root = root_of(name)
    local a, b = layout.build(root, fake_env(120)), layout.build(root, fake_env(160))
    for i, ia in ipairs(a.items) do
      if ia.tap then taps[ia.tap] = true end
      for k, oa in ipairs(ia.ops) do
        local ob = b.items[i] and b.items[i].ops[k]
        local same = ob ~= nil and #(ob.pts or {}) == #(oa.pts or {})
          and (oa.y == nil or (ob.x == oa.x and math.abs(ob.y - oa.y - 40) < 1e-6))
        for j = 1, same and #(oa.pts or {}) or 0, 2 do
          if math.abs(ob.pts[j] - oa.pts[j]) > 1e-6 or math.abs(ob.pts[j + 1] - oa.pts[j + 1] - 40) > 1e-6 then
            same = false
          end
        end
        if not same then
          moved, where = false, where or (name .. ", item " .. i .. ", op " .. k)
        end
      end
    end
  end
  ok("a page laid out lower moves every point the same", moved, where)

  -- Every kind of tap the examples use is described in the layout header,
  -- which is what a host reads to carry taps out.
  local header = harness.read(harness.ROOT .. "/adapters/eink/layout.lua"):match("^%-%-%[%[(.-)%]%]")
  local undocumented = {}
  for kind in pairs(taps) do
    if not header:find('"' .. kind .. '"', 1, true) then undocumented[#undocumented + 1] = kind end
  end
  table.sort(undocumented)
  ok("every tap kind is described in layout.lua", next(taps) ~= nil and #undocumented == 0,
    table.concat(undocumented, ", "))

  -- Nodes made by hand, for values a lenient library could pass on.
  local js = openui.js
  local last_id = 1000
  local function node(type_name, props, children)
    last_id = last_id + 1
    local n = { id = last_id, type = type_name, props = props or {}, children = children or {} }
    for _, c in ipairs(n.children) do c.parent = n end
    return n
  end
  local function texts(page)
    local seen = {}
    for _, it in ipairs(page.items) do
      for _, op in ipairs(it.ops) do
        if op.text then seen[op.text] = true end
      end
    end
    return seen
  end

  -- Chart numbers are written as JavaScript writes them, the same in every
  -- Lua (LuaJIT's tostring would give 1.2345678901234e+14).
  local big = layout.build(node("HorizontalBarChart", { labels = js.array({ "a", "b" }) }, {
    node("Series", { category = "s", values = js.array({ 123456789012345, 2.25 }) }),
  }), fake_env(120))
  local shown = texts(big)
  ok("a big chart number is written in full", shown["123456789012345"], "texts lack 123456789012345")
  ok("a chart number is rounded to one decimal", shown["2.3"], "texts lack 2.3")

  -- Numbers from the model are untrusted: whatever they are, every point of
  -- the page is a finite number on the page, so no loop (here or in a host
  -- that paints pixel by pixel) can run for ever.
  local env = fake_env(120)
  local function on_page(page)
    if not (page.bottom < env.y + 20000) then return false, "bottom at " .. tostring(page.bottom) end
    local function fits(px, py)
      return px >= env.x - 100 and px <= env.x + env.width + 100 and py >= env.y - 100 and py <= page.bottom + 100
    end
    for _, it in ipairs(page.items) do
      for _, op in ipairs(it.ops) do
        for j = 1, #(op.pts or {}), 2 do
          if not fits(op.pts[j], op.pts[j + 1]) then
            return false, "point " .. tostring(op.pts[j]) .. ", " .. tostring(op.pts[j + 1])
          end
        end
        if op.x and not fits(op.x, op.y) then return false, op.op .. " at " .. tostring(op.x) .. ", " .. tostring(op.y) end
      end
    end
    return true
  end
  local function series(values) return node("Series", { category = "s", values = js.array(values) }) end
  local two = js.array({ "a", "b" })
  local untrusted = {
    { "TextArea with rows = inf", node("TextArea", { rows = math.huge }) },
    { "TextArea with rows = 1e9", node("TextArea", { rows = 1e9 }) },
    { "TextArea with rows = NaN", node("TextArea", { rows = 0 / 0 }) },
    { "TextArea with rows = -5", node("TextArea", { rows = -5 }) },
    { "Slider with min = -inf, max = NaN, step = 0", node("Slider", { min = -math.huge, max = 0 / 0, step = 0 }) },
    { "Slider with min = 1e300", node("Slider", { min = 1e300, step = 1e-300 }) },
    { "LineChart with huge, inf and NaN values",
      node("LineChart", { labels = js.array({ "a", "b", "c", "d" }) }, { series({ -1e300, math.huge, 0 / 0, 1e306 }) }) },
    { "AreaChart with a value far below zero", node("AreaChart", { labels = two }, { series({ -1e300, 5 }) }) },
    { "HorizontalBarChart with huge values", node("HorizontalBarChart", { labels = two }, { series({ -1e300, 1e306 }) }) },
    { "BarChart with huge values", node("BarChart", { labels = two }, { series({ -1e300, 1e306 }) }) },
    { "PieChart with a value far below zero", node("PieChart", { labels = two, values = js.array({ 100, -1e300 }) }) },
    { "SingleStackedBarChart with a part below zero",
      node("SingleStackedBarChart", { labels = two, values = js.array({ 1e15, -1e15 + 1 }) }) },
    { "ScatterChart with a range too wide for a number", node("ScatterChart", {}, {
      node("ScatterSeries", { name = "s" }, { node("Point", { x = -1e308, y = 1e308 }),
        node("Point", { x = 1e308, y = -1e308 }), node("Point", { x = 1, y = 0 / 0 }) }) }) },
  }
  for _, case in ipairs(untrusted) do
    local fine, why = on_page(layout.build(case[2], env))
    ok(case[1] .. " stays on the page", fine, why)
  end
  local rows = layout.build(node("TextArea", { rows = math.huge }), env).items[1].h
  local most = T.limits.text_rows * env.line_height("prose") + 2 * T.space.s
  ok("a TextArea has at most T.limits.text_rows rows", rows == most, tostring(rows) .. " vs " .. tostring(most))

  -- A BarChart scales by the values it draws, so a value written as text
  -- ("80") cannot rise above the chart.
  local bars = layout.build(node("BarChart", { labels = two }, { series({ "80", 20 }) }), env)
  local chart, above = bars.items[1], nil
  for _, op in ipairs(chart.ops) do
    for j = 2, #(op.pts or {}), 2 do
      if op.pts[j] < chart.y - 20 then above = op.pts[j] end
    end
  end
  ok("a BarChart bar stays inside the chart", above == nil, "a point at y = " .. tostring(above))

  -- A Slider's tap item carries the scale as drawn, defaults and guards
  -- included, so the host steps on the same scale.
  local slider = layout.build(node("Slider", { min = 2, step = 0 }), env).items[1]
  ok("a Slider item carries its drawn scale", slider.tap == "slide" and slider.min == 2 and slider.max == 100
    and slider.step == 1 and slider.value == 2,
    string.format("%s %s %s %s", tostring(slider.min), tostring(slider.max), tostring(slider.step), tostring(slider.value)))
  local high = node("Slider", { max = 10 })
  high.value = js.array({ 250 })
  ok("a Slider item carries its value as drawn", layout.build(high, env).items[1].value == 10)

  -- A follow-up's tap item carries the text the host sends to the assistant.
  local follow
  for _, it in ipairs(layout.build(node("FollowUpBlock", {}, { node("FollowUpItem", { text = "And in winter?" }) }),
    env).items) do
    if it.tap == "follow" then follow = it end
  end
  ok("a follow-up item carries its text", follow and follow.text == "And in winter?")

  -- Folds (user, 15 Dec): an Accordion opens one item at a time, the first
  -- by default (the reference AccordionRenderer); a foldable SectionBlock
  -- opens each section on its own, the first by default (SectionBlockRenderer).
  -- A closed item shows its title only. The title row of each item is a
  -- "page" tap that opens or closes it; the host keeps the state in
  -- env.selected (an Accordion: the open item under its key, 0 for none; a
  -- section: 1 or 0 under its key and index).
  local function chat_page(text, sel)
    local s = openui.session{ library = chat }
    s:push(text)
    s:finish()
    local e = fake_env(120)
    e.selected = sel
    return layout.build(s:root(), e)
  end
  local function folds(page)
    local out = {}
    for _, it in ipairs(page.items) do
      if it.tap == "page" and tostring(it.id):match("^fold:") then out[#out + 1] = it end
    end
    return out
  end
  local ACC = 'root = Card([acc])\nacc = Accordion([AccordionItem("a", "One", [TextContent("first body")]), '
    .. 'AccordionItem("b", "Two", [TextContent("second body")]), AccordionItem("c", "Three", [TextContent("third body")])])'
  local first = chat_page(ACC)
  local seen, f = texts(first), folds(first)
  ok("an Accordion opens its first item by default", seen["first body"] and not seen["second body"] and not seen["third body"])
  ok("every Accordion item keeps its title", seen["One"] and seen["Two"] and seen["Three"])
  ok("each item's title row is a fold tap: open item -> 0, closed item i -> i", #f == 3
    and f[1].key == "acc" and f[1].page == 0 and f[2].key == "acc" and f[2].page == 2 and f[3].page == 3,
    #f .. " fold taps")
  local second = chat_page(ACC, { acc = 2 })
  local s2, f2 = texts(second), folds(second)
  ok("env.selected opens another item, and only it", s2["second body"] and not s2["first body"] and not s2["third body"])
  ok("the open item's tap closes it", f2[2] and f2[2].page == 0 and f2[1].page == 1)
  local none = chat_page(ACC, { acc = 0 })
  local s0 = texts(none)
  ok("0: every item closed, titles only", not s0["first body"] and not s0["second body"] and s0["One"] and s0["Three"])
  ok("a closed Accordion is shorter than an open one", none.bottom < first.bottom,
    tostring(none.bottom) .. " vs " .. tostring(first.bottom))
  local fold_ok = true
  for _, bad in ipairs({ 9, -1, 1.5, "two", 0 / 0 }) do
    local good, page = pcall(chat_page, ACC, { acc = bad })
    if not (good and texts(page)["first body"]) then fold_ok = false end
  end
  ok("an open item out of range or not a whole number opens the first", fold_ok)
  -- The title row lies inside its item, above its content.
  local row, sec_item, body
  for _, it in ipairs(first.items) do
    if f[1] and it.id == f[1].id then row = it end
    for _, op in ipairs(it.ops) do
      if op.text == "One" then sec_item = it end
      if op.text == "first body" then body = op end
    end
  end
  ok("the fold tap covers the title row, not the content", row and sec_item and body
    and row.y >= sec_item.y and row.x <= sec_item.x and row.y + row.h <= body.y + 1)
  -- The marker says open or closed: a chevron down, or one to the right.
  local function chevron(page, title)
    for _, it in ipairs(page.items) do
      for _, op in ipairs(it.ops) do
        if op.text == title then
          local x0, y0, x1, y1 = bounds((function()
            local p = {}
            for _, o in ipairs(it.ops) do if o.op == "stroke" then p[#p + 1] = o.pts end end
            return p
          end)())
          return x1 - x0, y1 - y0
        end
      end
    end
  end
  local ow, oh = chevron(first, "One")
  local cw, chh = chevron(first, "Two")
  ok("an open item's chevron points down (wider than tall), a closed one's right (taller than wide)",
    ow and cw and ow > oh and chh > cw, string.format("open %s x %s, closed %s x %s", tostring(ow), tostring(oh),
      tostring(cw), tostring(chh)))

  local SB = 'root = Card([sb])\nsb = SectionBlock([SectionItem("a", "S1", [TextContent("s one")]), '
    .. 'SectionItem("b", "S2", [TextContent("s two")])])'
  local sb = chat_page(SB)
  local sbt, sbf = texts(sb), folds(sb)
  ok("a SectionBlock opens its first section by default", sbt["s one"] and not sbt["s two"])
  ok("each section folds on its own key", #sbf == 2 and sbf[1].key == "sb.1" and sbf[1].page == 0
    and sbf[2].key == "sb.2" and sbf[2].page == 1, #sbf .. " fold taps")
  local both = texts(chat_page(SB, { ["sb.2"] = 1 }))
  ok("sections open together", both["s one"] and both["s two"])
  local shut = texts(chat_page(SB, { ["sb.1"] = 0 }))
  ok("a section closes by itself", not shut["s one"] and not shut["s two"] and shut["S1"])
  local flat = chat_page('root = Card([sb])\nsb = SectionBlock([SectionItem("a", "S1", [TextContent("s one")]), '
    .. 'SectionItem("b", "S2", [TextContent("s two")])], false)')
  local ft = texts(flat)
  ok("isFoldable false: every section open, no fold taps", ft["s one"] and ft["s two"] and #folds(flat) == 0)

  -- A ListItem with an action is tappable as a whole row, with or without
  -- an action label (the reference ListBlock: "When action is provided, the
  -- item becomes clickable").
  local lp = chat_page('root = Card([list])\nlist = ListBlock([ListItem("Row", "with an action", null, null, '
    .. '@ToAssistant("go")), ListItem("Plain", "no action"), ListItem("Labelled", "d", null, "Book", '
    .. 'Action([@ToAssistant("x")]))])')
  local rows = {}
  for _, it in ipairs(lp.items) do
    for _, op in ipairs(it.ops) do
      if op.text == "Row" or op.text == "Plain" or op.text == "Labelled" then rows[op.text] = it end
    end
  end
  ok("a ListItem with an action and no label is a press", rows.Row and rows.Row.tap == "press",
    rows.Row and tostring(rows.Row.tap))
  ok("a ListItem without an action is not tappable", rows.Plain and rows.Plain.tap == nil)
  ok("a ListItem with a label stays a press", rows.Labelled and rows.Labelled.tap == "press")
end

-- The whole layout of every example, against the recorded digest -------------
-- (tests/eink_digest.lua). Set EINK_DUMP=file to write what the digest hashes.
local digest = require("eink_digest")(os.getenv("EINK_DUMP"))
do
  local want
  for line in io.lines(TESTS .. "/eink_digest.txt") do
    want = want or tonumber(line:match("^(%d+)$"))
  end
  -- The Clay layout changes the drawing on purpose (positions, line breaks,
  -- handwriting variation): this value is re-blessed only after the user's
  -- visual review of the before/after renders (plan §3.7, D7).
  ok("layout digest as recorded", digest == want, tostring(digest) .. " vs recorded " .. tostring(want))
  -- The layout before Clay, kept only for tests/eink_look.lua, must still
  -- draw exactly what the recorded digest says.
  local v1 = require("eink_digest")(nil, require("eink.layout_v1"))
  ok("old layout (layout_v1) digest as recorded", v1 == want, tostring(v1) .. " vs recorded " .. tostring(want))
end

S.done(string.format("checksum %.6f, digest %d", checksum, digest))
