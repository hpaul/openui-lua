-- Checks for the canvas's waiting indicator (adapters/eink/canvas/spinner.lua):
-- the frame sequence (a dot, then 4, 6 and 8 arms, forward and back), the
-- word picked per ask, the box on the 16 px grid and wide enough for its
-- word, every stroke inside the symbol's box, line boil (a new drawing every
-- tick, the same drawing for the same tick), the word drawn the same every
-- tick, and the timing (frames FRAME_S apart, none while busy, a give-up
-- after MAX_S, never raising on junk).
--
-- Usage: luajit tests/canvas_spinner.lua   or   lua tests/canvas_spinner.lua

local function script_dir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return path:match("^(.*)/[^/]*$") or "."
end
package.path = script_dir() .. "/?.lua;" .. package.path

local L = require("canvas_lib")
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

S.done()
