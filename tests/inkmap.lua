-- Checks for the ink map (adapters/eink/inkmap.lua): word and line groups on
-- real Kobo handwriting (tests/fixtures/ink/kobo-real.lua, judged by eye) and
-- on synthetic handwriting with known words; ids in reading order, stable for
-- the same strokes, and kept across an erase (opts.prev); every stroke in
-- exactly one word; random and odd strokes never raise.
--
-- Usage: luajit tests/inkmap.lua   or   lua tests/inkmap.lua

local function script_dir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return path:match("^(.*)/[^/]*$") or "."
end
package.path = script_dir() .. "/?.lua;" .. package.path

local L = require("canvas_lib")
local inkmap = require("eink.inkmap")

local S = L.suite("inkmap")
local ok = S.ok
local sin, cos, pi, max, sqrt = math.sin, math.cos, math.pi, math.max, math.sqrt
local MM = 300 / 25.4

local function key(t)
  local c = {}
  for i, v in ipairs(t) do c[i] = v end
  table.sort(c)
  return table.concat(c, ",")
end

-- Every stroke index 1..n in exactly one word.
local function partition(m, n)
  local seen = {}
  for _, W in ipairs(m.words) do
    for _, i in ipairs(W.strokes) do
      if seen[i] then return false end
      seen[i] = true
    end
  end
  for i = 1, n do if not seen[i] then return false end end
  return true
end

-- Real ink ------------------------------------------------------------------------

do
  local pages = dofile(L.TESTS .. "/fixtures/ink/kobo-real.lua")
  local hit, total, whole = 0, 0, true
  for _, page in ipairs(pages) do
    local strokes = {}
    for k, s in ipairs(page.strokes) do
      local pts = {}
      for x, y in s:gmatch("(%-?%d+),(%-?%d+)") do pts[#pts + 1] = { x = tonumber(x), y = tonumber(y) } end
      strokes[k] = pts
    end
    local m = inkmap.build(strokes)
    if not partition(m, #strokes) then whole = false end
    local pred = {}
    for _, W in ipairs(m.words) do pred[key(W.strokes)] = true end
    for _, g in ipairs(page.truth) do
      total = total + 1
      if pred[key(g)] then hit = hit + 1 end
    end
  end
  -- The floor is today's score (28 of 34 at WORD_GAP 0.5); a change that
  -- groups real ink worse fails here. The P0 rule (WORD_GAP 0.35, dots by
  -- the word's top only) gets 23 of these 34.
  ok(string.format("real Kobo ink: %d of %d groups exactly right (floor 28)", hit, total), hit >= 28, hit)
  ok("real Kobo ink: every stroke in exactly one word", whole)
end

-- Synthetic handwriting (the P0 generator, p0/h9/synth.lua) -------------------------

local ASC, DESC = "bdfhklt", "gjpqy"
local function synth(lines, xh_mm, r, opts)
  opts = opts or {}
  local xh = xh_mm * MM
  local strokes, truth, nwords = {}, {}, 0
  for li, line in ipairs(lines) do
    local slope = (r.f() * 2 - 1) * (opts.slope or 3) * pi / 180
    local x = 60 + r.f() * 30
    local base = 120 + (li - 1) * xh * (opts.spacing or 2.8)
    for word in line:gmatch("%S+") do
      nwords = nwords + 1
      local wi = nwords
      local cur = {}
      local function flush()
        if #cur > 2 then strokes[#strokes + 1] = cur; truth[#strokes] = wi end
        cur = {}
      end
      for k = 1, #word do
        local ch = word:sub(k, k)
        if k > 1 and r.f() < (opts.lift or 0.25) then flush(); x = x + xh * (0.05 + r.f() * 0.2) end
        local lw = xh * (0.5 + r.f() * 0.25)
        local top = ASC:find(ch, 1, true) and 1.9 or 1
        local bot = DESC:find(ch, 1, true) and -0.8 or 0
        local wob = (r.f() * 2 - 1) * 0.08 * xh
        for s = 0, 10 do
          local t = s / 10
          local px = x + lw * t
          local h = (t < 0.5) and top or (bot < 0 and bot or 0.05)
          cur[#cur + 1] = { x = px, y = base - xh * h * sin(pi * t) * (0.9 + r.f() * 0.1) + wob + (px - 60) * math.tan(slope) }
        end
        if ch == "i" or ch == "j" then
          flush()
          local dx, dy = x + lw * 0.5, base - xh * 1.5 + (x - 60) * math.tan(slope)
          strokes[#strokes + 1] = { { x = dx, y = dy }, { x = dx + 3, y = dy + 2 }, { x = dx + 4, y = dy + 1 } }
          truth[#strokes] = wi
        end
        x = x + lw
      end
      flush()
      local g = sqrt(-2 * math.log(max(r.f(), 1e-9))) * cos(2 * pi * r.f())
      x = x + xh * max(opts.gap_min or 0.35, (opts.gap or 1.1) + (opts.gap_sd or 0.3) * g)
    end
  end
  return strokes, truth, nwords
end

local TEXT = { "the quick brown fox jumps over", "the lazy dog while it is still light",
  "lunch at noon then a walk to the levada", "is it right that this costs twelve euro" }

do
  -- Word gaps like the real ink's (median 1.1 x-heights, see inkmap.lua).
  local r = L.rng(701)
  local exact, total, lines_ok, pages = 0, 0, 0, 60
  for _ = 1, pages do
    local strokes, truth, n = synth(TEXT, r.pick({ 3, 4, 6 }), r)
    local m = inkmap.build(strokes)
    local sets = {}
    for i, w in pairs(truth) do sets[w] = sets[w] or {}; sets[w][#sets[w] + 1] = i end
    local want = {}
    for _, s in pairs(sets) do want[key(s)] = true end
    for _, W in ipairs(m.words) do if want[key(W.strokes)] then exact = exact + 1 end end
    total = total + n
    if #m.lines == #TEXT then lines_ok = lines_ok + 1 end
  end
  ok(string.format("synthetic ink: %.0f %% of words exactly right (at least 90 %%)", 100 * exact / total), exact / total >= 0.9)
  ok(string.format("synthetic ink: %.0f %% of pages have the right lines (at least 90 %%)", 100 * lines_ok / pages), lines_ok / pages >= 0.9)
end

-- Ids ----------------------------------------------------------------------------------

-- Two lines of three "words", each one stroke, plus an i-dot over word 2.
local function word_stroke(x, y, w)
  local s = {}
  for k = 0, 10 do s[#s + 1] = { x = x + w * k / 10, y = y - 40 * sin(pi * k / 10) } end
  return s
end

do
  local strokes = {
    word_stroke(400, 300, 150), word_stroke(100, 300, 150), word_stroke(250 + 30, 300, 80),
    word_stroke(100, 500, 200), word_stroke(400, 500, 120),
  }
  strokes[6] = { { x = 300, y = 240 }, { x = 302, y = 242 } } -- the dot over stroke 3
  local m = inkmap.build(strokes)
  local order = {}
  for _, W in ipairs(m.words) do order[#order + 1] = W.id .. "=" .. key(W.strokes) end
  ok("words in reading order, dot joined", table.concat(order, " ") == "w1=2 w2=3,6 w3=1 w4=4 w5=5", table.concat(order, " "))
  ok("lines in reading order", #m.lines == 2 and m.lines[1].id == "l1" and table.concat(m.lines[1].words, ",") == "w1,w2,w3"
    and table.concat(m.lines[2].words, ",") == "w4,w5")
  ok("word and line lookups", inkmap.word(m, "w2").line == "l1" and inkmap.line(m, "l2").box.y < 520 and inkmap.word(m, "w9") == nil)
  local again = inkmap.build(strokes)
  local same = #again.words == #m.words
  for i, W in ipairs(m.words) do
    local V = again.words[i]
    if V.id ~= W.id or key(V.strokes) ~= key(W.strokes) or V.box.x ~= W.box.x then same = false end
  end
  ok("the same strokes give the same ids and boxes", same)

  -- Erase word w1 (stroke 2): the others keep their ids.
  local kept = { strokes[1], strokes[3], strokes[4], strokes[5], strokes[6] }
  local m2 = inkmap.build(kept, { prev = m })
  local ids = {}
  for _, W in ipairs(m2.words) do ids[#ids + 1] = W.id end
  ok("erasing a word removes only its id", table.concat(ids, ",") == "w2,w3,w4,w5", table.concat(ids, ","))
  -- Write a new word: it gets a fresh number.
  kept[#kept + 1] = word_stroke(700, 500, 100)
  local m3 = inkmap.build(kept, { prev = m2 })
  local last = m3.words[#m3.words]
  ok("a new word gets a fresh id after the old ones", last.id == "w6" and m3.next == 7, last.id)
  -- Strokes with an id field match by id, so copies of the strokes keep ids too.
  local function copy(s, id)
    local c = { id = id }
    for k, p in ipairs(s) do c[k] = { x = p.x, y = p.y } end
    return c
  end
  local a = {}
  for k, s in ipairs(strokes) do a[k] = copy(s, "s" .. k) end
  local ma = inkmap.build(a)
  local b = {}
  for k = 1, #strokes do if k ~= 2 then b[#b + 1] = copy(strokes[k], "s" .. k) end end
  local mb = inkmap.build(b, { prev = ma })
  ids = {}
  for _, W in ipairs(mb.words) do ids[#ids + 1] = W.id end
  ok("strokes matched by their id field", table.concat(ids, ",") == "w2,w3,w4,w5", table.concat(ids, ","))
end

-- Odd and random input ------------------------------------------------------------------------

do
  ok("no strokes: nothing", #inkmap.build({}).words == 0 and #inkmap.build(nil).lines == 0)
  local m = inkmap.build({ { { x = 5, y = 5 } } })
  ok("a single dot is a word", #m.words == 1 and m.words[1].id == "w1")
  local r = L.rng(702)
  local raised, lost = 0, 0
  for _ = 1, 2000 do
    local strokes = {}
    for k = 1, r.int(0, 40) do
      local s = {}
      local kind = r.f()
      if kind < 0.05 then
        s = r.pick(L.JUNK)
      else
        local x, y = r.num(-2000, 2000), r.num(-2000, 2000)
        for _ = 1, r.int(0, 30) do
          x, y = x + r.num(-30, 30), y + r.num(-30, 30)
          if r.f() < 0.03 then s[#s + 1] = { x = r.pick(L.JUNK), y = y } else s[#s + 1] = { x = x, y = y } end
        end
      end
      strokes[k] = s
    end
    local good, m2 = pcall(inkmap.build, strokes, r.f() < 0.3 and { prev = r.pick({ {}, { words = 5 }, { words = { { id = "w1", keys = { 1 } } }, next = 4 } }) } or nil)
    if not good then
      raised = raised + 1
      if raised < 3 then print("  " .. tostring(m2)) end
    else
      -- Every stroke with a usable point is in exactly one word.
      local usable = {}
      for k, s in ipairs(strokes) do
        if type(s) == "table" then
          for _, p in ipairs(s) do
            if type(p) == "table" and type(p.x) == "number" and p.x == p.x and p.x ~= math.huge and p.x ~= -math.huge
              and type(p.y) == "number" then usable[k] = true end
          end
        end
      end
      local seen = {}
      for _, W in ipairs(m2.words) do for _, i in ipairs(W.strokes) do
        if seen[i] or not usable[i] then lost = lost + 1 end
        seen[i] = true
      end end
      for k in pairs(usable) do if not seen[k] then lost = lost + 1 end end
    end
  end
  ok("2,000 random pages never raise", raised == 0, raised)
  ok("random pages: every usable stroke in exactly one word", lost == 0, lost)
end

S.done()
