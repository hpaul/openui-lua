-- Look parity (plan §3.7, test 1 and 2): the Clay layout (adapters/eink/
-- layout.lua) draws every page with the same marks as the layout before it
-- (adapters/eink/layout_v1.lua, kept for this test only), node by node,
-- ignoring where things are:
--   * the same items (node ids and the ids of their parts) and the same taps,
--     with the same tap data;
--   * per item, the same hand marks in the same order: the shape function
--     (sketch, line, ellipse, tick, ...), its seed, pen, colour, dash and
--     taper; a mark keeps its number of strokes, except a hatch, whose
--     line count follows its size;
--   * when an item's box has the same size in both, every stroke, moved to
--     the box's corner, has the same points (within a pixel: Clay's boxes
--     are snapped to whole pixels);
--   * a placeholder (a part still being written, env.whole) is still there,
--     but the Clay layout draws nothing for it (it is an item with no ops,
--     `placeholder = true`: the host shows waiting dots at the first one),
--     where v1 draws a pencil underdrawing of wavy lines;
--   * per item, the same words in the same order, each with the same role,
--     boldness and colour (line breaks may differ).
-- So no frame, tick, underline or placeholder can get lost. One difference
-- is meant: v1 drew every fold open (see without_folds). Every example page
-- is checked at two scales, with every Tabs and Carousel on its second page,
-- and streamed in pieces (env.whole).
--
-- Usage: luajit tests/eink_look.lua   or   lua tests/eink_look.lua
-- LOOK_VERBOSE=1 prints every difference, not only the first per page.

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
local TESTS = L.TESTS
package.path = TESTS .. "/?.lua;" .. TESTS .. "/../adapters/?.lua;" .. package.path

local harness = require("harness")
local openui = harness.openui
local T = require("eink.tokens")
local hand = require("eink.hand")
local v1 = require("eink.layout_v1")
local v2 = require("eink.layout")
local clay = require("eink.clay")

local S = L.suite("eink_look")
local ok = S.ok
local verbose = os.getenv("LOOK_VERBOSE") == "1"

if not clay.available() then
  print("eink_look: the Clay module is not built for " .. _VERSION .. " (tools/clay/build.sh mac); skipped")
  os.exit(1)
end

-- Every polyline a hand shape returns, mapped to the shape and its seed. The
-- layouts' scratch passes call shapes too; only the polylines that end up in
-- an item's ops count.
local origin = setmetatable({}, { __mode = "k" })
for _, name in ipairs({ "line", "sketch", "box", "ellipse", "tick", "cross", "bang", "blob", "hatch", "wave",
  "scribble" }) do
  local f = hand[name]
  if f then
    hand[name] = function(...)
      local n = select("#", ...)
      local s = select(n, ...)
      local out = f(...)
      for _, pts in ipairs(out) do origin[pts] = { name, s } end
      return out
    end
  end
end

local chat = assert(openui.library(harness.read(harness.ROOT .. "/examples/library/openui-chat.json")))
local EXAMPLES = {
  { "trip", harness.lib }, { "hotels", harness.lib },
  { "cafe/1-try", chat }, { "cafe/2-compare", chat }, { "cafe/3-practice", chat }, { "cafe/4-review", chat },
  { "gallery/1-text", chat }, { "gallery/2-forms", chat }, { "gallery/3-data", chat },
  { "gallery/4-more-forms", chat }, { "gallery/5-lists", chat }, { "gallery/6-charts", chat },
  { "gallery/7-shares", chat }, { "gallery/8-images", chat },
}
local PIECE = 23

local function env_for(card)
  return {
    x = 48, y = 120, width = 1168, card = card,
    text_width = function(s, role) return #s * T.type[role].size * 0.5 end,
    line_height = function(role) return math.floor(T.type[role].size * 1.3) end,
  }
end

--- An item's marks: { shape, seed, pen, color, dash, taper, count, ops = { op... } }
--- with consecutive strokes of one shape call folded together.
local function marks(item)
  local out = {}
  for _, op in ipairs(item.ops) do
    if op.op == "stroke" or op.op == "fill" then
      local o = op.pts and origin[op.pts] or { "raw", 0 }
      local last = out[#out]
      local sig = { o[1], o[2], op.op, op.pen or 0, op.color or "ink", op.dash and "dash" or "",
        op.taper == false and "flat" or "" }
      local same = last ~= nil
      if same then
        for i = 1, #sig do
          if last.sig[i] ~= sig[i] then same = false end
        end
        -- Raw strokes (TextArea guide lines) are separate marks.
        if o[1] == "raw" then same = false end
      end
      if same then
        last.count = last.count + 1
        last.ops[#last.ops + 1] = op
      else
        out[#out + 1] = { sig = sig, count = 1, ops = { op } }
      end
    end
  end
  return out
end

--- A v1 pencil placeholder: an item whose every op is a grey stroke.
local function placeholder(item)
  if #item.ops == 0 then return false end
  for _, op in ipairs(item.ops) do
    if op.op ~= "stroke" or op.color ~= "grey" then return false end
  end
  return true
end

--- A placeholder of the Clay layout: marked, and drawing nothing.
local function empty_placeholder(item) return item.placeholder == true and #item.ops == 0 end

local function sig_text(sig) return table.concat({ sig[1], tostring(sig[2]), sig[3], tostring(sig[4]), sig[5], sig[6], sig[7] }, ":") end

local function words(item)
  local out = {}
  for _, op in ipairs(item.ops) do
    if op.op == "text" then
      for w in op.text:gmatch("%S+") do
        out[#out + 1] = w .. "|" .. tostring(op.role) .. "|" .. tostring(op.bold == true) .. "|" .. tostring(op.color)
      end
    end
  end
  return out
end

local TAP_FIELDS = { "tap", "target", "value", "name", "text", "key", "page", "min", "max", "step" }

--- Compares two layouts of one page; returns a list of differences.
local function compare(a, b)
  local diffs = {}
  local function diff(s) diffs[#diffs + 1] = s end
  local ia, ib = {}, {}
  for _, it in ipairs(a.items) do ia[tostring(it.id)] = it end
  for _, it in ipairs(b.items) do ib[tostring(it.id)] = it end
  for id in pairs(ia) do
    if not ib[id] then diff("item " .. id .. " lost") end
  end
  for id in pairs(ib) do
    if not ia[id] then diff("item " .. id .. " is new") end
  end
  for id, x in pairs(ia) do
    local y = ib[id]
    if y then
      for _, f in ipairs(TAP_FIELDS) do
        if tostring(x[f]) ~= tostring(y[f]) then diff("item " .. id .. " " .. f .. ": " .. tostring(x[f]) .. " vs " .. tostring(y[f])) end
      end
      local ma, mb = marks(x), marks(y)
      local same_size = x.w == y.w and x.h == y.h
      if placeholder(x) ~= empty_placeholder(y) then
        diff("item " .. id .. (placeholder(x) and " placeholder is drawn" or " is a placeholder") .. " in one layout only")
      end
      if placeholder(x) and empty_placeholder(y) then
        -- v1's wavy lines stand for the Clay layout's placeholder, which draws nothing.
        ma, mb = {}, {}
      end
      if #ma ~= #mb then
        local sa, sb = {}, {}
        for _, m in ipairs(ma) do sa[#sa + 1] = sig_text(m.sig) end
        for _, m in ipairs(mb) do sb[#sb + 1] = sig_text(m.sig) end
        diff("item " .. id .. " marks: " .. table.concat(sa, " ") .. "  vs  " .. table.concat(sb, " "))
      else
        for k = 1, #ma do
          local p, q = ma[k], mb[k]
          if sig_text(p.sig) ~= sig_text(q.sig) then
            diff("item " .. id .. " mark " .. k .. ": " .. sig_text(p.sig) .. " vs " .. sig_text(q.sig))
          elseif p.count ~= q.count and (same_size or p.sig[1] ~= "hatch") then
            diff("item " .. id .. " mark " .. k .. " (" .. p.sig[1] .. ") strokes: " .. p.count .. " vs " .. q.count)
          elseif same_size and p.count == q.count then
            for o = 1, p.count do
              local pa, pb = p.ops[o].pts, q.ops[o].pts
              local bad = #pa ~= #pb
              -- Clay's boxes are snapped to whole pixels where v1 kept
              -- fractions (equal columns: w / n), so a point may sit up to a
              -- pixel off; a changed seed or shape moves points much more.
              for i = 1, bad and 0 or #pa, 2 do
                if math.abs((pa[i] - x.x) - (pb[i] - y.x)) >= 1 or math.abs((pa[i + 1] - x.y) - (pb[i + 1] - y.y)) >= 1 then
                  bad = true
                  break
                end
              end
              if bad then
                diff("item " .. id .. " mark " .. k .. " (" .. p.sig[1] .. ") stroke " .. o .. " moved inside a box of the same size")
                break
              end
            end
          end
        end
      end
      local wa, wb = words(x), words(y)
      local sw = #wa == #wb
      for i = 1, math.min(#wa, #wb) do
        if wa[i] ~= wb[i] then sw = false end
      end
      if not sw then diff("item " .. id .. " words: " .. table.concat(wa, " "):sub(1, 120) .. "  vs  " .. table.concat(wb, " "):sub(1, 120)) end
    end
  end
  table.sort(diffs)
  return diffs
end

--- Folds (user, 15 Dec): v1 drew every Accordion and SectionBlock open; the
--- Clay layout draws a closed item's title only and adds each title row's
--- "fold:<key>:<i>" tap. So the parts inside a closed item are left out of
--- v1's items, and the fold taps out of the Clay layout's; everything else
--- is compared as before, but a closed item's chevron points the other way
--- (its title words are still compared).
local function without_folds(root, a, b)
  local closed, tap, shut = {}, {}, {}
  for _, it in ipairs(b.items) do
    if tostring(it.id):match("^fold:") then tap[it.id] = it end
  end
  local function under(n)
    for _, ch in ipairs(n.children or {}) do
      closed[tostring(ch.id)] = true
      under(ch)
    end
  end
  local function walk(n)
    if (n.type == "Accordion" or n.type == "SectionBlock") and n.statement then
      local k = 0
      for _, sec in ipairs(n.children) do
        if sec.type == "AccordionItem" or sec.type == "SectionItem" then
          k = k + 1
          local t = tap["fold:" .. n.statement .. ":" .. k]
          if t and t.page ~= 0 then
            shut[tostring(sec.id)] = true
            under(sec)
          end
        end
      end
    end
    for _, ch in ipairs(n.children or {}) do walk(ch) end
  end
  if root then walk(root) end
  local function words_only(it)
    if not shut[tostring(it.id)] then return it end
    local c = {}
    for k, v in pairs(it) do c[k] = v end
    c.ops = {}
    for _, op in ipairs(it.ops) do
      if op.op == "text" then c.ops[#c.ops + 1] = op end
    end
    return c
  end
  local ka, kb = {}, {}
  for _, it in ipairs(a.items) do
    if not closed[tostring(it.id)] then ka[#ka + 1] = words_only(it) end
  end
  for _, it in ipairs(b.items) do
    if not tap[it.id] then kb[#kb + 1] = words_only(it) end
  end
  a.items, b.items = ka, kb
end

local function check(label, root, env)
  local a = v1.build(root, env)
  local b = v2.build(root, env)
  without_folds(root, a, b)
  local diffs = compare(a, b)
  if b.error then diffs[#diffs + 1] = "error card: " .. b.error end
  local detail
  if #diffs > 0 then
    detail = (verbose and table.concat(diffs, "\n    ") or diffs[1]) .. (#diffs > 1 and not verbose and (" (+" .. (#diffs - 1) .. " more)") or "")
  end
  ok(label, #diffs == 0, detail)
end

for _, ex in ipairs(EXAMPLES) do
  local name, lib = ex[1], ex[2]
  local text = harness.read(harness.ROOT .. "/tests/fixtures/pages/" .. name .. ".oui")
  local s = openui.session{ library = lib }
  s:push(text)
  s:finish()
  local second = {}
  for _, n in pairs(s.nodes) do
    if (n.type == "Tabs" or n.type == "Carousel") and n.statement then second[n.statement] = 2 end
  end
  local env = env_for(name)
  for _, scale in ipairs({ 1, 0.6 }) do
    env.scale = scale
    check(name .. " scale " .. scale, s:root(), env)
    if next(second) then
      env.selected = second
      check(name .. " scale " .. scale .. " second page", s:root(), env)
      env.selected = nil
    end
  end
  env.scale = nil
  if name == "gallery/8-images" then
    env.can_image = function() return true end
    check(name .. " images shown", s:root(), env)
    env.can_image = nil
  end
  -- Streamed: every piece is a page of its own.
  local ss = openui.session{ library = lib }
  env.whole = true
  local bad, first, n = 0, nil, 0
  for i = 1, #text, PIECE do
    ss:push(text:sub(i, i + PIECE - 1))
    local a = v1.build(ss:root(), env)
    local b = v2.build(ss:root(), env)
    without_folds(ss:root(), a, b)
    local d = compare(a, b)
    if b.error then d[#d + 1] = "error card: " .. b.error end
    n = n + 1
    if #d > 0 then
      bad = bad + 1
      first = first or ("at " .. math.min(#text, i + PIECE - 1) .. ": " .. d[1])
    end
  end
  env.whole = nil
  ok(name .. " streamed (" .. n .. " pieces)", bad == 0, bad .. " pieces differ, first " .. tostring(first))
end

-- Steps labels never touch (a narrow card once drew "ComparePractice"): at
-- every width, the words of one line of the Steps keep at least half a
-- small gap apart and stay inside the item; when the columns cannot hold
-- their widest words, the steps go one under another.
do
  local text = 'root = Card([steps])\nsteps = Steps([StepsItem("Try", "Order before you learn"), '
    .. 'StepsItem("Compare", "See what a local says"), StepsItem("Practice", "Fill the gaps from memory"), '
    .. 'StepsItem("Understanding", "Come back tomorrow")])'
  local s = openui.session{ library = chat }
  s:push(text)
  s:finish()
  for _, width in ipairs({ 1168, 900, 700, 480, 320 }) do
    for _, scale in ipairs({ 1, 0.6 }) do
      local env = env_for("steps")
      env.width, env.scale = width, scale
      local page = v2.build(s:root(), env)
      local item
      for _, it in ipairs(page.items) do
        if s.nodes[it.id] and s.nodes[it.id].type == "Steps" then item = it end
      end
      local spans, inside, rings = {}, true, 0
      for _, op in ipairs(item and item.ops or {}) do
        if op.op == "text" then
          local w = env.text_width(op.text, op.role)
          spans[#spans + 1] = { y = op.y, x0 = op.x, x1 = op.x + w, text = op.text }
          if op.x < item.x - 1 or op.x + w > item.x + item.w + 1 then inside = false end
        elseif op.op == "stroke" and origin[op.pts] and origin[op.pts][1] == "ellipse" then
          rings = rings + 1
        end
      end
      local touch
      local gap = math.floor(T.space.s * scale / 2)
      for i = 1, #spans do
        for j = i + 1, #spans do
          local a, b = spans[i], spans[j]
          if a.y == b.y and a.x0 < b.x1 + gap and b.x0 < a.x1 + gap then touch = a.text .. "|" .. b.text end
        end
      end
      local label = "Steps at width " .. width .. " scale " .. scale
      ok(label .. ": drawn, one ring per step", item ~= nil and rings == 4, rings)
      ok(label .. ": no two words touch", touch == nil, touch)
      ok(label .. ": every word inside the item", inside)
    end
  end
end

S.done()
