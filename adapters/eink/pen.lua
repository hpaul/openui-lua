--[[
Pen input for e-ink pages: what a group of pen strokes means, and what it
does to the page items of adapters/eink/layout.lua.

  local pen = require("eink.pen")
  local g = pen.classify(strokes)            -- { kind =, x =, y =, box = }
  local action = pen.action(g, items, ctx)   -- nil: the ink means nothing here
  local action, g = pen.decide(strokes, items, ctx)  -- both steps
  pen.wait(strokes, items)       -- seconds to wait for another stroke first
  pen.joins(strokes, x, y)       -- a stroke starting at (x, y) joins the group
  pen.erase(strokes, x, y)       -- the strokes an eraser at (x, y) leaves,
                                 -- and how many it took
  pen.scrub(strokes, box)        -- the strokes a scribble over `box` leaves,
                                 -- and how many it took
  pen.bounds(strokes)            -- x, y, w, h of the ink, or nil
  pen.recent(g)                  -- what the host keeps of a group that was
                                 -- writing, for ctx.recent (see "Dots")
  pen.is_dot(g, recent)          -- whether tap `g` is a dot of that writing
  pen.underline(strokes, above)  -- whether the group ends with an underline
                                 -- of the writing above it (see "Underline")
  pen.is_writing(strokes)        -- whether the group is tall enough to be the
                                 -- writing an underline underlines

A stroke is a list of points { x =, y =, t = seconds } from pen-down to
pen-up (a point may also carry p, the pressure from 0 to 1; nothing here
reads it). A group, `strokes`, is the strokes written close together in time
and place: the two strokes of a tick, the letters of a word.

Gestures, tried in the order of GESTURES; the first that fits wins:
  tap       a touch that hardly moves, shorter than HOLD.time
  hold      the same, held longer
  circle    one stroke that turns a full loop around something
  scribble  one dense back-and-forth stroke, to cross something out
  strike    one roughly straight, roughly level line
  tick      a check mark: a short leg down, a longer leg up to the right,
            in one stroke or two that meet
  writing   anything else

Actions, for the host to carry out (fields as in layout.lua's `tap` kinds):
  { kind = "press", id = }              session:press(id)
  { kind = "choose", target =, value = } session:write(target, value)
  { kind = "unchoose", target = }        session:write(target, js.null)
  { kind = "toggle", target =, name =, set = } flip check box `name`, or
                                         tick it when set is true
  { kind = "slide", id =, value = }     session:write(id, [value])
  { kind = "page", key =, page = }      show page `page` of `key`
  { kind = "follow", text = }           send `text` to the assistant
  { kind = "ink", id = }                the group is handwriting in field id
  { kind = "clear", id = }              rub out the handwriting of field id
  { kind = "remove", id = }             hide component id and everything in
                                         it, in place (no reflow)

What each gesture does on each kind of item is the table ACTIONS. The key
`static` stands for items without a `tap` kind (a text, a card, a callout,
a chart):
  tap      press, choose, toggle, slide (to where it lands), page, follow;
           on a field, a dot of a word already started there
  circle   press, choose, follow; in a field, handwriting
  tick     choose, tick a check box; in a field, handwriting
  strike   unchoose the chosen option, where the group may be left empty
           (CLEARABLE, no `required` rule, no defaultValue to fall back
           to); in a field, handwriting; on a static item, remove it
           (see "Removing" below)
  scribble fills in an option or check box (chooses or ticks it); rubs
           out a field's handwriting
  writing  any other mark on an option or check box (a cross, a dot, a
           fill) chooses or ticks it, as on a paper form; handwriting in a
           field; elsewhere nothing, the ink fades
  hold     a dot of a word already started in a field

Dots. A tap or hold that comes within THRESHOLDS.dot.time of the end of
writing (a group the host kept as ink: free ink, or handwriting in a field)
and within THRESHOLDS.dot.reach of that ink is a dot of the handwriting (the
dot of an i, a full stop), never a press, choice, toggle, page turn or
follow-up: in or near a field (THRESHOLDS.hit.field) it is that field's
handwriting, elsewhere it means nothing (the host keeps it as ink). The host
passes the writing as ctx.recent = pen.recent(g) after each such group. A
tap in a field that already holds handwriting is a dot of it at any time
(the `write` row below); a deliberate tap far from fresh ink, or after the
pause, acts as usual.

Removing (a strike on a static item). Only a strike removes, and only when
no item with a `tap` kind lies under its middle (within THRESHOLDS.hit.mark):
a strike on a button or an option never removes the card around it, and a
strike within a field's reach (THRESHOLDS.hit.field) stays handwriting. The
target is the innermost static item under the strike's middle; the first
item of the page (its root) is never removed, and no item further out is
tried. Then:
  - when the middle lies on a text line of the item (a text op, one line
    height tall), it must be in the line's middle band (REMOVE.band), as a
    strike-through is; lower or higher it is an underline or an overline and
    removes nothing;
  - elsewhere in the item the strike must span REMOVE.cover of the item's
    width, or REMOVE.container_cover when other items lie inside it (then
    the middle is in a gap between them, where an underline of a whole line
    would also land).
The host hides the item and its children and draws nothing in their place.

Underline (asking, hosts/koreader/asker.lua). Free writing is asked about
once the user underlines it: the group ends with a line, as a hand draws
one. Its ends may curl (a hook where the pen lands, a tail where it lifts):
up to underline.hook of each end that turns more than underline.hook_turn
away from the line's way is left out, and the rest, the line's body, is
judged. The body is at least strike.length long, level
(THRESHOLDS.underline.slope, stricter than a strike's), with no doubling
back and no waves (strike.wave: one rise and fall is a gentle arc, more is
a wavy line), and strays from its end-to-end line by at most underline.arc
of its length (or strike.bend, for short lines). Its middle (the mean
height of the body) lies just under the bottom of the writing: at most
underline.below under it, or underline.drop of the writing's height for big
handwriting, and at most underline.above, or underline.rise of the
writing's height, above it, so a line through the letters is crossing out,
not an underline. The body spans underline.cover of the writing's width,
and the writing is at least underline.writing tall (a line under a line
underlines no writing). The writing is the group's other strokes, when the
underline came in the same group (drawn quickly after the words), else
`above`, the box of the newest writing before it. Lines at the end of a
group are all underlines (a double underline): the writing is what comes
before them, and one of them lying under it is enough. A short or slanted
line, a wavy one, or one further down (the next line of writing), stays
plain ink. The underline does not act on the page: a strike on a
component's text line still removes it, an underline there removes nothing
(see "Removing"); the host keeps the underline as ink.

`ctx` is optional: ctx.node(id) gives the session node of a group (to see
which option is chosen and its rules), ctx.has_ink(id) says whether field
`id` already holds handwriting, ctx.line_height(role) the height of a text
line of `role` as drawn (default: the token size x REMOVE.line).

To add a gesture: add its test to GESTURES, and a row to ACTIONS for the
items it acts on. Thresholds are in THRESHOLDS, in millimetres, seconds and
degrees.

Pure Lua: no host calls, no globals. Strokes come from a device, so odd
input (no points, missing numbers) gives "nothing" rather than an error.
]]

local js = require("openui.js")
local T = require("eink.tokens")

local sqrt, abs, floor, max, min = math.sqrt, math.abs, math.floor, math.max, math.min
local pi = math.pi
local atan2 = math.atan2 or math.atan -- Lua 5.1 / LuaJIT, or Lua 5.3+

local P = {}

-- Pixels per millimetre on the panel the tokens describe.
local MM = T.dpi / 25.4
local DEG = pi / 180

--- Every threshold the recognizer and the hit test use.
P.THRESHOLDS = {
  tap = { move = 1.5 },               -- mm: a tap stays this close to where it lands
  hold = { time = 0.5 },              -- s: a still touch this long is a hold
  resample = 1,                       -- mm between the points the shape tests look at
  circle = {
    turn = 290,                       -- degrees: winds at least this far round its centre
    max_turn = 800,                   -- degrees: more is a scribble of loops
    gap = 0.45,                       -- end-to-start gap of a loop short of a full turn, as a share of its size
    size = 4,                         -- mm: the loop's smaller side at least
    aspect = 0.1,                     -- smaller side / larger side at least
    loop_length = 1.5,                -- ink length / (perimeter x turns) at most
  },
  scribble = {
    reversals = 4,                    -- back-and-forth turns along one axis
    swing = 0.3,                      -- a turn counts after moving back this share of the extent
    min_swing = 2,                    -- mm: and at least this far
    density = 3,                      -- ink length / larger side at least
    axis_share = 0.7,                 -- the back-and-forth axis is at least this share of the other
    size = 4,                         -- mm: the larger side at least
  },
  strike = {
    length = 10,                      -- mm: from end to end at least
    straight = 0.1,                   -- strays from its end-to-end line by this share of its length at most
    bend = 1.5,                       -- mm: or by this much, for short lines
    wave = 1.2,                       -- mm: an up-and-down this big counts as a wave
    slope = 25,                       -- degrees from level at most
  },
  tick = {
    size = 2,                         -- mm: the larger side at least
    short_leg = 1,                    -- mm: the leg down at least
    ratio = 1.15,                     -- the leg up is this much longer than the leg down
    straight = 0.75,                  -- each leg: end-to-end / ink length at least
    min_rise = 20,                    -- degrees: the leg up climbs at least this steeply
    join = 4,                         -- mm: a second stroke starting this near the first one's end joins it
  },
  wait = {
    write = 0.9,                      -- s: near a field, the pause between words' strokes
    mark = 0.45,                      -- s: elsewhere, time for a tick's second stroke
    tap = 0,                          -- s: a tap outside fields acts at once
  },
  group = { reach = 12 },             -- mm: a stroke starting this near the group joins it
  underline = {                       -- a line that asks about the writing above it (see "Underline")
    below = 6,                        -- mm: its middle lies at most this far under the writing's bottom
    drop = 0.5,                       -- or this share of the writing's height, when that is more (big writing)
    above = 2,                        -- mm: and at most this far above that bottom (through the letters' feet)
    rise = 0.25,                      -- and at most this share of the writing's height above it
    cover = 0.5,                      -- share of the writing's width it spans at least
    slope = 10,                       -- degrees from level at most
    hook = 8,                         -- mm: of each end, at most this much curls off and is left out
    hook_turn = 45,                   -- degrees: an end's part turned this far from the line's way is a curl
    arc = 0.12,                       -- the body strays from its end-to-end line by this share of its length at most
    writing = 2,                      -- mm: the writing above is at least this tall
  },
  hit = {
    tap = 1,                          -- mm: a tap this far outside an item still hits it
    mark = 3,                         -- mm: the same for ticks, circles and strikes
    field = 4,                        -- mm: writing this far outside a field still lands in it
  },
  erase = { radius = 3 },             -- mm: the eraser's reach
  dot = {
    time = 1.0,                       -- s: a tap this soon after writing ends may be its dot
    reach = 6,                        -- mm: and this near the writing's box
  },
  scrub = {
    cover = 0.6,                      -- share of a stroke's points under a scribble for it to go
    reach = 1.5,                      -- mm: the scribble's box grows by this much
  },
  palm = {
    window = 1.0,                     -- s: finger touches are ignored this long after the pen was near
    tap_delay = 0.25,                 -- s: a finger tap waits this long for the pen before it counts
  },
}

--- When a strike removes a static item (see "Removing" above).
P.REMOVE = {
  band = { 0.2, 0.8 },                -- share of a text line's height: a strike-through crosses it here
  line = 1.3,                         -- line height / type token size, without ctx.line_height
  cover = 0.5,                        -- share of a leaf item's width the strike spans at least
  container_cover = 0.8,              -- the same for an item with other items inside it
}

-- Limits on device input, so a stuck pen cannot make a loop run for long.
P.LIMITS = {
  points = 6000,                      -- points of one stroke looked at
  strokes = 200,                      -- strokes of one group looked at
}

-- Groups whose choice may be struck out, back to no choice (unless the
-- group's rules say `required`).
P.CLEARABLE = { Select = true, RadioGroup = true }

local TH = P.THRESHOLDS

-- ---------------------------------------------------------------------------
-- Geometry
-- ---------------------------------------------------------------------------

local num = js.is_finite

local function good(pt) return type(pt) == "table" and num(pt.x) and num(pt.y) end

local function dist(ax, ay, bx, by) return sqrt((ax - bx) ^ 2 + (ay - by) ^ 2) end

--- The angle from a to b, wrapped to -pi..pi.
local function turn_between(a, b)
  local d = b - a
  while d > pi do d = d - 2 * pi end
  while d < -pi do d = d + 2 * pi end
  return d
end

--- The usable points of one stroke, in order, at most LIMITS.points.
local function clean(stroke)
  local out = {}
  if type(stroke) ~= "table" then return out end
  local n = min(#stroke, P.LIMITS.points)
  for i = 1, n do
    if good(stroke[i]) then out[#out + 1] = stroke[i] end
  end
  return out
end

--- Points at least `step` apart along the stroke, with the last point kept.
local function resample(pts, step)
  local out = {}
  if #pts == 0 then return out end
  out[1] = pts[1]
  local last = pts[1]
  for i = 2, #pts do
    local p = pts[i]
    if dist(p.x, p.y, last.x, last.y) >= step then
      out[#out + 1] = p
      last = p
    end
  end
  if #pts > 1 and out[#out] ~= pts[#pts] then
    if #out > 1 and dist(pts[#pts].x, pts[#pts].y, out[#out].x, out[#out].y) < step / 2 then
      out[#out] = pts[#pts]
    else
      out[#out + 1] = pts[#pts]
    end
  end
  return out
end

--- Length, box and turning of one point list.
local function shape(pts)
  local s = { n = #pts, length = 0, turn = 0 }
  if #pts == 0 then return s end
  local x0, y0, x1, y1 = pts[1].x, pts[1].y, pts[1].x, pts[1].y
  local heading
  for i = 2, #pts do
    local a, b = pts[i - 1], pts[i]
    s.length = s.length + dist(a.x, a.y, b.x, b.y)
    x0, x1 = min(x0, b.x), max(x1, b.x)
    y0, y1 = min(y0, b.y), max(y1, b.y)
    if a.x ~= b.x or a.y ~= b.y then
      local h = atan2(b.y - a.y, b.x - a.x)
      if heading then s.turn = s.turn + turn_between(heading, h) end
      heading = h
    end
  end
  s.x0, s.y0, s.x1, s.y1 = x0, y0, x1, y1
  s.w, s.h = x1 - x0, y1 - y0
  s.first, s.last = pts[1], pts[#pts]
  s.chord = dist(s.first.x, s.first.y, s.last.x, s.last.y)
  return s
end

--- How often the pen turns back along one axis ("x" or "y"); a turn counts
--- once the pen has gone `swing` pixels the other way.
local function reversals(pts, axis, swing)
  if #pts == 0 then return 0 end
  local count, dir = 0, 0
  local start = pts[1][axis]
  local ext = start
  for i = 2, #pts do
    local v = pts[i][axis]
    if dir == 0 then
      if v - start >= swing then
        dir, ext = 1, v
      elseif start - v >= swing then
        dir, ext = -1, v
      end
    elseif dir > 0 then
      if v > ext then
        ext = v
      elseif ext - v >= swing then
        count, dir, ext = count + 1, -1, v
      end
    else
      if v < ext then
        ext = v
      elseif v - ext >= swing then
        count, dir, ext = count + 1, 1, v
      end
    end
  end
  return count
end

--- Distance from (px, py) to the line through a and b.
local function to_line(px, py, a, b)
  local dx, dy = b.x - a.x, b.y - a.y
  local len = sqrt(dx * dx + dy * dy)
  if len == 0 then return dist(px, py, a.x, a.y) end
  return abs((px - a.x) * dy - (py - a.y) * dx) / len
end

--- How far the points wind around (cx, cy), in radians, signed: a loop
--- round the point is 2 pi wherever it starts.
local function winding(pts, cx, cy)
  local total, last = 0, nil
  for _, p in ipairs(pts) do
    if p.x ~= cx or p.y ~= cy then
      local a = atan2(p.y - cy, p.x - cx)
      if last then total = total + turn_between(last, a) end
      last = a
    end
  end
  return total
end

-- ---------------------------------------------------------------------------
-- Gestures
-- ---------------------------------------------------------------------------

--- What every test needs, worked out once per group.
local function features(strokes)
  local f = { strokes = {}, t0 = nil, t1 = nil }
  if type(strokes) ~= "table" then return f end
  for i = 1, min(#strokes, P.LIMITS.strokes) do
    local pts = clean(strokes[i])
    if #pts > 0 then
      f.strokes[#f.strokes + 1] = pts
      for _, p in ipairs(pts) do
        if num(p.t) then
          f.t0 = f.t0 and min(f.t0, p.t) or p.t
          f.t1 = f.t1 and max(f.t1, p.t) or p.t
        end
      end
    end
  end
  local all = {}
  for _, pts in ipairs(f.strokes) do
    for _, p in ipairs(pts) do all[#all + 1] = p end
  end
  f.all = shape(all)
  f.duration = (f.t0 and f.t1) and (f.t1 - f.t0) or 0
  if #f.strokes == 1 then
    f.line = resample(f.strokes[1], TH.resample * MM)
    f.one = shape(f.line)
  end
  return f
end

--- The farthest any point gets from the first one.
local function spread(f)
  local first = f.strokes[1][1]
  local far = 0
  for _, pts in ipairs(f.strokes) do
    for _, p in ipairs(pts) do far = max(far, dist(p.x, p.y, first.x, first.y)) end
  end
  return far
end

local function still(f) return #f.strokes == 1 and spread(f) <= TH.tap.move * MM end

local function box_of(s) return { x = s.x0, y = s.y0, w = s.w, h = s.h } end

local function centre(s) return s.x0 + s.w / 2, s.y0 + s.h / 2 end

local function is_circle(f)
  local s, c = f.one, TH.circle
  if not s or s.n < 4 then return nil end
  local small, large = min(s.w, s.h), max(s.w, s.h)
  if small < c.size * MM or large <= 0 or small / large < c.aspect then return nil end
  local x, y = centre(s)
  local turn = abs(winding(f.line, x, y))
  if turn < c.turn * DEG or turn > c.max_turn * DEG then return nil end
  if turn < 2 * pi and s.chord > c.gap * large then return nil end
  -- As long as the loops it winds, so a zigzag that happens to wind is no circle.
  local perimeter = pi * (s.w + s.h) / 2
  if s.length > c.loop_length * perimeter * turn / (2 * pi) then return nil end
  return { x = x, y = y }
end

local function is_scribble(f)
  local s, c = f.one, TH.scribble
  if not s or s.n < 4 then return nil end
  local width = max(s.w, s.h)
  if width < c.size * MM then return nil end
  if s.length / width < c.density then return nil end
  -- Back and forth along an axis at least `axis_share` as long as the other
  -- one: a row of written arches ("mmm") goes up and down too, but along.
  local turns = 0
  if s.w >= c.axis_share * s.h then turns = reversals(f.line, "x", max(c.min_swing * MM, c.swing * s.w)) end
  if s.h >= c.axis_share * s.w then
    turns = max(turns, reversals(f.line, "y", max(c.min_swing * MM, c.swing * s.h)))
  end
  if turns < c.reversals then return nil end
  local x, y = centre(s)
  return { x = x, y = y }
end

--- The farthest any point lies from the line through the stroke's ends.
local function deviation(pts, a, b)
  local far = 0
  for _, p in ipairs(pts) do far = max(far, to_line(p.x, p.y, a, b)) end
  return far
end

local function is_strike(f)
  local s, c = f.one, TH.strike
  if not s or s.n < 2 then return nil end
  if s.chord < c.length * MM then return nil end
  if deviation(f.line, s.first, s.last) > max(c.bend * MM, c.straight * s.chord) then return nil end
  -- No waves (a row of small arches) and no doubling back.
  if reversals(f.line, "y", c.wave * MM) > 1 or reversals(f.line, "x", c.wave * MM) > 0 then return nil end
  local dx, dy = abs(s.last.x - s.first.x), abs(s.last.y - s.first.y)
  if dy > dx * math.tan(c.slope * DEG) then return nil end
  return { x = (s.first.x + s.last.x) / 2, y = (s.first.y + s.last.y) / 2 }
end

--- A tick in one point list: the lowest point splits it into a leg down
--- and a longer leg up to the right.
local function tick_in(pts)
  local c = TH.tick
  local s = shape(pts)
  if s.n < 3 or max(s.w, s.h) < c.size * MM then return nil end
  local vi = 1
  for i = 2, #pts do
    if pts[i].y > pts[vi].y then vi = i end
  end
  if vi == 1 or vi == #pts then return nil end
  local a, v, b = pts[1], pts[vi], pts[#pts]
  local down, up = {}, {}
  for i = 1, vi do down[#down + 1] = pts[i] end
  for i = vi, #pts do up[#up + 1] = pts[i] end
  local sd, su = shape(down), shape(up)
  if sd.chord < c.short_leg * MM or su.chord < c.ratio * sd.chord then return nil end
  if sd.length <= 0 or su.length <= 0 then return nil end
  if sd.chord / sd.length < c.straight or su.chord / su.length < c.straight then return nil end
  -- The leg down goes down, not mostly left; the leg up goes right and climbs.
  if v.y - a.y < 0.3 * sd.chord or a.x - v.x > 0.5 * (v.y - a.y) then return nil end
  local rise, run = v.y - b.y, b.x - v.x
  if run <= 0 or rise <= 0 or atan2(rise, run) < c.min_rise * DEG then return nil end
  return { x = v.x, y = v.y }
end

local function is_tick(f)
  if #f.strokes == 1 then return tick_in(f.line) end
  if #f.strokes ~= 2 then return nil end
  local first, second = f.strokes[1], f.strokes[2]
  local e, b = first[#first], second[1]
  if dist(e.x, e.y, b.x, b.y) > TH.tick.join * MM then return nil end
  local joined = {}
  for _, p in ipairs(first) do joined[#joined + 1] = p end
  for _, p in ipairs(second) do joined[#joined + 1] = p end
  return tick_in(resample(joined, TH.resample * MM))
end

--- The gestures in the order they are tried. Each test returns the
--- gesture's anchor { x =, y = } (the point it acts on) or nil.
P.GESTURES = {
  { kind = "tap", test = function(f)
    if still(f) and f.duration < TH.hold.time then return { x = f.strokes[1][1].x, y = f.strokes[1][1].y } end
  end },
  { kind = "hold", test = function(f)
    if still(f) and f.duration >= TH.hold.time then return { x = f.strokes[1][1].x, y = f.strokes[1][1].y } end
  end },
  { kind = "circle", test = is_circle },
  { kind = "scribble", test = is_scribble },
  { kind = "strike", test = is_strike },
  { kind = "tick", test = is_tick },
}

--- The gesture a group of strokes makes: { kind =, x =, y =, box = }, with
--- (x, y) the point it acts on; kind "none" when there is no ink.
function P.classify(strokes)
  local f = features(strokes)
  if #f.strokes == 0 then return { kind = "none" } end
  local box = box_of(f.all)
  for _, g in ipairs(P.GESTURES) do
    local at = g.test(f)
    if at then return { kind = g.kind, x = at.x, y = at.y, box = box, t0 = f.t0, t1 = f.t1 } end
  end
  local x, y = centre(f.all)
  return { kind = "writing", x = x, y = y, box = box, t0 = f.t0, t1 = f.t1 }
end

-- ---------------------------------------------------------------------------
-- Actions
-- ---------------------------------------------------------------------------

local function str(v)
  if type(v) == "string" then return v end
  if type(v) == "number" or type(v) == "boolean" then return js.to_string(v) end
  return nil
end

local function has_ink(ctx, id) return ctx and type(ctx.has_ink) == "function" and ctx.has_ink(id) == true end

local function node_of(ctx, id)
  if not ctx or type(ctx.node) ~= "function" then return nil end
  local n = ctx.node(id)
  if type(n) == "table" then return n end
  return nil
end

--- Whether the option of `item` is the chosen one and its group may be left
--- with no choice.
local function may_unchoose(item, ctx)
  local node = node_of(ctx, item.target)
  if not node or not P.CLEARABLE[node.type] then return false end
  local props = type(node.props) == "table" and node.props or {}
  local rules = props.rules
  if js.is_object(rules) and js.get(rules, "required") == true then return false end
  -- A group with a default shows the default again once emptied (layout.lua).
  if props.defaultValue ~= nil and not js.is_null(props.defaultValue) then return false end
  local chosen = str(node.value)
  return chosen ~= nil and chosen == item.value
end

--- The Slider's value at x. forms.lua draws the track SLIDER_INSET pixels
--- inside the item on each side.
local SLIDER_INSET = 18

local function slider_value(item, x)
  local mn, mx, step = item.min, item.max, item.step
  if not (num(mn) and num(mx) and num(step)) or mx <= mn or step <= 0 then return nil end
  local x0, x1 = item.x + SLIDER_INSET, item.x + item.w - SLIDER_INSET
  if x1 <= x0 then return nil end
  local share = (x - x0) / (x1 - x0)
  if share < 0 then share = 0 elseif share > 1 then share = 1 end
  local v = mn + floor(share * (mx - mn) / step + 0.5) * step
  if v > mx then v = v - step end
  if v < mn then v = mn end
  return v
end

local function press(item) return { kind = "press", id = item.id } end

local function choose(item)
  if item.value == nil then return nil end
  return { kind = "choose", target = item.target, value = item.value }
end

local function unchoose(item, _, ctx)
  if may_unchoose(item, ctx) then return { kind = "unchoose", target = item.target } end
  return nil
end

local function flip(item)
  if item.name == nil then return nil end
  return { kind = "toggle", target = item.target, name = item.name }
end

local function tick_box(item)
  if item.name == nil then return nil end
  return { kind = "toggle", target = item.target, name = item.name, set = true }
end

local function slide(item, g)
  local v = slider_value(item, g.x)
  if v == nil then return nil end
  return { kind = "slide", id = item.id, value = v }
end

local function turn_page(item) return { kind = "page", key = item.key, page = item.page } end

local function follow(item)
  if type(item.text) ~= "string" then return nil end
  return { kind = "follow", text = item.text }
end

local function ink(item) return { kind = "ink", id = item.id } end

--- A dot belongs to a word already started in the field; alone it is a slip.
local function more_ink(item, _, ctx)
  if has_ink(ctx, item.id) then return ink(item) end
  return nil
end

local function clear(item, _, ctx)
  if has_ink(ctx, item.id) then return { kind = "clear", id = item.id } end
  return nil
end

--- The height of a text line of `role` as drawn.
local function line_height(role, ctx)
  if ctx and type(ctx.line_height) == "function" then
    local h = ctx.line_height(role)
    if num(h) and h > 0 then return h end
  end
  local t = type(role) == "string" and T.type[role] or T.type.prose
  return t.size * P.REMOVE.line
end

--- Whether the strike `g` takes out static item `items[i]` (see "Removing").
local function removes(items, i, g, ctx)
  local item, R = items[i], P.REMOVE
  local x, y = g.x, g.y
  for _, op in ipairs(type(item.ops) == "table" and item.ops or {}) do
    if type(op) == "table" and op.op == "text" and num(op.x) and num(op.y) then
      local h = line_height(op.role, ctx)
      if y >= op.y and y < op.y + h and x >= op.x then
        return y >= op.y + R.band[1] * h and y <= op.y + R.band[2] * h
      end
    end
  end
  local box = g.box
  if type(box) ~= "table" or not (num(box.x) and num(box.w)) or item.w <= 0 then return false end
  local span = min(box.x + box.w, item.x + item.w) - max(box.x, item.x)
  local cover = R.cover
  for k = i + 1, #items do
    local other = items[k]
    if type(other) == "table" and num(other.x) and num(other.y) and num(other.w) and num(other.h)
      and other.x >= item.x and other.y >= item.y and other.x + other.w <= item.x + item.w
      and other.y + other.h <= item.y + item.h then
      cover = R.container_cover
      break
    end
  end
  return span >= cover * item.w
end

local function remove(item) return { kind = "remove", id = item.id } end

--- What each gesture does to each kind of item (the item's `tap`), and how
--- far outside an item it may land (THRESHOLDS.hit).
P.ACTIONS = {
  tap = { reach = "tap", press = press, choose = choose, toggle = flip, slide = slide, page = turn_page,
    follow = follow, write = more_ink },
  hold = { reach = "tap", write = more_ink },
  circle = { reach = "mark", press = press, choose = choose, follow = follow, write = ink },
  tick = { reach = "mark", choose = choose, toggle = tick_box, write = ink },
  strike = { reach = "mark", choose = unchoose, write = ink, static = remove },
  scribble = { reach = "mark", choose = choose, toggle = tick_box, write = clear },
  writing = { reach = "field", choose = choose, toggle = tick_box, write = ink },
}

local function inside(item, x, y, m)
  return num(item.x) and num(item.y) and num(item.w) and num(item.h)
    and x >= item.x - m and x < item.x + item.w + m and y >= item.y - m and y < item.y + item.h + m
end

--- The static item gesture `g` acts on with row.static, or nil: the
--- innermost item without a tap kind under its anchor, when no item with
--- one lies there (see "Removing").
local function static_target(g, items, m)
  for i = #items, 1, -1 do
    local item = items[i]
    if type(item) == "table" then
      if item.tap ~= nil and inside(item, g.x, g.y, m) then return nil end
      if item.tap == nil and inside(item, g.x, g.y, 0) then
        -- Interactive items inside it may still lie within reach of the anchor.
        for k = i + 1, #items do
          local other = items[k]
          if type(other) == "table" and other.tap ~= nil and inside(other, g.x, g.y, m) then return nil end
        end
        return i
      end
    end
  end
  return nil
end

--- What the host keeps of a group it took as writing (free ink or a
--- field's handwriting), as ctx.recent: its box and when it ended. Nil when
--- the group has no box or no time.
function P.recent(g)
  if type(g) ~= "table" or type(g.box) ~= "table" or not num(g.t1) then return nil end
  local b = g.box
  if not (num(b.x) and num(b.y) and num(b.w) and num(b.h)) then return nil end
  return { box = { x = b.x, y = b.y, w = b.w, h = b.h }, t = g.t1 }
end

--- Whether tap or hold `g` is a dot of the writing `recent` (see "Dots").
function P.is_dot(g, recent)
  if type(g) ~= "table" or (g.kind ~= "tap" and g.kind ~= "hold") then return false end
  if type(recent) ~= "table" or type(recent.box) ~= "table" then return false end
  if not (num(g.t0) and num(recent.t) and num(g.x) and num(g.y)) then return false end
  local dt = g.t0 - recent.t
  if dt < 0 or dt > TH.dot.time then return false end
  local b = recent.box
  if not (num(b.x) and num(b.y) and num(b.w) and num(b.h)) then return false end
  local dx = max(b.x - g.x, 0, g.x - (b.x + b.w))
  local dy = max(b.y - g.y, 0, g.y - (b.y + b.h))
  return sqrt(dx * dx + dy * dy) <= TH.dot.reach * MM
end

--- The body of a hand-drawn line (see "Underline"): the resampled points
--- with the curls at its ends left out, and its middle height, x span and
--- length; nil when the body is no level, straight-enough line.
local function line_body(stroke)
  local U, K = TH.underline, TH.strike
  local pts = resample(clean(stroke), TH.resample * MM)
  local n = #pts
  if n < 2 then return nil end
  -- The line's way: from a quarter to three quarters of its ink, clear of the ends.
  local cum = { 0 }
  for i = 2, n do cum[i] = cum[i - 1] + dist(pts[i - 1].x, pts[i - 1].y, pts[i].x, pts[i].y) end
  local total = cum[n]
  local qa, qb = 1, n
  for i = n, 1, -1 do
    if cum[i] >= total / 4 then qa = i end
    if cum[i] >= total * 3 / 4 then qb = i end
  end
  if pts[qa].x == pts[qb].x and pts[qa].y == pts[qb].y then return nil end
  local way = atan2(pts[qb].y - pts[qa].y, pts[qb].x - pts[qa].x)
  local reach, turn = U.hook * MM, U.hook_turn * DEG
  local function off(a, b)
    return (a.x ~= b.x or a.y ~= b.y) and abs(turn_between(way, atan2(b.y - a.y, b.x - a.x))) > turn
  end
  local s, e = 1, n
  for i = 1, n - 1 do
    if cum[i] > reach then break end
    if off(pts[i], pts[i + 1]) then s = i + 1 end
  end
  for i = n, 2, -1 do
    if total - cum[i] > reach then break end
    if off(pts[i - 1], pts[i]) then e = i - 1 end
  end
  if e - s < 1 then return nil end
  local body = {}
  for i = s, e do body[#body + 1] = pts[i] end
  local a, b = body[1], body[#body]
  local chord = dist(a.x, a.y, b.x, b.y)
  if chord < K.length * MM then return nil end
  if abs(b.y - a.y) > abs(b.x - a.x) * math.tan(U.slope * DEG) then return nil end
  if deviation(body, a, b) > max(K.bend * MM, U.arc * chord) then return nil end
  if reversals(body, "y", K.wave * MM) > 1 or reversals(body, "x", K.wave * MM) > 0 then return nil end
  local sum, x0, x1 = 0, body[1].x, body[1].x
  for _, p in ipairs(body) do
    sum = sum + p.y
    x0, x1 = min(x0, p.x), max(x1, p.x)
  end
  return { y = sum / #body, x0 = x0, x1 = x1 }
end

--- Whether line body `l` underlines the writing in `box` (see "Underline").
local function under(l, box)
  local U = TH.underline
  if box.h < U.writing * MM then return false end
  local bottom = box.y + box.h
  if l.y > bottom + max(U.below * MM, U.drop * box.h) or l.y < bottom - min(U.above * MM, U.rise * box.h) then
    return false
  end
  return min(l.x1, box.x + box.w) - max(l.x0, box.x) >= U.cover * box.w
end

--- Whether group `strokes` is tall enough (underline.writing) to be the
--- writing an underline underlines, not a flat mark (a dash, a line).
function P.is_writing(strokes)
  local _, _, _, h = P.bounds(strokes)
  return h ~= nil and h >= TH.underline.writing * MM
end

--- Whether group `strokes` ends with an underline of writing (see
--- "Underline"). `above`: the box { x =, y =, w =, h = } of the newest
--- writing before the group, used when the group is the line(s) alone.
function P.underline(strokes, above)
  if type(strokes) ~= "table" then return false end
  local n = min(#strokes, P.LIMITS.strokes)
  if n == 0 then return false end
  -- The lines at the end of the group (a double underline is two).
  local lines, k = {}, n
  while k >= 1 do
    local l = line_body(strokes[k])
    if not l then break end
    lines[#lines + 1] = l
    k = k - 1
  end
  if #lines == 0 then return false end
  local box = above
  if k >= 1 then
    local rest = {}
    for i = 1, k do rest[i] = strokes[i] end
    local x, y, w, h = P.bounds(rest)
    box = x and { x = x, y = y, w = w, h = h } or nil
  end
  if type(box) ~= "table" or not (num(box.x) and num(box.y) and num(box.w) and num(box.h)) or box.w <= 0 then
    return false
  end
  for _, l in ipairs(lines) do
    if under(l, box) then return true end
  end
  return false
end

--- The action of gesture `g` on `items`, or nil. Later items lie on top, so
--- they are tested first. An item the anchor is inside wins; only when
--- there is none does the reach (THRESHOLDS.hit) count, so a mark at the
--- edge of one row never goes to the row next to it. Static items (no tap
--- kind) come last, for a row with `static`.
function P.action(g, items, ctx)
  local row = type(g) == "table" and P.ACTIONS[g.kind]
  if not row or not num(g.x) or not num(g.y) or type(items) ~= "table" then return nil end
  local m = TH.hit[row.reach] * MM
  local fm = max(m, TH.hit.field * MM)
  if ctx and P.is_dot(g, ctx.recent) then
    -- A dot of fresh handwriting: ink in a field near it, else nothing.
    for i = #items, 1, -1 do
      local item = items[i]
      if type(item) == "table" and item.tap == "write" and inside(item, g.x, g.y, fm) then return ink(item) end
    end
    return nil
  end
  for pass = 1, 2 do
    for i = #items, 1, -1 do
      local item = items[i]
      local fn = type(item) == "table" and item.tap ~= nil and row[item.tap]
      if fn then
        local reach = 0
        if pass == 2 then reach = item.tap == "write" and fm or m end
        if inside(item, g.x, g.y, reach) then return fn(item, g, ctx) end
      end
    end
  end
  if row.static then
    local i = static_target(g, items, m)
    -- The page's root (its first item) is never a target.
    if i and i > 1 and removes(items, i, g, ctx) then return row.static(items[i], g, ctx) end
  end
  return nil
end

--- The gesture of `strokes` and its action on `items` (the action may be nil).
function P.decide(strokes, items, ctx)
  local g = P.classify(strokes)
  return P.action(g, items, ctx), g
end

-- ---------------------------------------------------------------------------
-- Grouping and erasing
-- ---------------------------------------------------------------------------

--- x, y, w, h of all points of `strokes`, or nil when there are none.
function P.bounds(strokes)
  local f = features(strokes)
  if #f.strokes == 0 then return nil end
  local s = f.all
  return s.x0, s.y0, s.w, s.h
end

--- Whether the field item under (x, y) is a write field, within the field reach.
local function near_field(items, x, y)
  if type(items) ~= "table" then return false end
  local m = TH.hit.field * MM
  for i = #items, 1, -1 do
    local item = items[i]
    if type(item) == "table" and item.tap == "write" and inside(item, x, y, m) then return true end
  end
  return false
end

--- Seconds to wait after a pen-up for another stroke of the same group.
function P.wait(strokes, items)
  local g = P.classify(strokes)
  if g.kind == "none" then return TH.wait.tap end
  local bx, by = g.box.x + g.box.w / 2, g.box.y + g.box.h / 2
  if near_field(items, bx, by) or near_field(items, g.x, g.y) then return TH.wait.write end
  if g.kind == "tap" or g.kind == "hold" then return TH.wait.tap end
  return TH.wait.mark
end

--- Whether a stroke that starts at (x, y) belongs to the group `strokes`.
function P.joins(strokes, x, y)
  if not (num(x) and num(y)) then return false end
  local bx, by, bw, bh = P.bounds(strokes)
  if not bx then return false end
  local r = TH.group.reach * MM
  return x >= bx - r and x <= bx + bw + r and y >= by - r and y <= by + bh + r
end

--- Distance from (px, py) to the segment a-b.
local function to_segment(px, py, a, b)
  local dx, dy = b.x - a.x, b.y - a.y
  local len2 = dx * dx + dy * dy
  local t = 0
  if len2 > 0 then
    t = ((px - a.x) * dx + (py - a.y) * dy) / len2
    if t < 0 then t = 0 elseif t > 1 then t = 1 end
  end
  return dist(px, py, a.x + t * dx, a.y + t * dy)
end

local function touches(stroke, x, y, r)
  local pts = clean(stroke)
  if #pts == 1 then return dist(pts[1].x, pts[1].y, x, y) <= r end
  for i = 2, #pts do
    if to_segment(x, y, pts[i - 1], pts[i]) <= r then return true end
  end
  return false
end

--- The strokes an eraser at (x, y) leaves (a new list), and how many it
--- took. `radius` in pixels defaults to THRESHOLDS.erase.radius.
function P.erase(strokes, x, y, radius)
  local kept, taken = {}, 0
  if type(strokes) ~= "table" then return kept, 0 end
  if not (num(x) and num(y)) then
    for i, s in ipairs(strokes) do kept[i] = s end
    return kept, 0
  end
  local r = num(radius) and radius or TH.erase.radius * MM
  for _, s in ipairs(strokes) do
    if touches(s, x, y, r) then taken = taken + 1 else kept[#kept + 1] = s end
  end
  return kept, taken
end

--- The strokes a scribble over `box` ({ x =, y =, w =, h = }, the
--- scribble's box) leaves (a new list), and how many it took: a stroke goes
--- when THRESHOLDS.scrub.cover of its points lie in the box, grown by
--- THRESHOLDS.scrub.reach, as a word crossed out on paper.
function P.scrub(strokes, box)
  local kept, taken = {}, 0
  if type(strokes) ~= "table" then return kept, 0 end
  local ok = type(box) == "table" and num(box.x) and num(box.y) and num(box.w) and num(box.h)
  if not ok then
    for i, s in ipairs(strokes) do kept[i] = s end
    return kept, 0
  end
  local r = TH.scrub.reach * MM
  local x0, y0, x1, y1 = box.x - r, box.y - r, box.x + box.w + r, box.y + box.h + r
  for _, s in ipairs(strokes) do
    local pts = clean(s)
    local inn = 0
    for _, p in ipairs(pts) do
      if p.x >= x0 and p.x <= x1 and p.y >= y0 and p.y <= y1 then inn = inn + 1 end
    end
    if #pts > 0 and inn >= TH.scrub.cover * #pts then taken = taken + 1 else kept[#kept + 1] = s end
  end
  return kept, taken
end

P.MM = MM

return P
