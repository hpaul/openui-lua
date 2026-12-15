-- Checks for the canvas's waiting indicator (adapters/eink/canvas/spinner.lua):
-- the frame sequence (a dot, then 4, 6 and 8 arms, forward and back), the
-- word picked per ask, the box on the 16 px grid and wide enough for its
-- word, every stroke inside the symbol's box, line boil (a new drawing every
-- tick, the same drawing for the same tick), the word drawn the same every
-- tick, and the timing (frames FRAME_S apart, none while busy, a give-up
-- after MAX_S, never raising on junk); and the waiting dots of a streaming
-- card (written one by one, taken away from the left, no boil, a small box on
-- the grid inside the place that waits, the spinner's timing, the first
-- placeholder as their place).
--
-- Usage: luajit tests/canvas_spinner.lua   or   lua tests/canvas_spinner.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
local SP = require("eink.canvas.spinner")
local T = require("eink.tokens")

local S = L.suite("canvas_spinner")
local ok = S.ok

-- A text measure like koreader.paint's: about 0.45 em a character.
local env = {
  text_width = function(text, role)
    local n = 0
    for _ in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do n = n + 1 end
    return n * T.type[role].size * 0.45
  end,
  line_height = function(role) return math.floor(T.type[role].size * 1.1 + 0.5) end,
}

local function ops_digest(item)
  local parts = {}
  for _, op in ipairs(item.ops) do
    parts[#parts + 1] = op.op .. ":" .. tostring(op.pen)
    for _, v in ipairs(op.pts or {}) do parts[#parts + 1] = string.format("%.3f", v) end
  end
  return table.concat(parts, ",")
end

do -- the frame sequence: 6 frames forward, then back, each end twice (Claude Code's)
  local seq = {}
  for t = 0, 2 * SP.CYCLE - 1 do seq[#seq + 1] = SP.frame(t) end
  ok("frame sequence", table.concat(seq, "") == "123456654321123456654321", table.concat(seq, ""))
  local arms = {}
  for i, f in ipairs(SP.FRAMES) do arms[i] = f.arms end
  ok("a dot, then 4, 6 and 8 arms", table.concat(arms, " ") == "0 4 4 6 8 8", table.concat(arms, " "))
  ok("six frames", #SP.FRAMES == 6)
  ok("frame of junk ticks", SP.frame(0 / 0) == 1 and SP.frame(nil) == 1 and SP.frame(-1) == 1)
end

do -- the word: one per ask, from its key, always from the list, about a dozen words
  ok("about a dozen words", #SP.WORDS >= 10 and #SP.WORDS <= 14, #SP.WORDS)
  local known = {}
  for _, w in ipairs(SP.WORDS) do
    known[w] = true
    ok("word ends in an ellipsis: " .. w, w:sub(-3) == "…")
  end
  local seen = {}
  for i = 1, 200 do
    local w = SP.word("ink-" .. i .. "#" .. i)
    ok("word is from the list", known[w], w)
    seen[w] = true
  end
  local n = 0
  for _ in pairs(seen) do n = n + 1 end
  ok("keys pick many words", n >= #SP.WORDS - 2, n)
  ok("same key, same word", SP.word("card-7#3") == SP.word("card-7#3"))
  ok("the spinner keeps its word", SP.new{ key = "card-7#3" }.word == SP.word("card-7#3"))
end

do -- the box: on the screen's 16 px grid at the camera it starts with, as wide as its word needs
  local cam = { x = 37, y = -203, scale = 1, w = 1264, h = 1504, ox = 0, oy = 96 }
  for i = 1, 50 do
    local sp = SP.new{ key = "k" .. i, x = 100 + i * 7.3, y = 500 + i * 11.1, env = env, cam = cam }
    local sx, sy = sp.x - cam.x + cam.ox, sp.y - cam.y + cam.oy
    ok("x on the grid " .. i, sx % 16 == 0, sx)
    ok("y on the grid " .. i, sy % 16 == 0, sy)
    ok("never moved up or left, at most a cell", sp.x >= 100 + i * 7.3 - 1 and sp.x < 100 + i * 7.3 + 16
      and sp.y >= 500 + i * 11.1 - 1 and sp.y < 500 + i * 11.1 + 16)
    ok("height on rows", sp.h % 16 == 0 and sp.h == SP.H)
    ok("width on columns", sp.w % 16 == 0 and sp.w >= SP.MIN_W, sp.w)
    local wi = SP.word_item(sp, env)
    local need = wi.x + env.text_width(sp.word, SP.ROLE) + SP.PAD
    ok("the word fits", need <= sp.w, need .. " > " .. sp.w)
    ok("the word is inside the box's height", wi.y >= 0 and wi.y + wi.h <= sp.h, wi.y .. "+" .. wi.h)
  end
  ok("about 420 x 110 px", SP.MIN_W >= 400 and SP.MIN_W <= 448 and SP.H >= 96 and SP.H <= 128)
  local sp = SP.new{ key = "x", x = 10.6, y = 20.2 }
  ok("no camera: whole px", sp.x == 10 and sp.y == 20 and sp.w == SP.MIN_W)
  local r, sr = SP.rect(sp), SP.symbol_rect(sp)
  ok("symbol inside the box", sr.x >= r.x and sr.y >= r.y and sr.x + sr.w <= r.x + r.w and sr.y + sr.h <= r.y + r.h)
  ok("symbol left of the word", SP.SYMBOL.x + SP.SYMBOL.w <= SP.word_item(sp, env).x)
end

do -- the symbol: every stroke inside its box (pen width included), GLYPH tall at most
  local b = SP.SYMBOL
  local worst = 0
  local tall = { lo = math.huge, hi = -math.huge }
  for k = 1, 40 do
    local sp = SP.new{ key = "ask-" .. k }
    for tick = 0, SP.CYCLE - 1 do
      sp.tick = tick
      local item = SP.symbol_item(sp)
      ok("item is the symbol's box", item.x == b.x and item.y == b.y and item.w == b.w and item.h == b.h)
      local f = SP.FRAMES[SP.frame(tick)]
      ok("ops drawn " .. tick, #item.ops >= (f.arms == 0 and 1 or f.arms))
      for _, op in ipairs(item.ops) do
        local half = (op.pen or 0) / 2 + 1
        for i = 1, #op.pts, 2 do
          local x, y = op.pts[i], op.pts[i + 1]
          local out = math.max(b.x - (x - half), (x + half) - (b.x + b.w), b.y - (y - half), (y + half) - (b.y + b.h))
          if out > worst then worst = out end
          if f.arms == 6 or f.arms == 8 then
            tall.lo, tall.hi = math.min(tall.lo, y), math.max(tall.hi, y)
          end
        end
      end
    end
  end
  ok("every stroke inside the symbol's box", worst <= 0, worst)
  ok("the full star is about GLYPH tall", tall.hi - tall.lo >= SP.GLYPH * 0.8 and tall.hi - tall.lo <= b.h,
    tall.hi - tall.lo)
end

do -- line boil: each tick drawn anew; the same tick of the same ask drawn the same
  local sp = SP.new{ key = "boil" }
  sp.tick = 5
  local a = ops_digest(SP.symbol_item(sp))
  local a2 = ops_digest(SP.symbol_item(sp))
  ok("same tick, same strokes", a == a2)
  sp.tick = 6 -- the same frame (the end held twice), the next tick
  ok("ticks 5 and 6 show one frame", SP.frame(5) == SP.frame(6))
  ok("but boil", ops_digest(SP.symbol_item(sp)) ~= a)
  local doubled, single = 0, 0
  for tick = 0, 200 do
    sp.tick = tick
    local f = SP.FRAMES[SP.frame(tick)]
    if f.arms > 0 then
      local n = #SP.symbol_item(sp).ops
      doubled = doubled + (n - f.arms)
      single = single + f.arms
    end
  end
  local share = doubled / single
  ok("some arms doubled, most not", share > 0.15 and share < 0.55, share)
end

do -- the word drawn the same every tick, without per-word variation
  local sp = SP.new{ key = "w", env = env }
  local w1 = SP.word_item(sp, env)
  sp.tick = 7
  local w2 = SP.word_item(sp, env)
  ok("one text op", #w1.ops == 1 and w1.ops[1].op == "text")
  ok("no words list (no per-word size or baseline)", w1.ops[1].words == nil)
  ok("heading role, heading hand", w1.ops[1].role == "heading" and w1.ops[1].font == T.heading_hand)
  ok("same every tick", w1.ops[1].x == w2.ops[1].x and w1.ops[1].y == w2.ops[1].y and w1.ops[1].text == w2.ops[1].text)
  ok("no env: still a word", SP.word_item(sp, nil).ops[1].text == sp.word)
end

do -- timing: FRAME_S apart, paused while busy, resumed at once, stop after MAX_S
  ok("about 2 frames/s", SP.FRAME_S == 0.5)
  local sp = SP.new{ key = "t" }
  SP.start(sp, 100)
  local go, nt = SP.step(sp, 100.2, false)
  ok("not before FRAME_S", go == false and nt == 100.5)
  go, nt = SP.step(sp, 100.5, false)
  ok("a frame at FRAME_S", go == true and sp.tick == 1 and nt == 101)
  go, nt = SP.step(sp, 101, true)
  ok("busy: none, look again soon", go == false and sp.tick == 1 and nt == 101 + SP.PAUSE_S)
  go, nt = SP.step(sp, 101.25, true)
  ok("still busy", go == false and sp.tick == 1)
  go, nt = SP.step(sp, 101.5, false)
  ok("resumed at once", go == true and sp.tick == 2 and nt == 102)
  -- A scripted 30 s at 50 ms steps with busy stretches: frames never closer than FRAME_S, none while busy.
  local sp2 = SP.new{ key = "s" }
  SP.start(sp2, 0)
  local last, closest, frames, during = 0, math.huge, 0, 0
  for i = 1, 600 do
    local t = i * 0.05
    local busy = (t > 5 and t < 8) or (t > 20 and t < 20.6)
    local g = SP.step(sp2, t, busy)
    if g == true then
      frames = frames + 1
      if busy then during = during + 1 end
      closest = math.min(closest, t - last)
      last = t
    end
  end
  ok("frames never closer than FRAME_S", closest >= SP.FRAME_S - 1e-9, closest)
  ok("no frame while busy", during == 0, during)
  ok("about 2 per second otherwise", frames >= 48 and frames <= 54, frames)
  go = SP.step(sp2, SP.MAX_S + 1, false)
  ok("gives up after MAX_S", go == "stop")
  -- A step before start starts it.
  local sp3 = SP.new{ key = "u" }
  go, nt = SP.step(sp3, 5, false)
  ok("first step starts it", go == false and nt == 5 + SP.FRAME_S and sp3.born == 5)
end

do -- junk never raises
  for _, j in ipairs(L.JUNK) do
    local fine = pcall(function()
      local sp = SP.new{ key = j, x = j, y = j, cam = { x = j, y = j, scale = 1 }, env = { text_width = function() return j end } }
      SP.rect(sp)
      SP.word_item(sp, { line_height = function() return j end })
      sp.tick = 3
      SP.symbol_item(sp)
      SP.step(sp, j, j)
      SP.step(sp, 1, false)
      SP.frame(j)
    end)
    ok("junk " .. tostring(j), fine)
  end
  ok("junk opts", pcall(SP.new, nil) and pcall(SP.new, 5))
end

-- The waiting dots (a streaming card's next text) ---------------------------------------------

-- The dots an item draws, as a string like the frames ("·", "··", "···", " ··", "  ·", ""):
-- the dot slots of a dots box (d.gap apart) that have ink.
local function dots_shown(d, item)
  local on = {}
  for _, op in ipairs(item.ops) do
    local sx = 0
    for i = 1, #op.pts, 2 do sx = sx + op.pts[i] end
    local cx = sx / (#op.pts / 2)
    on[math.floor((cx - SP.DOTS_PAD - d.r) / d.gap + 0.5) + 1] = true
  end
  local s, last = "", 0
  for i = 1, 3 do if on[i] then last = i end end
  for i = 1, last do s = s .. (on[i] and "·" or " ") end
  return s
end

do -- the frames: written one by one, then taken away one by one from the left; 6 frames, a 3 s loop
  ok("six dot frames", #SP.DOTS_FRAMES == 6)
  local d = SP.dots{ key = "ans-1", x = 40, y = 200, lh = 70 }
  local seq = {}
  for tick = 0, 11 do
    d.tick = tick
    seq[#seq + 1] = "[" .. dots_shown(d, SP.dots_item(d)) .. "]"
  end
  local want = "[·][··][···][ ··][  ·][][·][··][···][ ··][  ·][]"
  ok("dots like a pen: ·, ··, ···, then away from the left", table.concat(seq) == want, table.concat(seq))
  ok("one step every FRAME_S: a 3 s loop", SP.FRAME_S * #SP.DOTS_FRAMES == 3)
  ok("dot frame of junk ticks", SP.dots_frame(0 / 0) == 1 and SP.dots_frame(nil) == 1 and SP.dots_frame(-1) == 6)
end

do -- calm: no boil (a frame that repeats is the same ink), and a step changes one dot only
  local d = SP.dots{ key = "ans-calm", x = 0, y = 0, lh = 70 }
  local function frame_ops(tick) d.tick = tick return SP.dots_item(d).ops end
  for tick = 0, 5 do
    ok("tick " .. tick .. " and " .. (tick + 6) .. " draw the same ink",
      ops_digest({ ops = frame_ops(tick) }) == ops_digest({ ops = frame_ops(tick + 6) }))
  end
  -- Each dot drawn the same in every frame it is in.
  local seen = {}
  local same = true
  for tick = 0, 5 do
    for _, op in ipairs(frame_ops(tick)) do
      local k = string.format("%.3f", op.pts[1])
      local dg = ops_digest({ ops = { op } })
      for _, v in pairs(seen) do if v.k == k and v.dg ~= dg then same = false end end
      seen[#seen + 1] = { k = k, dg = dg }
    end
  end
  ok("a dot looks the same in every frame it is in", same)
  ok("ink only, filled dots (A2 is black and white)", (function()
    for tick = 0, 5 do
      for _, op in ipairs(frame_ops(tick)) do
        if op.op ~= "fill" or op.color ~= nil then return false end
      end
    end
    return true
  end)())
  ok("other cards draw other dots", ops_digest({ ops = frame_ops(2) }) ~= ops_digest({ ops = (function()
    local e = SP.dots{ key = "ans-other", x = 0, y = 0, lh = 70 }
    e.tick = 2
    return SP.dots_item(e).ops
  end)() }))
end

do -- the box: small, on the screen's 16 px grid, inside the place that waits, every dot inside it
  local cam = { x = 37, y = -203, scale = 1, w = 1264, h = 1504, ox = 0, oy = 96 }
  local worst = 0
  for i = 1, 60 do
    local lh = 30 + i
    local x, y = 100 + i * 7.3, 500 + i * 11.1
    local d = SP.dots{ key = "c" .. i, x = x, y = y, lh = lh, cam = cam }
    local r = SP.dots_rect(d)
    local sx, sy = r.x - cam.x + cam.ox, r.y - cam.y + cam.oy
    ok("dots x on the grid " .. i, sx % 16 == 0, sx)
    ok("dots y on the grid " .. i, sy % 16 == 0, sy)
    ok("dots box on whole rows and columns " .. i, r.w % 16 == 0 and r.h % 16 == 0 and r.w <= 96 and r.h <= 48,
      r.w .. "x" .. r.h)
    -- A slot is a line tall and a gap more (box.lua Decl:slot): the dots stay inside it.
    ok("inside the place that waits " .. i, r.x >= math.floor(x) and r.y >= math.floor(y)
      and r.y + r.h <= y + lh + 16, string.format("%d,%d %dx%d in %.1f,%.1f lh %d", r.x, r.y, r.w, r.h, x, y, lh))
    for tick = 0, 5 do
      d.tick = tick
      local item = SP.dots_item(d)
      ok("item is the dots' box", item.x == 0 and item.y == 0 and item.w == d.w and item.h == d.h)
      for _, op in ipairs(item.ops) do
        for k = 1, #op.pts, 2 do
          local px, py = op.pts[k], op.pts[k + 1]
          worst = math.max(worst, -px, px - d.w, -py, py - d.h)
        end
      end
    end
  end
  ok("every dot inside the box", worst <= 0, worst)
  -- Sized to the body text: bigger line, bigger dots.
  local small, big = SP.dots{ key = "s", lh = 40 }, SP.dots{ key = "s", lh = 80 }
  ok("dots sized to the line height", big.r > small.r and big.gap > small.gap, small.r .. " " .. big.r)
  local d = SP.dots{ key = "n", x = 10.6, y = 20.2, lh = 70 }
  ok("no camera: whole px", d.x == 10 and d.y == math.floor(d.y))
end

do -- timing: the spinner's step (FRAME_S apart, paused while busy); a move keeps the beat
  local d = SP.dots{ key = "t", lh = 70 }
  SP.start(d, 50)
  local go, nt = SP.step(d, 50.2, false)
  ok("dots: not before FRAME_S", go == false and nt == 50.5)
  go, nt = SP.step(d, 50.5, false)
  ok("dots: a step at FRAME_S", go == true and d.tick == 1 and nt == 51)
  go, nt = SP.step(d, 51, true)
  ok("dots: busy, none", go == false and d.tick == 1 and nt == 51 + SP.PAUSE_S)
  go = SP.step(d, 51.5, false)
  ok("dots: resumed", go == true and d.tick == 2)
  local m = SP.dots{ key = "t", x = 0, y = 300, lh = 70, from = d }
  ok("moved dots keep their frame and beat", m.tick == d.tick and m.sent == d.sent and m.born == d.born)
  ok("moved dots are at the new place", m.y > d.y)
  ok("same place", SP.dots_same(d, 0, 0, 70) and not SP.dots_same(d, 0, 300, 70) and not SP.dots_same(d, 0, 0, 60))
  go = SP.step(m, 50 + SP.MAX_S, false)
  ok("dots give up after MAX_S", go == "stop")
end

do -- the next text's place: the first placeholder in the items (reading order)
  local items = {
    { id = "root", x = 0, y = 0, w = 400, h = 300, ops = { {} } },
    { id = "h", x = 10, y = 10, w = 380, h = 40, ops = { {} } },
    { id = "await:a1", placeholder = true, x = 10, y = 60, w = 380, h = 100, ops = {} },
    { id = "await:a2", placeholder = true, x = 10, y = 170, w = 380, h = 100, ops = {} },
  }
  local s = SP.next_spot(items)
  ok("the first placeholder", s and s.x == 10 and s.y == 60 and s.w == 380 and s.h == 100)
  ok("a copy, not the item", s ~= items[3])
  ok("none waits: nil", SP.next_spot({ items[1], items[2] }) == nil)
  ok("no items: nil", SP.next_spot({}) == nil and SP.next_spot(nil) == nil)
  ok("a placeholder with a junk box is passed over", SP.next_spot({ { placeholder = true, x = 0 / 0, y = 1, w = 1, h = 1 },
    items[4] }).y == 170)
end

do -- junk never raises (dots)
  for _, j in ipairs(L.JUNK) do
    local fine = pcall(function()
      local d = SP.dots{ key = j, x = j, y = j, lh = j, cam = { x = j, y = j, scale = 1 }, from = { tick = j, sent = j } }
      SP.dots_rect(d)
      d.tick = j
      SP.dots_item(d)
      SP.step(d, j, j)
      SP.dots_same(d, j, j, j)
      SP.dots_frame(j)
      SP.next_spot({ { placeholder = true, x = j, y = j, w = j, h = j }, j })
      SP.next_spot(j)
    end)
    ok("dots junk " .. tostring(j), fine)
  end
  ok("dots junk opts", pcall(SP.dots, nil) and pcall(SP.dots, 5))
end

S.done()
