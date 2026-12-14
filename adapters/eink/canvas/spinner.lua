--[[
The canvas's waiting indicator (the spinner): while an ask is on its way, a
hand-drawn star that grows and shrinks next to a playful word ("Pondering…"),
at the place where the answer card will appear. Like Claude Code's spinner
(· ✢ ✳ ✶ ✻ ✽, then back), but drawn with our own pen strokes for e-ink:

  - the symbol, GLYPH px tall, goes through FRAMES (a dot, then 4, 6 and 8
    arms), forward and back (CYCLE ticks, the ends held twice, as Claude
    Code does); one tick per FRAME_S;
  - each arm is a rough line (eink.hand line) of uneven length that crosses
    the centre a little and overshoots its end a little; some arms are
    doubled (the second, calmer stroke of a double line);
  - every tick is drawn with a new seed, so even a frame that repeats
    "boils" (line boil, as in hand-drawn animation);
  - the word is Caveat at heading size (tokens T.type.heading, the heading
    hand), one per ask, picked by the ask's key; it is drawn the same way
    every tick (no per-word variation), so only the symbol changes.

    local SP = require("eink.canvas.spinner")
    local sp = SP.new{ key = "ink-3#2", x = 400, y = 900, env = env, cam = cam }
    -- env: { text_width = fn(text, role, bold, hand), line_height = fn(role, hand) }
    -- (koreader.paint env); cam: eink.canvas.camera, to put the box on the
    -- screen's 16 px grid (optional)
    SP.rect(sp)            -- its box in canvas units { x, y, w, h }
    SP.symbol_rect(sp)     -- the symbol's box in canvas units (all that changes per tick)
    SP.word_item(sp, env)  -- the word: an item { x, y, w, h, ops } for koreader.paint draw
    SP.symbol_item(sp)     -- the symbol at sp.tick: an item, box-local px
    SP.start(sp, t)        -- the first frame was shown at time t
    local go, next_t = SP.step(sp, t, busy)
    -- go: true (sp.tick advanced: draw and refresh the symbol now), false
    -- (wait), or "stop" (it ran MAX_S: give up); next_t: when to call again.
    -- busy: the view moves or the pen writes (no frame now; it pauses)
    SP.frame(tick)         -- the frame (1..#FRAMES) shown at a tick
    SP.word(key)           -- the word an ask's key picks

Coordinates of items are box-local px (0, 0 at the box's top left).
Pure Lua: no host calls, no globals, no clock inside (time is passed in).
]]

local T = require("eink.tokens")
local hand = require("eink.hand")
local draw = require("eink.draw")

local floor, ceil, max = math.floor, math.ceil, math.max
local sin, cos, rad = math.sin, math.cos, math.rad

local M = {}

M.FRAME_S = 0.5   -- s between two frames (about 2 frames/s); longer than one A2 of the symbol takes
M.PAUSE_S = 0.25  -- s between looks while the view moves or the pen writes
M.MAX_S = 660     -- s: a spinner gives up after this (longer than any wait for an answer: EDIT_WAIT 600 s)
M.GRID = 16       -- px: the panel's refresh rows (plan §5.3)
M.H = 112         -- px: the box's height (7 rows of GRID)
M.MIN_W = 432     -- px: the box's least width (27 columns of GRID)
M.GLYPH = 88      -- px: the symbol's height (its arms' longest reach is half of it; about 80 px drawn)
M.SYMBOL = { x = 0, y = 0, w = 112, h = 112 } -- px: the symbol's box in the spinner's box (with room for jitter)
M.GAP = 12        -- px between the symbol's box and the word
M.PAD = 16        -- px right of the word
M.DOT_R = 9       -- px: the dot's radius (frame 1)
M.LEN = { 0.78, 0.98 }  -- an arm's length, as a share of its reach: uneven, between these
M.OVERSHOOT = 0.08      -- an arm ends up to this share past its length
M.CROSS = 5       -- px: an arm starts up to this far on the far side of the centre
M.TWIST = 8       -- degrees: the whole star turns by up to this either way each tick
M.ARM_JITTER = 7  -- degrees: each arm's angle moves by up to this either way
M.DOUBLE = 0.35   -- the chance that an arm is doubled
-- The pen's roughness for arms: a rough line (eink.hand) wobblier than the
-- page's marks (T.rough.mark), so the star looks sketched.
M.ROUGH = { roughness = 1.3, bowing = 6 }

-- The frames, smallest first: Claude Code's · ✢ ✳ ✶ ✻ ✽ as a dot, then
-- stars of 4, 6 and 8 arms (`reach`: share of GLYPH / 2; `turn`: degrees).
M.FRAMES = {
  { arms = 0 },
  { arms = 4, reach = 0.55, turn = 45, pen = T.pen.medium },
  { arms = 4, reach = 1.0, turn = 0, pen = T.pen.medium },
  { arms = 6, reach = 1.0, turn = 90, pen = T.pen.medium },
  { arms = 8, reach = 0.85, turn = 0, pen = T.pen.medium },
  { arms = 8, reach = 1.0, turn = 22.5, pen = T.pen.bold },
}
M.CYCLE = 2 * #M.FRAMES -- ticks: forward, then back (each end shown twice)

-- One word per ask (Claude Code's "-ing…" words, ours about writing by hand).
M.WORDS = {
  "Pondering…", "Scribbling…", "Inking…", "Doodling…", "Mulling…", "Sketching…",
  "Musing…", "Noodling…", "Jotting…", "Puzzling…", "Brewing…", "Tinkering…",
}

M.ROLE = "heading" -- the word's type role (T.type), in T.heading_hand

local function styles()
  local single, double = {}, {}
  for k, v in pairs(T.style("mark")) do single[k], double[k] = v, v end
  for k, v in pairs(M.ROUGH) do single[k], double[k] = v, v end
  single.strokes, double.strokes = 1, 2
  return single, double
end
local SINGLE, DOUBLE = styles()

local function finite(v) return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge end

--- The frame (1..#FRAMES) shown at tick `tick` (0, 1, 2, ...).
function M.frame(tick)
  local n = #M.FRAMES
  local k = floor(finite(tick) and tick or 0) % M.CYCLE
  if k < n then return k + 1 end
  return M.CYCLE - k
end

--- The word an ask's key picks.
function M.word(key)
  return M.WORDS[hand.seed(tostring(key)) % #M.WORDS + 1]
end

local function snap(v, cam_v, origin)
  local g = M.GRID
  local s = v - cam_v + origin
  return ceil(s / g) * g - origin + cam_v
end

--- A spinner for the ask `key` at canvas point x, y (the answer's place).
function M.new(o)
  o = type(o) == "table" and o or {}
  local key = tostring(o.key or "ask")
  local x = finite(o.x) and floor(o.x) or 0
  local y = finite(o.y) and floor(o.y) or 0
  local cam = o.cam
  -- On the screen's grid now, so its refreshes are not widened (the camera
  -- may move later; the host aligns every refresh anyway).
  if type(cam) == "table" and cam.scale == 1 and finite(cam.x) and finite(cam.y) then
    x = snap(x, cam.x, finite(cam.ox) and cam.ox or 0)
    y = snap(y, cam.y, finite(cam.oy) and cam.oy or 0)
  end
  local sp = { key = key, seed = hand.seed(key), word = M.word(key), x = x, y = y, w = M.MIN_W, h = M.H,
    tick = 0, sent = nil, born = nil }
  local env = o.env
  if type(env) == "table" and env.text_width then
    local ok, tw = pcall(env.text_width, sp.word, M.ROLE, nil, T.heading_hand)
    if ok and finite(tw) and tw > 0 then
      local need = M.SYMBOL.x + M.SYMBOL.w + M.GAP + ceil(tw) + M.PAD
      sp.w = max(M.MIN_W, ceil(need / M.GRID) * M.GRID)
    end
  end
  return sp
end

function M.rect(sp) return { x = sp.x, y = sp.y, w = sp.w, h = sp.h } end

function M.symbol_rect(sp)
  local b = M.SYMBOL
  return { x = sp.x + b.x, y = sp.y + b.y, w = b.w, h = b.h }
end

--- The word as an item (box-local px), centred in the box's height.
function M.word_item(sp, env)
  local lh = M.H * 0.8
  if type(env) == "table" and env.line_height then
    local ok, h = pcall(env.line_height, M.ROLE, T.heading_hand)
    if ok and finite(h) and h > 0 then lh = h end
  end
  local x = M.SYMBOL.x + M.SYMBOL.w + M.GAP
  local y = floor((M.H - lh) / 2 + 0.5)
  return { x = x, y = y, w = sp.w - x, h = floor(lh + 0.5),
    ops = { { op = "text", text = sp.word, x = x, y = y, role = M.ROLE, font = T.heading_hand } } }
end

--- The symbol at sp.tick as an item (box-local px): new jitter every tick.
function M.symbol_item(sp)
  local b = M.SYMBOL
  local cx, cy = b.x + b.w / 2, b.y + b.h / 2
  local f = M.FRAMES[M.frame(sp.tick)]
  local rnd = hand.rng(hand.seed(sp.key .. "/" .. tostring(sp.tick)))
  local function seed() return floor(rnd() * 2147483645) + 1 end
  local ops = {}
  if f.arms == 0 then
    draw.ink_dot(ops, cx - M.DOT_R + (rnd() * 2 - 1) * 2, cy - M.DOT_R + (rnd() * 2 - 1) * 2, M.DOT_R, seed())
  else
    local reach = M.GLYPH / 2 * f.reach
    local base = f.turn + (rnd() * 2 - 1) * M.TWIST
    for j = 0, f.arms - 1 do
      local a = rad(base + j * 360 / f.arms + (rnd() * 2 - 1) * M.ARM_JITTER)
      local dx, dy = cos(a), sin(a)
      local len = reach * (M.LEN[1] + rnd() * (M.LEN[2] - M.LEN[1])) * (1 + rnd() * M.OVERSHOOT)
      local back = rnd() * M.CROSS
      local st = rnd() < M.DOUBLE and DOUBLE or SINGLE
      local s = seed()
      draw.strokes(ops, hand.line(cx - dx * back, cy - dy * back, cx + dx * len, cy + dy * len, st, s), f.pen, s)
    end
  end
  return { x = b.x, y = b.y, w = b.w, h = b.h, ops = ops }
end

--- The first frame was shown at time t.
function M.start(sp, t)
  if not finite(t) then return end
  sp.sent, sp.born = t, t
end

--- What to do at time t (see the header). Frames are FRAME_S apart at
--- least (so at most one refresh of the spinner is in flight), none while
--- `busy`; a frame held back by `busy` goes as soon as it is over.
function M.step(sp, t, busy)
  if not finite(t) then return false, nil end
  if not sp.sent then M.start(sp, t) end
  if t - sp.born >= M.MAX_S then return "stop", nil end
  local due = sp.sent + M.FRAME_S
  if t < due then return false, due end
  if busy then return false, t + M.PAUSE_S end
  sp.tick = sp.tick + 1
  sp.sent = t
  return true, t + M.FRAME_S
end

return M
