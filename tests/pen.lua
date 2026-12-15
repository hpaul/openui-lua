-- Checks for the pen recognizer and its hit testing (adapters/eink/pen.lua):
-- synthetic strokes of every gesture, in several shapes, sizes and
-- directions, with hand jitter; near misses that must not count; the action
-- each gesture takes on each kind of item; and, end to end, pen gestures on
-- a form laid out by adapters/eink/layout.lua changing the session.
--
-- Usage: luajit tests/pen.lua   or   lua tests/pen.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
local TESTS = L.TESTS
package.path = TESTS .. "/?.lua;" .. TESTS .. "/../adapters/?.lua;" .. package.path

local harness = require("harness")
local openui = harness.openui
local js = openui.js
local T = require("eink.tokens")
local layout = require("eink.layout")
local pen = require("eink.pen")

local MM = pen.MM
local CHAT = assert(openui.library(harness.read(harness.ROOT .. "/examples/library/openui-chat.json")))
local pi, sin, cos = math.pi, math.sin, math.cos

local S = L.suite("pen")
local ok = S.ok

-- Synthetic pen input ---------------------------------------------------------

-- Park-Miller random numbers: the same jitter under every Lua.
local seed = 12345
local function rand()
  seed = (seed * 16807) % 2147483647
  return seed / 2147483647
end

local RATE = 257          -- points per second, as the Kobo's pen panel sends
local SPEED = 120 * MM    -- pixels per second, a calm writing speed
local JITTER = 0.25 * MM  -- hand tremor

--- A stroke through the corner points `pts` ({x, y} in pixels), sampled
--- along its length at the pen's rate, with jitter; times from `t0`.
local function stroke(pts, t0, jitter)
  jitter = jitter or JITTER
  local out = {}
  local t = t0 or 0
  local step = SPEED / RATE
  out[1] = { x = pts[1][1], y = pts[1][2], t = t }
  for i = 2, #pts do
    local ax, ay, bx, by = pts[i - 1][1], pts[i - 1][2], pts[i][1], pts[i][2]
    local len = math.sqrt((bx - ax) ^ 2 + (by - ay) ^ 2)
    local n = math.max(1, math.floor(len / step))
    for k = 1, n do
      t = t + 1 / RATE
      out[#out + 1] = { x = ax + (bx - ax) * k / n + (rand() - 0.5) * 2 * jitter,
        y = ay + (by - ay) * k / n + (rand() - 0.5) * 2 * jitter, t = t }
    end
  end
  return out
end

local function mm(x, y) return { x * MM, y * MM } end

--- An ellipse arc around (cx, cy) mm, half-sizes rx, ry mm, from angle a0
--- through `sweep` degrees (negative: the other way).
local function arc(cx, cy, rx, ry, a0, sweep)
  local pts = {}
  local n = 72
  for i = 0, n do
    local a = (a0 + sweep * i / n) * pi / 180
    pts[#pts + 1] = mm(cx + rx * cos(a), cy + ry * sin(a))
  end
  return pts
end

--- A zigzag from (x, y) mm, `w` wide and `h` tall, with `n` legs; vertical
--- swaps the axes.
local function zigzag(x, y, w, h, n, vertical)
  local pts = {}
  for i = 0, n do
    local a, b = (i % 2 == 0) and 0 or w, h * i / n
    if vertical then a, b = b, a end
    pts[#pts + 1] = mm(x + a, y + b)
  end
  return pts
end

--- A tick with its corner at (vx, vy) mm: a leg down of `d` mm from the
--- upper left, a leg up of `u` mm to the upper right at `rise` degrees.
local function tick(vx, vy, d, u, rise, down_angle)
  local da = (down_angle or 50) * pi / 180
  local ra = rise * pi / 180
  return { mm(vx - d * cos(da), vy - d * sin(da)), mm(vx, vy), mm(vx + u * cos(ra), vy - u * sin(ra)) }
end

local function kind(strokes) return pen.classify(strokes).kind end

local function expect(name, strokes, want)
  local got = kind(strokes)
  ok(name, got == want, "got " .. got .. ", want " .. want)
end

local function expect_not(name, strokes, unwanted)
  local got = kind(strokes)
  ok(name, got ~= unwanted, "got " .. got)
end

-- Taps and holds -------------------------------------------------------------
for i = 1, 6 do
  local x, y = 20 + i * 7, 40 + i * 3
  local s = stroke({ mm(x, y), mm(x + 0.4, y + 0.3), mm(x + 0.2, y + 0.5) }, 0, 0.3 * MM)
  for _, p in ipairs(s) do p.t = p.t * 0.2 end
  expect("tap " .. i, { s }, "tap")
end
do
  -- One point only: a touch the panel reported once.
  expect("tap of a single point", { { { x = 100, y = 100, t = 3 } } }, "tap")
  local s = stroke({ mm(50, 50), mm(50.5, 50.5) }, 0, 0.3 * MM)
  s[#s + 1] = { x = s[#s].x, y = s[#s].y, t = 0.9 }
  expect("hold", { s }, "hold")
  expect_not("a 6 mm drag is not a tap", { stroke({ mm(50, 50), mm(56, 50) }) }, "tap")
end

-- Circles --------------------------------------------------------------------
do
  local shapes = {
    { "round, anticlockwise", arc(60, 60, 8, 8, 0, 360) },
    { "round, clockwise", arc(60, 60, 8, 8, 90, -360) },
    { "a ring round a word", arc(60, 60, 25, 6, 200, 350) },
    { "a long thin ring", arc(60, 60, 40, 5, 180, -365) },
    { "overlapping its start", arc(60, 60, 10, 7, 30, 400) },
    { "not quite closed", arc(60, 60, 9, 9, 270, 335) },
    { "small", arc(60, 60, 3, 3, 0, 360) },
  }
  for _, c in ipairs(shapes) do expect("circle: " .. c[1], { stroke(c[2]) }, "circle") end
  expect_not("half a circle is no circle", { stroke(arc(60, 60, 9, 9, 0, 180)) }, "circle")
  expect_not("three-quarters is no circle", { stroke(arc(60, 60, 9, 9, 0, 250)) }, "circle")
  expect_not("a spiral of four turns is no circle", { stroke(arc(60, 60, 9, 9, 0, 1440)) }, "circle")
  expect_not("a tiny loop (a letter o) is no circle", { stroke(arc(60, 60, 1.2, 1.2, 0, 360)) }, "circle")
end

-- Strike-throughs ------------------------------------------------------------
do
  expect("strike, level, left to right", { stroke({ mm(20, 50), mm(60, 50) }) }, "strike")
  expect("strike, right to left", { stroke({ mm(60, 50), mm(25, 51) }) }, "strike")
  expect("strike, sloping 15 degrees", { stroke({ mm(20, 50), mm(50, 50 - 30 * math.tan(15 * pi / 180)) }) },
    "strike")
  expect("strike, slightly bowed", { stroke({ mm(20, 50), mm(35, 51.5), mm(50, 50) }) }, "strike")
  expect("strike, short (12 mm)", { stroke({ mm(20, 50), mm(32, 50) }) }, "strike")
  expect_not("a line at 45 degrees is no strike", { stroke({ mm(20, 50), mm(45, 25) }) }, "strike")
  expect_not("a 6 mm dash is no strike", { stroke({ mm(20, 50), mm(26, 50) }) }, "strike")
  expect_not("a wavy line is no strike", { stroke({ mm(20, 50), mm(25, 45), mm(30, 55), mm(35, 45), mm(40, 50) }) },
    "strike")
  expect_not("two strokes are no strike", { stroke({ mm(20, 50), mm(50, 50) }), stroke({ mm(20, 55), mm(50, 55) }) },
    "strike")
end

-- Scribble-outs --------------------------------------------------------------
do
  expect("scribble, wide", { stroke(zigzag(20, 40, 25, 8, 10)) }, "scribble")
  expect("scribble, narrow and tall", { stroke(zigzag(20, 40, 10, 6, 8)) }, "scribble")
  expect("scribble, up and down", { stroke(zigzag(20, 40, 15, 7, 9, true)) }, "scribble")
  expect("scribble, loose", { stroke(zigzag(20, 40, 30, 15, 6), 0, 0.8 * MM) }, "scribble")
  expect_not("one back and forth is no scribble", { stroke(zigzag(20, 40, 25, 8, 2)) }, "scribble")
  expect_not("a W is no scribble", { stroke(zigzag(20, 40, 8, 20, 4, true)) }, "scribble")
end

-- Ticks ----------------------------------------------------------------------
do
  expect("tick, classic", { stroke(tick(50, 50, 4, 10, 55)) }, "tick")
  expect("tick, small (in a check box)", { stroke(tick(50, 50, 1.5, 4, 60)) }, "tick")
  expect("tick, large", { stroke(tick(50, 50, 8, 20, 50)) }, "tick")
  expect("tick, flat", { stroke(tick(50, 50, 3, 12, 30)) }, "tick")
  expect("tick, steep", { stroke(tick(50, 50, 3, 9, 75, 80)) }, "tick")
  expect("tick, shaky", { stroke(tick(50, 50, 4, 11, 55), 0, 0.5 * MM) }, "tick")
  local t = tick(50, 50, 4, 10, 55)
  expect("tick in two strokes", { stroke({ t[1], t[2] }), stroke({ { t[2][1] + 0.8 * MM, t[2][2] }, t[3] }, 0.3) },
    "tick")
  expect_not("a V with equal legs is no tick", { stroke(tick(50, 50, 8, 8, 60, 60)) }, "tick")
  expect_not("a slash is no tick", { stroke({ mm(50, 50), mm(58, 38) }) }, "tick")
  expect_not("an upside-down tick is no tick", { stroke({ mm(46, 54), mm(50, 46), mm(58, 58) }) }, "tick")
  local far = tick(50, 50, 4, 10, 55)
  expect_not("two strokes far apart are no tick",
    { stroke({ far[1], far[2] }), stroke({ { far[2][1] + 10 * MM, far[2][2] }, far[3] }, 0.3) }, "tick")
end

-- Writing --------------------------------------------------------------------
do
  -- Cursive "mmm": arches along a line.
  local m = {}
  for i = 0, 36 do
    local x = 20 + i * 0.7
    m[#m + 1] = mm(x, 50 - 4 * math.abs(sin(i * pi / 6)))
  end
  expect("cursive arches are writing", { stroke(m) }, "writing")
  -- Cursive "ell": three loops in a row.
  local loops = {}
  for i = 0, 108 do
    local a = i * pi / 18
    loops[#loops + 1] = mm(20 + i * 0.3 + 2 * cos(a + pi / 2), 50 - 2 - 2 * sin(a + pi / 2))
  end
  expect("a row of loops is writing", { stroke(loops) }, "writing")
  -- "Hi": several strokes.
  expect("a word in several strokes is writing", {
    stroke({ mm(20, 40), mm(20, 50) }), stroke({ mm(26, 40), mm(26, 50) }, 0.2),
    stroke({ mm(20, 45), mm(26, 45) }, 0.4), stroke({ mm(30, 44), mm(30, 50) }, 0.6),
    stroke({ mm(30, 41), mm(30.3, 41.2) }, 0.8) }, "writing")
  expect("a digit 7 is writing", { stroke({ mm(20, 40), mm(28, 40), mm(23, 52) }) }, "writing")
end

-- Sweeps: many random shapes of each gesture -----------------------------------
do
  local function between(a, b) return a + (b - a) * rand() end
  local misses = {}
  local function sweep(name, want, make)
    local bad = 0
    for _ = 1, 40 do
      local strokes, desc = make()
      local got = kind(strokes)
      if got ~= want then
        bad = bad + 1
        misses[#misses + 1] = got .. " for " .. desc
      end
    end
    ok("sweep: 40 random " .. name, bad == 0, bad .. " missed (" .. table.concat(misses, ", ") .. ")")
    misses = {}
  end
  sweep("circles", "circle", function()
    local r = between(4, 25)
    local ry = between(math.max(2.5, r * 0.2), r)
    local sweep_deg = between(335, 420) * (rand() < 0.5 and -1 or 1)
    local a0, jit = between(0, 360), between(0.1, 0.6)
    return { stroke(arc(80, 80, r, ry, a0, sweep_deg), 0, jit * MM) },
      string.format("r %.1f ry %.1f from %.0f sweep %.0f jitter %.2f", r, ry, a0, sweep_deg, jit)
  end)
  sweep("strikes", "strike", function()
    local len, slope = between(12, 60), between(-20, 20) * pi / 180
    local x, y = 20, 80
    local dir = rand() < 0.5 and 1 or -1
    local bow, jit = between(-0.6, 0.6), between(0.1, 0.5)
    return { stroke({ mm(x, y), mm(x + dir * len / 2, y + len / 2 * math.tan(slope) + bow),
      mm(x + dir * len, y + len * math.tan(slope)) }, 0, jit * MM) },
      string.format("len %.1f slope %.1f bow %.2f jitter %.2f", len, slope * 180 / pi, bow, jit)
  end)
  sweep("scribbles", "scribble", function()
    local w, h, n, v, jit = between(8, 40), between(3, 12), 6 + math.floor(between(0, 8)), rand() < 0.3,
      between(0.1, 0.5)
    return { stroke(zigzag(20, 40, w, h, n, v), 0, jit * MM) },
      string.format("w %.1f h %.1f legs %d vertical %s jitter %.2f", w, h, n, tostring(v), jit)
  end)
  sweep("ticks", "tick", function()
    local d, k, rise, down, jit = between(1.5, 7), between(1.6, 3), between(35, 70), between(35, 75), between(0.1, 0.4)
    return { stroke(tick(50, 50, d, d * k, rise, down), 0, jit * MM) },
      string.format("leg %.1f x%.1f rise %.0f down %.0f jitter %.2f", d, k, rise, down, jit)
  end)
  sweep("cursive words", "writing", function()
    local pts, x = {}, 20
    local h = between(3, 7)
    for i = 0, 40 + math.floor(between(0, 30)) do
      x = x + between(0.3, 0.9)
      pts[#pts + 1] = mm(x, 50 - h * math.abs(sin(i * pi / between(4, 8))) + between(-0.3, 0.3))
    end
    return { stroke(pts) }, string.format("height %.1f", h)
  end)
end

-- Odd input never raises -------------------------------------------------------
do
  local odd = { nil, {}, { {} }, { { { x = 0 / 0, y = 1, t = 0 } } }, { { { x = "a", y = 2 } } }, { 5 },
    { { { x = 1, y = 2 }, "junk", { x = 3, y = 4 } } } }
  local fine = true
  for i = 1, 7 do
    local s = odd[i]
    local okc, g = pcall(pen.classify, s)
    local oka = okc and pcall(pen.action, g, { { tap = "press", x = 0, y = 0, w = 10, h = 10 } })
    local okw = pcall(pen.wait, s, nil)
    local okj = pcall(pen.joins, s, 1, 2)
    local oke = pcall(pen.erase, s, 1, 2)
    local okb = pcall(pen.bounds, s)
    if not (okc and oka and okw and okj and oke and okb) then
      fine = false
      print("odd input " .. i .. " raised: " .. tostring(g))
    end
  end
  ok("odd input never raises", fine)
  ok("no ink is kind none", kind({ {} }) == "none")
  ok("an action needs a gesture", pen.action(nil, {}) == nil and pen.action({ kind = "tap", x = 1, y = 1 }, nil) == nil)
end

-- Actions on hand-made items ---------------------------------------------------
local hit
local function rect(x, y, w, h, tap, extra)
  local item = { id = extra and extra.id or (tap .. "@" .. x .. "," .. y), x = x * MM, y = y * MM, w = w * MM,
    h = h * MM, tap = tap, ops = {} }
  for k, v in pairs(extra or {}) do item[k] = v end
  return item
end

local tap_at = function(x, y) return { stroke({ mm(x, y), mm(x + 0.2, y + 0.2) }, 0, 0) } end

do
  local button = rect(10, 10, 30, 10, "press", { id = 7 })
  local small = rect(10, 30, 60, 8, "choose", { target = 20, value = "s" })
  local medium = rect(10, 40, 60, 8, "choose", { target = 20, value = "m" })
  local box = rect(10, 60, 60, 6, "toggle", { target = 30, name = "parking" })
  local field = rect(10, 80, 100, 12, "write", { id = 40 })
  local tab = rect(10, 100, 20, 8, "page", { key = "tabs", page = 2 })
  local follow = rect(40, 100, 50, 8, "follow", { text = "And in winter?" })
  local items = { button, small, medium, box, field, tab, follow }

  local nodes = {
    [20] = { type = "Select", props = {}, value = "m" },
  }
  local inked = {}
  local ctx = {
    node = function(id) return nodes[id] end,
    has_ink = function(id) return inked[id] == true end,
  }
  local function act(strokes) return (pen.decide(strokes, items, ctx)) end

  local a = act(tap_at(20, 15))
  ok("tap on a button presses it", a and a.kind == "press" and a.id == 7)
  a = act({ stroke(arc(25, 15, 20, 9, 180, 355)) })
  ok("a circle round a button presses it", a and a.kind == "press" and a.id == 7)
  ok("a tick on a button does nothing", act({ stroke(tick(25, 17, 2, 5, 55)) }) == nil)
  ok("a tap beside everything does nothing", act(tap_at(150, 15)) == nil)

  a = act(tap_at(20, 34))
  ok("tap on an option chooses it", a and a.kind == "choose" and a.target == 20 and a.value == "s")
  a = act({ stroke(arc(25, 34, 12, 5, 0, 360)) })
  ok("a circle round an option chooses it", a and a.kind == "choose" and a.value == "s")
  a = act({ stroke(tick(15, 36, 2, 5, 55)) })
  ok("a tick on an option chooses it", a and a.kind == "choose" and a.value == "s")

  -- Marks on paper forms: a cross, a filled-in bubble.
  a = act({ stroke({ mm(13, 32), mm(17, 36) }), stroke({ mm(17, 32), mm(13, 36) }) })
  ok("a cross on an option chooses it", a and a.kind == "choose" and a.value == "s")
  a = act({ stroke(zigzag(13, 32, 4, 4, 6)) })
  ok("filling in an option chooses it", a and a.kind == "choose" and a.value == "s")
  a = act({ stroke({ mm(13, 61), mm(17, 65) }), stroke({ mm(17, 61), mm(13, 65) }) })
  ok("a cross on a check box ticks it", a and a.kind == "toggle" and a.name == "parking" and a.set == true)
  a = act({ stroke(zigzag(13, 61, 4, 4, 6)) })
  ok("filling in a check box ticks it", a and a.kind == "toggle" and a.set == true)

  a = act({ stroke({ mm(12, 44), mm(50, 44.5) }) })
  ok("a strike through the chosen option unchooses it", a and a.kind == "unchoose" and a.target == 20)
  ok("a strike through another option does nothing", act({ stroke({ mm(12, 34), mm(50, 34.5) }) }) == nil)
  nodes[20].props.rules = js.object()
  js.set(nodes[20].props.rules, "required", true)
  ok("a required choice cannot be struck out", act({ stroke({ mm(12, 44), mm(50, 44.5) }) }) == nil)
  nodes[20] = { type = "RadioGroup", props = {}, value = "m" }
  a = act({ stroke({ mm(12, 44), mm(50, 44.5) }) })
  ok("a chosen radio option can be struck out", a and a.kind == "unchoose")
  nodes[20] = { type = "RadioGroup", props = { defaultValue = "m" } }
  ok("a radio group with a default keeps it", act({ stroke({ mm(12, 44), mm(50, 44.5) }) }) == nil)
  nodes[20] = { type = "Card", props = {}, value = "m" }
  ok("only CLEARABLE groups unchoose", act({ stroke({ mm(12, 44), mm(50, 44.5) }) }) == nil)
  ok("without ctx a strike does nothing", pen.action(pen.classify({ stroke({ mm(12, 44), mm(50, 44.5) }) }), items)
    == nil)

  a = act({ stroke(tick(13, 65, 1.5, 4, 60)) })
  ok("a tick in a check box ticks it", a and a.kind == "toggle" and a.target == 30 and a.name == "parking"
    and a.set == true)
  a = act(tap_at(30, 63))
  ok("a tap on a check box flips it", a and a.kind == "toggle" and a.name == "parking" and a.set == nil)

  a = act({ stroke({ mm(15, 86), mm(18, 82), mm(20, 88), mm(24, 83), mm(28, 89), mm(33, 84) }) })
  ok("writing in a field is ink for it", a and a.kind == "ink" and a.id == 40)
  a = act({ stroke({ mm(15, 94), mm(18, 91), mm(20, 95), mm(24, 92) }) })
  ok("writing just below a field still lands in it", a and a.kind == "ink" and a.id == 40)
  ok("writing far from fields does nothing", act({ stroke({ mm(15, 130), mm(18, 126), mm(22, 132), mm(26, 127) }) })
    == nil)
  a = act({ stroke(arc(30, 86, 2.5, 3, 0, 360)) })
  ok("a written o in a field is ink, not a circle", a and a.kind == "ink")
  a = act({ stroke({ mm(15, 86), mm(40, 86) }) })
  ok("a dash in a field is ink, not a strike", a and a.kind == "ink")
  ok("a lone dot in an empty field fades", act(tap_at(30, 86)) == nil)
  ok("scribbling an empty field does nothing", act({ stroke(zigzag(20, 82, 25, 8, 10)) }) == nil)
  inked[40] = true
  a = act(tap_at(30, 86))
  ok("a dot in a written field is ink", a and a.kind == "ink" and a.id == 40)
  a = act({ stroke(zigzag(20, 82, 25, 8, 10)) })
  ok("scribbling over a field's ink clears it", a and a.kind == "clear" and a.id == 40)

  a = act(tap_at(15, 104))
  ok("tap on a tab turns the page", a and a.kind == "page" and a.key == "tabs" and a.page == 2)
  a = act(tap_at(60, 104))
  ok("tap on a follow-up sends its text", a and a.kind == "follow" and a.text == "And in winter?")

  -- A mark near the edge of a row goes to that row, not to the next one
  -- (whose reach covers the edge too).
  local upper = rect(10, 200, 60, 5, "toggle", { target = 31, name = "upper" })
  local lower = rect(10, 206, 60, 5, "toggle", { target = 31, name = "lower" })
  hit = pen.action(pen.classify({ stroke(tick(14, 204.5, 2, 5, 60)) }), { upper, lower })
  ok("a tick at a row's lower edge ticks that row", hit and hit.name == "upper", hit and hit.name)
  hit = pen.action(pen.classify({ stroke(tick(14, 212.5, 2, 5, 60)) }), { upper, lower })
  ok("a tick just below the last row still reaches it", hit and hit.name == "lower", hit and hit.name)

  -- Later items lie on top.
  local under = rect(0, 0, 200, 200, "press", { id = 1 })
  local over = rect(10, 10, 10, 10, "press", { id = 2 })
  hit = pen.action(pen.classify(tap_at(15, 15)), { under, over })
  ok("the item drawn last wins", hit and hit.id == 2)
end

-- Dots: a tap just after writing, near it, is the writing's dot ------------------
do
  local DOT = pen.THRESHOLDS.dot
  local follow = rect(40, 100, 50, 8, "follow", { text = "And in winter?" })
  local button = rect(10, 120, 30, 10, "press", { id = 7 })
  local field = rect(10, 140, 100, 12, "write", { id = 40 })
  local items = { follow, button, field }
  local function tap_t(x, y, t) return { stroke({ mm(x, y), mm(x + 0.2, y + 0.2) }, t, 0) } end
  -- A word written just above the follow-up, ending at t = 10.
  local word = pen.classify({ stroke({ mm(42, 92), mm(45, 97), mm(48, 93), mm(52, 98), mm(56, 94) }, 9.4) })
  local recent = pen.recent(word)
  ok("recent keeps the writing's box and end time", recent and recent.t == word.t1 and recent.box.w > 0)
  local t1 = recent.t
  local ctx = { recent = recent }
  local function act(strokes) return (pen.decide(strokes, items, ctx)) end

  ok("an i-dot on a follow-up right after writing is ink, not a follow-up", act(tap_t(50, 101, t1 + 0.3)) == nil)
  ok("pen.is_dot says so", pen.is_dot(pen.classify(tap_t(50, 101, t1 + 0.3)), recent))
  local a = act(tap_t(60, 104, t1 + 2))
  ok("after the pause a tap on the follow-up sends it", a and a.kind == "follow")
  a = act(tap_t(20, 125, t1 + 0.3))
  ok("a tap far from the fresh ink still presses", a and a.kind == "press" and a.id == 7)
  local near_button = pen.classify({ stroke({ mm(12, 112), mm(15, 117), mm(18, 113), mm(22, 117) }, 20) })
  ctx.recent = pen.recent(near_button)
  ok("a full stop on a button right after writing does not press", act(tap_t(23, 121, ctx.recent.t + 0.5)) == nil)
  ok("one just past the dot time presses", (act(tap_t(23, 121, ctx.recent.t + DOT.time + 0.1)) or {}).kind == "press")
  ok("a dot before the writing ended is no dot", not pen.is_dot(pen.classify(tap_t(23, 121, ctx.recent.t - 1)), ctx.recent))
  local in_field = pen.classify({ stroke({ mm(15, 146), mm(18, 142), mm(20, 148), mm(24, 143) }, 30) })
  ctx.recent = pen.recent(in_field)
  a = act(tap_t(18, 139, ctx.recent.t + 0.4))
  ok("an i-dot just above a field's fresh writing is that field's ink", a and a.kind == "ink" and a.id == 40)
  ctx.recent = recent
  local sel = pen.action({ kind = "tap", x = 50 * MM, y = 101 * MM, box = { x = 50 * MM, y = 101 * MM, w = 0, h = 0 } },
    items, ctx)
  ok("a tap without a time (the side button) is never a dot", sel and sel.kind == "follow")
  ok("only taps and holds are dots", not pen.is_dot({ kind = "writing", x = 0, y = 0, t0 = 1 },
    { box = { x = 0, y = 0, w = 1, h = 1 }, t = 1 }))
  ok("recent needs a time", pen.recent({ kind = "writing", box = { x = 0, y = 0, w = 1, h = 1 } }) == nil)
end

-- Sliders: a tap along the track ------------------------------------------------
do
  local env = {
    x = 0, y = 0, width = 1000,
    text_width = function(s, role) return #s * T.type[role].size * 0.5 end,
    line_height = function(role) return math.floor(T.type[role].size * 1.3) end,
  }
  local s = openui.session{ library = CHAT }
  s:push('root = Slider("guests", "discrete", 1, 6, 1, [3])\n')
  s:finish()
  local item
  for _, it in ipairs(layout.build(s:root(), env).items) do
    if it.tap == "slide" then item = it end
  end
  ok("the test slider is laid out", item ~= nil)
  if item then
    local function at(x)
      local a = pen.action({ kind = "tap", x = x, y = item.y + item.h / 2 }, { item })
      return a and a.value
    end
    local x0, x1 = item.x + 18, item.x + item.w - 18
    ok("tap at the track's start gives min", at(x0) == 1, tostring(at(x0)))
    ok("tap at the track's end gives max", at(x1) == 6, tostring(at(x1)))
    ok("tap in the middle snaps to a step", at(x0 + (x1 - x0) * 0.5) == 4 or at(x0 + (x1 - x0) * 0.5) == 3)
    ok("tap at 41% gives 3", at(x0 + (x1 - x0) * 0.41) == 3, tostring(at(x0 + (x1 - x0) * 0.41)))
    ok("tap left of the track gives min", at(item.x) == 1)
    local a = pen.action({ kind = "tap", x = x0, y = item.y + 2 }, { item })
    ok("a slide action names the slider", a and a.kind == "slide" and a.id == item.id)
    local bad = { tap = "slide", id = 9, x = 0, y = 0, w = 100, h = 50, min = 5, max = 5, step = 1 }
    ok("a slider without a range does nothing", pen.action({ kind = "tap", x = 50, y = 25 }, { bad }) == nil)
  end
end

-- Waiting, grouping and erasing ------------------------------------------------
do
  local field = rect(10, 80, 100, 12, "write", { id = 40 })
  local button = rect(10, 10, 30, 10, "press", { id = 7 })
  local items = { button, field }
  local TH = pen.THRESHOLDS
  ok("a tap on a button acts at once", pen.wait(tap_at(20, 15), items) == TH.wait.tap)
  ok("a mark waits for a second stroke", pen.wait({ stroke(tick(60, 40, 3, 8, 55)) }, items) == TH.wait.mark)
  ok("writing in a field waits for the next word",
    pen.wait({ stroke({ mm(15, 86), mm(18, 82), mm(20, 88) }) }, items) == TH.wait.write)
  ok("a tap in a field waits too (the dot of an i)", pen.wait(tap_at(30, 86), items) == TH.wait.write)

  local word = { stroke({ mm(15, 86), mm(18, 82), mm(20, 88) }) }
  ok("a stroke beside the group joins it", pen.joins(word, 25 * MM, 85 * MM))
  ok("a stroke far away starts a new group", not pen.joins(word, 80 * MM, 30 * MM))
  ok("no group joins nothing", not pen.joins({}, 1, 1))

  local a = stroke({ mm(10, 10), mm(30, 10) })
  local b = stroke({ mm(10, 30), mm(30, 30) })
  local c = stroke({ mm(50, 50), mm(50.1, 50.1) })
  local kept, taken = pen.erase({ a, b, c }, 20 * MM, 11 * MM)
  ok("the eraser takes the stroke it touches", taken == 1 and #kept == 2 and kept[1] == b and kept[2] == c)
  kept, taken = pen.erase({ a, b, c }, 20 * MM, 20 * MM)
  ok("the eraser between strokes takes none", taken == 0 and #kept == 3)
  kept, taken = pen.erase({ a, b, c }, 50 * MM, 50 * MM)
  ok("the eraser takes a dot", taken == 1 and #kept == 2)

  local x, y, w, h = pen.bounds({ a, b })
  ok("bounds cover the ink", x and w and math.abs(x - 10 * MM) < MM and math.abs(y + h - 30 * MM) < MM)
end

-- Removing: a strike on a static item, and scribbling out free ink ------------
do
  local function static(x, y, w, h, id, ops) return rect(x, y, w, h, nil, { id = id, ops = ops or {} }) end
  local LINE = 6 -- mm: a text line as the host draws it
  local text_op = { op = "text", text = "Hello there", x = 15 * MM, y = 15 * MM, role = "prose" }
  local root = static(0, 0, 200, 250, 1)
  local card = static(10, 10, 180, 100, 2)
  local text = static(15, 15, 170, 12, 3, { text_op })
  local chart = static(15, 40, 120, 50, 4)
  local button = rect(140, 40, 40, 10, "press", { id = 5 })
  local option = rect(140, 60, 40, 8, "choose", { target = 20, value = "m" })
  local field = rect(140, 75, 45, 12, "write", { id = 40 })
  local items = { root, card, text, chart, button, option, field }
  local nodes = { [20] = { type = "RadioGroup", props = {}, value = "m" } }
  local ctx = {
    node = function(id) return nodes[id] end,
    has_ink = function() return false end,
    line_height = function() return LINE * MM end,
  }
  local function act(strokes) return (pen.decide(strokes, items, ctx)) end
  local function line(x0, x1, y) return { stroke({ mm(x0, y), mm(x1, y) }) } end
  local function removes(name, strokes, id)
    local a, g = pen.decide(strokes, items, ctx)
    ok(name, a and a.kind == "remove" and a.id == id, (a and (a.kind .. " " .. tostring(a.id)) or "nil") .. ", " .. g.kind)
  end
  local function keeps(name, strokes)
    local a, g = pen.decide(strokes, items, ctx)
    ok(name, a == nil, (a and (a.kind .. " " .. tostring(a.id)) or "nil") .. ", " .. g.kind)
  end

  ok("strike is in the ACTIONS table with static = remove", pen.ACTIONS.strike.static ~= nil)
  removes("a strike through a text line removes the text", line(20, 60, 18), 3)
  removes("a short strike through a text line removes it too", line(100, 112, 18), 3)
  removes("a strike from right to left removes it", line(80, 30, 17.5), 3)
  keeps("an underline (low in the line) removes nothing", line(20, 60, 20.6))
  keeps("an overline (high in the line) removes nothing", line(20, 60, 15.6))
  keeps("a short strike in a text's blank part does nothing", line(20, 60, 24))
  removes("a long strike in a text's blank part removes it", line(20, 125, 24), 3)
  removes("a strike across most of a chart removes it", line(20, 100, 65), 4)
  keeps("a short strike on a chart does nothing", line(20, 45, 65))
  keeps("a strike on a button removes nothing", line(142, 178, 45))
  keeps("a strike in a gap within reach of a button removes nothing", line(133, 144, 51.5))
  removes("a strike across a whole card, in a gap, removes the card", line(12, 186, 98), 2)
  keeps("an underline-sized line in a card's gap does nothing", line(20, 100, 98))
  keeps("the page root is never removed", line(5, 195, 150))
  keeps("a strike outside every item does nothing", line(5, 195, 300))
  nodes[20].value = "s"
  keeps("a strike through an option not chosen removes nothing", line(142, 178, 64.5))
  nodes[20].value = "m"
  local a = act(line(142, 178, 63.5))
  ok("a strike through the chosen option still unchooses it", a and a.kind == "unchoose" and a.target == 20)
  a = act(line(142, 175, 81))
  ok("a strike in a field is still ink", a and a.kind == "ink" and a.id == 40)
  keeps("a tap on a text does nothing", tap_at(30, 18))
  keeps("a circle round a text does nothing", { stroke(arc(40, 18, 20, 5, 0, 360)) })
  keeps("a tick on a chart does nothing", { stroke(tick(50, 70, 3, 8, 55)) })
  keeps("a wavy line through a text is no strike", { stroke({ mm(20, 18), mm(25, 16), mm(30, 20), mm(35, 16),
    mm(40, 20) }) })

  -- Without ctx.line_height the line is the token size x REMOVE.line.
  local lh = T.type.prose.size * pen.REMOVE.line
  local mid = text_op.y + lh / 2
  a = pen.action({ kind = "strike", x = 50 * MM, y = mid, box = { x = 20 * MM, y = mid, w = 40 * MM, h = 1 } }, items)
  ok("the default line height comes from the tokens", a and a.kind == "remove" and a.id == 3)
  a = pen.action({ kind = "strike", x = 50 * MM, y = text_op.y + lh * 0.95, box = { x = 20 * MM, y = 0, w = 40 * MM,
    h = 1 } }, items)
  ok("an underline at the default line height does nothing", a == nil)

  local odd = { root, "x", 5, { tap = nil }, { x = "a", y = 1, w = 2, h = 3 }, static(10, 10, 100, 50, 9) }
  local fine = pcall(function()
    pen.action({ kind = "strike", x = 50 * MM, y = 30 * MM, box = { x = 10 * MM, w = 90 * MM } }, odd)
    pen.action({ kind = "strike", x = 50 * MM, y = 30 * MM }, odd)
    pen.action({ kind = "strike", x = 50 * MM, y = 30 * MM, box = "?" }, { root, static(10, 10, 100, 50, 9,
      { "?", { op = "text", x = "a" }, { op = "text", x = 1, y = 2, role = 7 } }) })
  end)
  ok("odd items never make a strike raise", fine)
  a = pen.action({ kind = "strike", x = 50 * MM, y = 30 * MM, box = { x = 10 * MM, w = 90 * MM } }, odd)
  ok("odd items around a static one still let it go", a and a.kind == "remove" and a.id == 9)

  -- Scribbling out free ink.
  local w1 = stroke({ mm(20, 20), mm(25, 24), mm(30, 20), mm(35, 24) })
  local w2 = stroke({ mm(22, 22), mm(28, 22) })
  local far = stroke({ mm(100, 100), mm(120, 104) })
  local long = stroke({ mm(20, 22), mm(120, 22) })
  local box = { x = 18 * MM, y = 18 * MM, w = 20 * MM, h = 8 * MM }
  local kept, taken = pen.scrub({ w1, w2, far, long }, box)
  ok("a scribble takes the strokes under it", taken == 2 and #kept == 2 and kept[1] == far and kept[2] == long,
    taken .. " taken")
  kept, taken = pen.scrub({ w1 }, { x = 10 * MM, y = 10 * MM, w = 10 * MM, h = 9 * MM })
  ok("a scribble that touches a stroke's end leaves it", taken == 0 and #kept == 1)
  kept, taken = pen.scrub({ w1, far }, "box")
  ok("a scribble without a box takes nothing", taken == 0 and #kept == 2)
  kept, taken = pen.scrub("strokes", box)
  ok("no strokes, nothing taken", taken == 0 and #kept == 0)
  kept, taken = pen.scrub({ {}, { { x = "a" } }, w1 }, box)
  ok("empty and odd strokes are kept, not taken", taken == 1 and #kept == 2)
  local g = pen.classify({ stroke(zigzag(19, 19, 18, 6, 10)) })
  kept, taken = pen.scrub({ w1, w2, far }, g.box)
  ok("a real scribble over a word takes it", g.kind == "scribble" and taken == 2 and #kept == 1, g.kind)
end

-- Removing on a laid-out page ---------------------------------------------------
do
  local s = openui.session{ library = CHAT }
  s:update(harness.read(harness.ROOT .. "/tests/fixtures/pages/cafe/1-try.oui"), false)
  local env = {
    x = 48, y = 120, width = 1168,
    text_width = function(t, role) return #t * T.type[role].size * 0.5 end,
    line_height = function(role) return math.floor(T.type[role].size * 1.3) end,
  }
  local items = layout.build(s:root(), env).items
  local ctx = { node = function(id) return s:node(id) end, line_height = env.line_height }
  local function of(type_name)
    for _, it in ipairs(items) do
      local n = s:node(it.id)
      if n and n.type == type_name then return it end
    end
  end
  local function first_text(item)
    for _, op in ipairs(item.ops) do
      if op.op == "text" then return op end
    end
  end
  local function strike_through(op, len_mm)
    local y = op.y + env.line_height(op.role) * 0.5
    return { stroke({ { op.x + 10, y }, { op.x + 10 + len_mm * MM, y } }) }
  end
  local head, callout, control, area = of("CardHeader"), of("Callout"), of("FormControl"), of("TextArea")
  ok("the test page has a header, a callout, a field", head and callout and control and area)
  if head and callout and control and area then
    local a = pen.decide(strike_through(first_text(head), 30), items, ctx)
    ok("e2e: a strike through the title removes the CardHeader", a and a.kind == "remove" and a.id == head.id)
    a = pen.decide(strike_through(first_text(callout), 40), items, ctx)
    ok("e2e: a strike through the callout's text removes it", a and a.kind == "remove" and a.id == callout.id)
    -- A label right above its field is within the field's reach: writing there is the field's.
    a = pen.decide(strike_through(first_text(control), 25), items, ctx)
    ok("e2e: a strike through a label just above a field is ink for the field", a and a.kind == "ink"
      and a.id == area.id, a and a.kind)
    local y = area.y + area.h / 2
    a = pen.decide({ stroke({ { area.x + 40, y }, { area.x + 40 + 30 * MM, y } }) }, items, ctx)
    ok("e2e: a strike in the TextArea is ink", a and a.kind == "ink" and a.id == area.id)
    local button = of("Button")
    y = button.y + button.h / 2
    a = pen.decide({ stroke({ { button.x + 5, y }, { button.x + button.w - 5, y } }) }, items, ctx)
    ok("e2e: a strike through the button removes nothing", a == nil)
  end
end

-- End to end: pen gestures on a laid-out form change the session ----------------
do
  local program = table.concat({
    'root = Form("trip", Buttons([Button("Send", Action([@ToAssistant("go")]), "primary")]), [name, size, room, extras])',
    'name = FormControl("Name", Input("name", "Your name"))',
    'size = FormControl("Size", Select("size", [SelectItem("s", "Small"), SelectItem("m", "Medium")]))',
    'room = FormControl("Room", RadioGroup("room", [RadioItem("Single", "one bed", "a"), '
      .. 'RadioItem("Double", "sea view", "b")], "b", {required: true}))',
    'extras = FormControl("Extras", CheckBoxGroup("extras", [CheckBoxItem("Breakfast", "", "breakfast"), '
      .. 'CheckBoxItem("Parking", "", "parking")]))',
  }, "\n") .. "\n"
  local sent
  local s = openui.session{ library = CHAT, on_action = function(ev) sent = ev end }
  s:push(program)
  s:finish()
  local env = {
    x = 40, y = 40, width = 1100,
    text_width = function(t, role) return #t * T.type[role].size * 0.5 end,
    line_height = function(role) return math.floor(T.type[role].size * 1.3) end,
  }
  local items
  local function relayout() items = layout.build(s:root(), env).items end
  relayout()
  local function find(tap, pred)
    for _, it in ipairs(items) do
      if it.tap == tap and (not pred or pred(it)) then return it end
    end
    return nil
  end
  local ctx = { node = function(id) return s:node(id) end, has_ink = function() return false end }
  local function apply(a)
    if not a then return end
    if a.kind == "choose" then s:write(a.target, a.value)
    elseif a.kind == "unchoose" then s:write(a.target, js.null)
    elseif a.kind == "press" then s:press(a.id)
    elseif a.kind == "toggle" then
      local old = s:node(a.target).value
      local v = js.object()
      if js.is_object(old) then
        for _, k in ipairs(old.keys) do js.set(v, k, js.get(old, k)) end
      end
      if a.set then js.set(v, a.name, true) else js.set(v, a.name, not (js.get(v, a.name) == true)) end
      s:write(a.target, v)
    end
    relayout()
  end
  local function px(it, fx, fy) return it.x + it.w * fx, it.y + it.h * fy end

  local medium = find("choose", function(it) return it.value == "m" end)
  local mx, my = px(medium, 0.5, 0.5)
  local circle = {}
  for i = 0, 60 do
    local a = i * 2 * pi / 60 * 1.02
    circle[#circle + 1] = { mx + (medium.w * 0.55) * cos(a), my + (medium.h * 0.7) * sin(a) }
  end
  local a = pen.decide({ stroke(circle) }, items, ctx)
  ok("e2e: circling Medium chooses it", a and a.kind == "choose" and a.value == "m")
  apply(a)
  local select = s:node(medium.target)
  ok("e2e: the Select now holds m", select and select.value == "m", tostring(select and select.value))

  medium = find("choose", function(it) return it.value == "m" end)
  local sy = medium.y + medium.h / 2
  a = pen.decide({ stroke({ { medium.x + 4, sy }, { medium.x + medium.w - 4, sy + 3 } }) }, items, ctx)
  ok("e2e: striking out Medium unchooses it", a and a.kind == "unchoose")
  apply(a)
  ok("e2e: the Select holds no choice", js.is_null(s:node(medium.target).value))

  local double = find("choose", function(it) return it.value == "b" end)
  local dy = double.y + math.min(double.h / 2, 30)
  a = pen.decide({ stroke({ { double.x + 4, dy }, { double.x + 400, dy } }) }, items, ctx)
  ok("e2e: a required RadioGroup keeps its choice", a == nil)

  local parking = find("toggle", function(it) return it.name == "parking" end)
  local bx, by = parking.x + 20, parking.y + parking.h * 0.7
  local g
  a, g = pen.decide({ stroke({ { bx - 20, by - 25 }, { bx, by }, { bx + 45, by - 70 } }) }, items, ctx)
  ok("e2e: a tick in Parking ticks it", a and a.kind == "toggle" and a.set == true, g.kind)
  apply(a)
  local extras = s:node(parking.target).value
  ok("e2e: Parking is ticked", js.is_object(extras) and js.get(extras, "parking") == true)
  parking = find("toggle", function(it) return it.name == "parking" end)
  a = pen.decide({ stroke({ { parking.x + 20, parking.y + 10 }, { parking.x + 21, parking.y + 11 } }, 0, 0) }, items,
    ctx)
  apply(a)
  ok("e2e: a tap on Parking flips it back", js.get(s:node(parking.target).value, "parking") == false)

  local name = find("write")
  local nx, ny = name.x + 30, name.y + name.h * 0.6
  a = pen.decide({ stroke({ { nx, ny }, { nx + 30, ny - 40 }, { nx + 60, ny }, { nx + 90, ny - 40 } }) }, items, ctx)
  ok("e2e: writing on Name is ink for the Input", a and a.kind == "ink" and a.id == name.id)

  local send = find("press")
  local cx, cy = px(send, 0.5, 0.5)
  a = pen.decide({ stroke({ { cx, cy }, { cx + 1, cy + 1 } }, 0, 0) }, items, ctx)
  apply(a)
  ok("e2e: a tap on Send sends the form", sent and sent.humanFriendlyMessage ~= nil)
end

-- Circling a follow-up: a lens drawn round a FollowUpItem row of a real layout
do
  local env = {
    x = 0, y = 0, width = 600,
    text_width = function(s, role) return #s * T.type[role].size * 0.5 end,
    line_height = function(role) return math.floor(T.type[role].size * 1.3) end,
  }
  local s = openui.session{ library = CHAT }
  s:push('root = Card([t, f])\nt = TextContent("Some answer text.")\nf = FollowUpBlock([a, b])\n'
    .. 'a = FollowUpItem("Gift ideas under 20?")\nb = FollowUpItem("A simple Christmas menu?")\n')
  s:finish()
  local items = layout.build(s:root(), env).items
  local second
  for _, it in ipairs(items) do
    if it.tap == "follow" and it.text == "A simple Christmas menu?" then second = it end
  end
  ok("the follow-up rows are laid out", second ~= nil)
  if second then
    -- A lens about 540 x 90 px, pointed at both ends, a little more than one turn.
    local cx, cy, pts = second.x + 300, second.y + second.h / 2, {}
    for k = 0, 40 do
      local th = 2 * pi * 1.05 * k / 40
      local sy = sin(th)
      pts[#pts + 1] = { cx + 270 * cos(th), cy + 45 * sy * math.abs(sy) ^ 0.3 }
    end
    local a, g = pen.decide({ stroke(pts) }, items)
    ok("a lens round a follow-up is a circle", g and g.kind == "circle", g and g.kind)
    ok("circling a follow-up sends its text", a and a.kind == "follow" and a.text == "A simple Christmas menu?",
      a and a.kind)
  end
end

-- Underline to ask (pen.underline) --------------------------------------------

do
  -- Two words of handwriting, 20 to 60 mm across, letters 5 mm tall, their bottom at y = 30 mm.
  local function word(x0, w, top, t0)
    local pts = {}
    for i = 0, 8 do pts[#pts + 1] = mm(x0 + w * i / 8, (i % 2 == 0) and (top + 5) or top) end
    return stroke(pts, t0)
  end
  local writing = { word(20, 18, 25, 0), word(42, 18, 25, 1) }
  local bx, by, bw, bh = pen.bounds(writing)
  local box = { x = bx, y = by, w = bw, h = bh }
  local function line(x0, y0, x1, y1) return stroke({ mm(x0, y0), mm(x1, y1) }, 3) end
  local U = pen.THRESHOLDS.underline
  ok("underline: thresholds are named", type(U) == "table" and U.below > 0 and U.above > 0 and U.cover > 0
    and U.slope > 0 and U.rise > 0)
  ok("underline: a level line just under the writing asks", pen.underline({ line(20, 33, 58, 33) }, box) == true)
  ok("underline: drawn right to left", pen.underline({ line(60, 33, 21, 33.5) }, box) == true)
  ok("underline: touching the bottom of the letters", pen.underline({ line(22, 29.5, 60, 29.5) }, box) == true)
  ok("underline: a slight slope is fine", pen.underline({ line(20, 31.5, 58, 35.5) }, box) == true)
  ok("underline: a good part of the width is enough", pen.underline({ line(30, 33, 51, 33) }, box) == true)
  ok("underline: a short dash stays ink", pen.underline({ line(20, 33, 28, 33) }, box) == false)
  ok("underline: spanning too little of the writing stays ink", pen.underline({ line(20, 33, 36, 33) }, box) == false)
  ok("underline: slanted stays ink", pen.underline({ line(20, 31, 58, 41) }, box) == false)
  ok("underline: far below (the next line of writing) stays ink", pen.underline({ line(20, 40, 58, 40) }, box) == false)
  ok("underline: through the middle of the letters (crossing out) is none",
    pen.underline({ line(20, 27.5, 58, 27.5) }, box) == false)
  ok("underline: above the writing is none", pen.underline({ line(20, 22, 58, 22) }, box) == false)
  ok("underline: beside the writing is none", pen.underline({ line(70, 33, 110, 33) }, box) == false)
  ok("underline: a wavy line stays ink", pen.underline({ stroke(zigzag(20, 32, 38, 3, 8, true)) }, box) == false)
  ok("underline: no writing above, no underline", pen.underline({ line(20, 33, 58, 33) }, nil) == false)
  -- Written in the same pen group as the words (quickly after them): its last stroke underlines the rest.
  ok("underline: the last stroke of the writing's own group",
    pen.underline({ writing[1], writing[2], line(20, 33, 58, 33) }) == true)
  ok("underline: a group that ends with a word is none", pen.underline({ line(20, 33, 58, 33), writing[1] }) == false)
  ok("underline: odd input is none, never an error", pen.underline(nil, box) == false
    and pen.underline({ {} }, box) == false and pen.underline({ { { x = "a" } } }, box) == false
    and pen.underline({ line(20, 33, 58, 33) }, { x = "a", y = 1, w = 2, h = 3 }) == false)

  -- Natural handwriting (user, 16 Dec): curled ends, a gentle arc, two lines.
  ok("underline: the tolerances are named", (U.hook or 0) > 0 and (U.hook_turn or 0) > 0 and (U.arc or 0) > 0
    and (U.drop or 0) > 0 and (U.writing or 0) > 0)
  local function path(pts) return stroke(pts, 3) end
  ok("underline: a hook at the start and a tail at the end",
    pen.underline({ path({ mm(23, 34.5), mm(20.5, 32.5), mm(22, 32.6), mm(58, 33), mm(60, 32.6), mm(58.5, 31) }) }, box)
    == true)
  local function bow(x0, x1, y, sag)
    local pts = {}
    for i = 0, 20 do
      local u = i / 20
      pts[#pts + 1] = mm(x0 + (x1 - x0) * u, y - 4 * sag * u * (1 - u))
    end
    return path(pts)
  end
  ok("underline: a gentle arc", pen.underline({ bow(20, 58, 33.5, 1.8) }, box) == true)
  ok("underline: a gentle sag", pen.underline({ bow(20, 58, 32, -1.8) }, box) == true)
  ok("underline: a deep arc stays ink", pen.underline({ bow(20, 58, 35, 9) }, box) == false)
  ok("underline: a hooked short dash stays ink",
    pen.underline({ path({ mm(23, 34.5), mm(20.5, 32.5), mm(22, 32.6), mm(28, 33) }) }, box) == false)
  ok("underline: a hooked line through the letters is none",
    pen.underline({ path({ mm(23, 29.5), mm(20.5, 27.5), mm(22, 27.6), mm(58, 27.6) }) }, box) == false)
  ok("underline: a double underline in the writing's own group", pen.underline({ writing[1], writing[2],
    line(20, 32, 58, 32), line(20, 34, 58, 34) }) == true)
  ok("underline: two lines in a group of their own", pen.underline({ line(20, 32, 58, 32), line(20, 34, 58, 34) }, box)
    == true)
  ok("is_writing: words are, a dash is not", pen.is_writing(writing) == true
    and pen.is_writing({ line(20, 33, 28, 33) }) == false and pen.is_writing(nil) == false)
  ok("underline: a line under a line underlines no writing", pen.underline({ line(20, 33, 58, 33) },
    { x = 20 * MM, y = 30 * MM, w = 38 * MM, h = 0.5 * MM }) == false)

  -- The user's real strokes (tests/kobo_underline.lua): "Yes ?" and two wavy lines under it.
  local real = dofile(TESTS .. "/kobo_underline.lua").strokes()
  local yes = {}
  for i = 3, 8 do yes[#yes + 1] = real[i] end
  local rx, ry, rw, rh = pen.bounds(yes)
  local ybox = { x = rx, y = ry, w = rw, h = rh }
  ok("real: the first wavy line under \"Yes ?\" is an underline", pen.underline({ real[9] }, ybox) == true)
  ok("real: the second, lower and more arched, is one too", pen.underline({ real[10] }, ybox) == true)
  ok("real: both in one group are one underline", pen.underline({ real[9], real[10] }, ybox) == true)
  local function moved(st, dy)
    local out = {}
    for i, p in ipairs(st) do out[i] = { x = p.x, y = p.y + dy, w = p.w, t = p.t } end
    return out
  end
  ok("real: the same line through the letters is crossing out, no underline",
    pen.underline({ moved(real[9], -110) }, ybox) == false)
  ok("real: the second line above, under the first one, underlines no writing",
    pen.underline({ real[2] }, (function()
      local x, y, w, h = pen.bounds({ real[1] })
      return { x = x, y = y, w = w, h = h }
    end)()) == false)
  ok("real: a short piece of the line stays ink", pen.underline({ { real[9][1], real[9][2], real[9][3], real[9][4],
    real[9][5], real[9][6], real[9][7], real[9][8], real[9][9], real[9][10], real[9][11], real[9][12] } }, ybox) == false)
end

S.done()
