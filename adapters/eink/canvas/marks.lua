--[[
Claude's marks on the user's handwriting (plan §15, phase P6): underline,
wavy underline, circle, box, strike, brush-over, caret, tick, cross, margin
bracket, and an arrow to a short note in free space. Marks are hand-drawn
shapes (adapters/eink/hand.lua) over or around the user's ink. They are not
OpenUI components and never part of the user's ink: a card keeps them in its
own list (page.marks), so they can be removed without touching the ink.

  local marks = require("eink.canvas.marks")
  marks.parse_line(line)              -- one line of the openui-marks wire format:
                                      -- a spec, or nil and why
  marks.resolve(spec, map)            -- a mark (no id yet) for a spec, against the
                                      -- card's ink map (eink.inkmap), or nil and why
  marks.place_note(mark, o)           -- a note's free place (eink.canvas.place free)
  marks.add(list, mark, card_id)      -- stores it with a new id ("m1", ...), or nil, why
  marks.remove(list, ids)             -- removes Claude's marks by id; how many went
  marks.item(mark)                    -- what is drawn: a paint item { id, x, y, w, h,
                                      -- ops } for koreader.paint draw, and its paint box
  marks.hit(list, x, y, tol)          -- the ids of the marks drawn within tol of (x, y)
  marks.orphans(list, map)            -- the ids of marks whose ink is all gone
  marks.encode(list), marks.decode(v) -- the page file's "marks" (JSON-ready / checked)
  marks.report(list)                  -- the list the tablet reports to the bridge
  marks.som_labels(map, o)            -- where the ids go on a set-of-mark image

The wire format "openui-marks" (the bridge's annotate tool and the fenced
block the bridge's Claude writes) is one JSON object per line:

  {"kind": "underline", "target": "w3"}
  {"kind": "circle", "target": "w5-w6"}
  {"kind": "note", "target": "w2", "text": "The"}     -- an arrow to a note
  {"kind": "caret", "target": "w4", "side": "before"}
  {"kind": "bracket", "target": "l2", "side": "left"}
  {"remove": ["m3"]}   or   {"remove": "m3"}           -- Claude's marks only
  {"clear": true}                                      -- all of Claude's marks

A target is a word id ("w3"), a line id ("l2"), a run of words in reading
order ("w3-w6"), a list of those (["w1", "w4"]), or "card" (all the writing).
Ids are the ink map's (eink.inkmap), the ones Claude saw on the set-of-mark
image; the tablet keeps the map it sent, so an id means what Claude saw.

Rules (plan §15, D18): a mark is drawn over or around the user's ink but
never changes it; Claude's text (a note) never goes on the user's writing,
only in free space beside it; marks are black, thin (PEN) and grey-free, so
A2 and DU frames show them as drawn.

Coordinates are card-local (0, 0 at the card's layout box top left), so a
mark moves with its card. A mark keeps the boxes of its target as they were
when it was made, so it does not depend on stroke indices, which change when
the user erases.

Pure Lua 5.1 / LuaJIT / 5.4+: no globals, no host calls. Model output is
untrusted: bad lines, kinds, targets and numbers give nil and a message,
never an error.
]]

local hand = require("eink.hand")
local bleed = require("eink.bleed")
local T = require("eink.tokens")
local G = require("eink.canvas.geom")
local P = require("eink.canvas.place")
local inkmap = require("eink.inkmap")
local openui = require("openui")

local json, js = openui.json, openui.js

local floor, ceil, max, min, abs, sqrt = math.floor, math.ceil, math.max, math.min, math.abs, math.sqrt

local M = {}

--- The mark kinds, in the order the prompt lists them.
M.KINDS = { "underline", "wave", "circle", "box", "strike", "brush", "caret", "tick", "cross", "bracket", "note" }

--- Other names a model may use for a kind.
M.ALIASES = {
  ["wavy"] = "wave", ["wavy-underline"] = "wave", ["wavy_underline"] = "wave", ["squiggle"] = "wave",
  ["ring"] = "circle", ["oval"] = "circle", ["rect"] = "box", ["rectangle"] = "box",
  ["strikethrough"] = "strike", ["strike-through"] = "strike", ["line-through"] = "strike",
  ["brush-over"] = "brush", ["hatch"] = "brush", ["scribble"] = "brush",
  ["insert"] = "caret", ["check"] = "tick", ["checkmark"] = "tick", ["x"] = "cross",
  ["margin-bracket"] = "bracket", ["margin"] = "bracket", ["arrow"] = "note", ["comment"] = "note",
}

M.LIMITS = {
  marks = 64,        -- Claude's marks on one card (plan §15 LIMITS.marks)
  text = 80,         -- characters of a note (plan §15 NOTE_MAX_CHARS)
  line_bytes = 2000, -- bytes of one wire-format line
  targets = 64,      -- ids in one target list
  id = 16,           -- bytes of a mark id
}

M.PEN = T.pen.fine           -- px: marks are thin (plan §15), so they read as Claude's pen
M.STYLE = "mark"             -- hand-drawn style (tokens rough.mark)
M.GAP = 6                    -- px between the ink and an underline, tick, caret, bracket
M.PAD = 10                   -- px a circle or box keeps round the ink
M.WAVE_AMP = 5               -- px: a wavy underline's height
M.STRIKE_AT = 0.55           -- share of a box's height where a strike crosses it
M.BRUSH_GAP = 4 * T.pen.fine -- px between brush strokes (rough.js hachure gap = 4 x pen)
M.CARET = { min = 18, max = 40, share = 0.45 } -- px, and share of the word's height
M.TICK = { min = 28, max = 56 }                -- px: a tick's or a cross's square
M.BRACKET = { serif = 14, away = 12 }          -- px: the serifs, and the gap to the ink
M.NOTE = { w = 420, role = "prose", gap = 16, lines = 3, ellipsis = "..." }
M.ARROW = { head = 16, spread = 0.45, bow = 0.18, gap = 8 } -- px, radians, share, px
M.HIT_TOL = 12               -- px: an eraser this near a mark's stroke removes it
M.SOM = { gap = 4 }          -- px between a set-of-mark id and its word

local KIND_SET = {}
for _, k in ipairs(M.KINDS) do KIND_SET[k] = true end

-- Kinds drawn along each line of the target (a run over two lines gets two underlines).
local PER_LINE = { underline = true, wave = true, strike = true, brush = true }

local function finite(v) return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge end

local function str(v, max_len)
  if type(v) ~= "string" then return nil end
  if max_len and #v > max_len then return nil end
  return v
end

--- The canonical kind for a name, or nil.
function M.kind(name)
  if type(name) ~= "string" then return nil end
  local k = name:lower():gsub("^%s+", ""):gsub("%s+$", ""):gsub("_", "-")
  if KIND_SET[k] then return k end
  return M.ALIASES[k]
end

-- Cuts text to at most n characters (UTF-8 aware), with an ellipsis when cut.
local function utf8_cut(s, n)
  local count, i = 0, 1
  while i <= #s do
    count = count + 1
    if count > n then return s:sub(1, i - 1), true end
    local c = s:byte(i)
    i = i + (c >= 240 and 4 or c >= 224 and 3 or c >= 192 and 2 or 1)
  end
  return s, false
end

-- Plain value of a decoded JSON value (js.object -> table with keys, js.array -> list).
local function get(o, k)
  if js.is_object(o) then return js.get(o, k) end
  if type(o) == "table" then return o[k] end
  return nil
end

local function list_of(v)
  if js.is_array(v) then return v end
  if type(v) == "table" and not js.is_object(v) and v ~= json.null then return v end
  return nil
end

-- A list of id strings from a string or an array, or nil.
local function ids_of(v, cap)
  if type(v) == "string" then return { v } end
  local l = list_of(v)
  if not l then return nil end
  local out = {}
  for i = 1, min(#l, cap or M.LIMITS.targets) do
    if type(l[i]) == "string" then out[#out + 1] = l[i] end
  end
  return out
end

--- One line of the wire format. Returns a spec:
---   { kind =, target =, text =, side =, id = }   a mark to draw
---   { remove = { ids } }                         Claude's marks to remove
---   { clear = true }                             all of Claude's marks
--- or nil and why. A blank line gives nil and nil.
function M.parse_line(line)
  if type(line) ~= "string" then return nil, "not text" end
  local s = line:gsub("^%s+", ""):gsub("%s+$", "")
  if s == "" or s:sub(1, 3) == "```" then return nil, nil end
  if #s > M.LIMITS.line_bytes then return nil, "the line is longer than " .. M.LIMITS.line_bytes .. " bytes" end
  local v, err = json.decode(s)
  if not js.is_object(v) then return nil, "not a JSON object" .. (err and (": " .. tostring(err)) or "") end
  if get(v, "clear") == true then return { clear = true } end
  local rm = get(v, "remove")
  if rm ~= nil then
    local ids = ids_of(rm, M.LIMITS.marks)
    if not ids or #ids == 0 then return nil, "remove must be a mark id or a list of mark ids" end
    return { remove = ids }
  end
  local raw = get(v, "kind")
  local kind = M.kind(raw)
  if not kind then return nil, "unknown kind " .. (type(raw) == "string" and ('"' .. raw:sub(1, 40) .. '"') or "(none)") end
  local target = get(v, "target")
  if target == nil then target = "card" end
  local t = ids_of(target, M.LIMITS.targets)
  if not t or #t == 0 then return nil, "target must be an id such as \"w3\", \"l2\", \"w3-w5\", a list of them, or \"card\"" end
  local spec = { kind = kind, target = t }
  local side = get(v, "side")
  if type(side) == "string" then spec.side = side:lower() end
  local text = get(v, "text")
  if text == nil then text = get(v, "note") end
  if kind == "note" then
    if type(text) ~= "string" or text:gsub("%s+", "") == "" then return nil, "a note needs text" end
    local cut
    spec.text, cut = utf8_cut((text:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")), M.LIMITS.text)
    if cut then spec.cut = true end
  end
  local id = str(get(v, "id"), M.LIMITS.id)
  if id and id:match("^[%w%-_]+$") then spec.id = id end
  return spec
end

--- Every line of a wire-format text: specs, and { line =, why = } for each bad line.
function M.parse(text)
  local specs, bad = {}, {}
  if type(text) ~= "string" then return specs, bad end
  local n = 0
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    n = n + 1
    local spec, why = M.parse_line(line)
    if spec then specs[#specs + 1] = spec elseif why then bad[#bad + 1] = { line = n, why = why } end
  end
  return specs, bad
end

-- Targets ------------------------------------------------------------------------------------

local function rect_union(a, b)
  if not a then return b and { x = b.x, y = b.y, w = b.w, h = b.h } or nil end
  if not b then return a end
  local x0, y0 = min(a.x, b.x), min(a.y, b.y)
  local x1, y1 = max(a.x + a.w, b.x + b.w), max(a.y + a.h, b.y + b.h)
  return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end

--- The words of the map a target names (in reading order, no repeats), or nil and why.
function M.words(map, target)
  if type(map) ~= "table" or type(map.words) ~= "table" or #map.words == 0 then
    return nil, "the card has no handwriting to mark"
  end
  local index = {}
  for i, W in ipairs(map.words) do index[W.id] = i end
  local picked = {}
  local function pick(i) picked[i] = true end
  for _, id in ipairs(type(target) == "table" and target or { target }) do
    id = type(id) == "string" and id:gsub("%s+", "") or ""
    if id == "card" or id == "all" then
      for i = 1, #map.words do pick(i) end
    elseif index[id] then
      pick(index[id])
    elseif id:match("^l%d+$") then
      local L = inkmap.line(map, id)
      if not L then return nil, "no line " .. id .. " on this card" end
      for _, wid in ipairs(L.words or {}) do
        if index[wid] then pick(index[wid]) end
      end
    else
      local a, b = id:match("^(w%d+)%-(w%d+)$")
      if not a then a, b = id:match("^(w%d+)%.%.(w%d+)$") end
      if a and index[a] and index[b] then
        local i, j = index[a], index[b]
        if i > j then i, j = j, i end
        for k = i, j do pick(k) end
      else
        return nil, "no word or line " .. id:sub(1, 20) .. " on this card"
      end
    end
  end
  local words = {}
  for i = 1, #map.words do
    if picked[i] then words[#words + 1] = map.words[i] end
  end
  if #words == 0 then return nil, "the target names no handwriting" end
  return words
end

local function round_rect(r)
  local x0, y0 = floor(r.x), floor(r.y)
  return { x = x0, y = y0, w = ceil(r.x + r.w) - x0, h = ceil(r.y + r.h) - y0 }
end

--- A mark for spec (parse_line) on a card whose ink map is `map`: { kind,
--- target, box, boxes (one per line of the target), side, text }, without
--- an id; or nil and why.
function M.resolve(spec, map)
  if type(spec) ~= "table" or not KIND_SET[spec.kind or ""] then return nil, "not a mark" end
  local words, why = M.words(map, spec.target)
  if not words then return nil, why end
  local box, by_line, order = nil, {}, {}
  for _, W in ipairs(words) do
    local b = W.box
    if type(b) == "table" and finite(b.x) and finite(b.y) and finite(b.w) and finite(b.h) then
      box = rect_union(box, b)
      local key = W.line or "?"
      if not by_line[key] then order[#order + 1] = key end
      by_line[key] = rect_union(by_line[key], b)
    end
  end
  if not box then return nil, "the target's handwriting has no size" end
  local boxes = {}
  for i, key in ipairs(order) do boxes[i] = round_rect(by_line[key]) end
  local side = spec.side
  if spec.kind == "caret" then side = side == "after" and "after" or "before"
  elseif spec.kind == "bracket" then side = side == "right" and "right" or "left"
  else side = nil end
  local t = spec.target
  local mark = { kind = spec.kind, target = type(t) == "table" and table.concat(t, ",") or tostring(t),
    box = round_rect(box), boxes = boxes, side = side, text = spec.text, by = "claude" }
  return mark
end

-- Notes --------------------------------------------------------------------------------------

-- Greedy word wrap of `text` into lines no wider than w, by measure(text).
local function wrap(text, w, measure)
  local lines, cur = {}, nil
  for word in text:gmatch("%S+") do
    local try = cur and (cur .. " " .. word) or word
    if cur and measure(try) > w then
      lines[#lines + 1] = cur
      cur = word
    else
      cur = try
    end
  end
  if cur then lines[#lines + 1] = cur end
  return lines
end

--- Places mark's note (kind "note") in free space near its target, never on
--- the user's writing: o = {
---   measure = function(text) -> px,  line_height = px,
---   scene =, card = (the card, for canvas coordinates; optional),
---   blocked = { card-local rects to keep clear of: ink words, components },
---   view = canvas rect (optional; inside it when there is room),
--- }. Sets mark.note = { x, y, w, h, lines, lh } (card-local) and returns it.
--- Without a scene, the note goes right of the target (tests, a lone card).
function M.place_note(mark, o)
  o = type(o) == "table" and o or {}
  if type(mark) ~= "table" or mark.kind ~= "note" or type(mark.text) ~= "string" then return nil end
  local measure = type(o.measure) == "function" and o.measure or function(s) return #s * 20 end
  local lh = finite(o.line_height) and o.line_height or 60
  local lines = wrap(mark.text, M.NOTE.w, function(s)
    local ok, w = pcall(measure, s)
    return (ok and finite(w)) and w or #s * 20
  end)
  if #lines > M.NOTE.lines then
    local keep = {}
    for i = 1, M.NOTE.lines do keep[i] = lines[i] end
    keep[M.NOTE.lines] = keep[M.NOTE.lines] .. M.NOTE.ellipsis
    lines = keep
  end
  local w = 0
  for _, s in ipairs(lines) do
    local ok, sw = pcall(measure, s)
    w = max(w, (ok and finite(sw)) and sw or #s * 20)
  end
  w, lh = ceil(min(w, M.NOTE.w + 200)), ceil(lh)
  local h = lh * #lines
  local b = mark.box
  local gap = M.NOTE.gap
  local c = type(o.card) == "table" and o.card or { x = 0, y = 0 }
  local cx0, cy0 = G.num(c.x) or 0, G.num(c.y) or 0
  -- Keep clear of the writing and the card's parts, with the bleed of the
  -- text and of the marks already there.
  local also = {}
  for _, r in ipairs(type(o.blocked) == "table" and o.blocked or {}) do
    if type(r) == "table" and finite(r.x) and finite(r.y) and finite(r.w) and finite(r.h) then
      also[#also + 1] = { x = r.x + cx0, y = r.y + cy0, w = r.w, h = r.h }
    end
  end
  local tb = bleed.of("text", { size = lh })
  local pw, ph = w + tb.l + tb.r, h + tb.t + tb.b
  -- Target: right of the target, level with it.
  local tx = cx0 + b.x + b.w + gap + M.ARROW.head * 3 + pw / 2
  local ty = cy0 + b.y + b.h / 2
  local x, y
  if type(o.scene) == "table" and o.scene.index then
    local skip = {}
    if c.id then skip[c.id] = true end
    x, y = P.free(o.scene, pw, ph, tx, ty, { gap = gap, skip = skip, also = also, view = o.view })
  else
    x, y = tx - pw / 2, ty - ph / 2
    for _, r in ipairs(also) do
      if G.overlaps({ x = x, y = y, w = pw, h = ph }, r, gap) then y = max(y, r.y + r.h + gap) end
    end
  end
  mark.note = { x = floor(x + tb.l - cx0 + 0.5), y = floor(y + tb.t - cy0 + 0.5), w = w, h = h, lines = lines, lh = lh }
  return mark.note
end

-- The list ------------------------------------------------------------------------------------

--- Stores `mark` in `list` (a card's page.marks) with a new id and a seed
--- for its strokes. Returns the mark, or nil and why (the list is full).
function M.add(list, mark, card_id)
  if type(list) ~= "table" or type(mark) ~= "table" then return nil, "no mark" end
  if #list >= M.LIMITS.marks then return nil, "the card has " .. M.LIMITS.marks .. " marks already" end
  local top = 0
  for _, m in ipairs(list) do
    local n = type(m) == "table" and type(m.id) == "string" and tonumber(m.id:match("^m(%d+)$")) or nil
    if n and n > top then top = n end
  end
  top = max(top, tonumber(list.next) or 0)
  mark.id = "m" .. (top + 1)
  list.next = top + 1
  mark.seed = hand.seed("mark/" .. tostring(card_id or "") .. "/" .. mark.id)
  list[#list + 1] = mark
  return mark
end

--- Removes Claude's marks whose ids are in `ids` (a list); "*" or nil with
--- clear removes all. Never touches anything else. Returns how many went.
function M.remove(list, ids)
  if type(list) ~= "table" then return 0 end
  local set, all = {}, false
  for _, id in ipairs(type(ids) == "table" and ids or {}) do
    if id == "*" then all = true else set[id] = true end
  end
  local kept, gone = {}, 0
  for _, m in ipairs(list) do
    if type(m) == "table" and m.by == "claude" and (all or set[m.id]) then gone = gone + 1 else kept[#kept + 1] = m end
  end
  for i = 1, #list do list[i] = kept[i] end
  return gone
end

-- Drawing --------------------------------------------------------------------------------------

local function st() return T.style(M.STYLE) end

-- Appends the polylines of a hand shape as stroke ops.
local function add(ops, polys, seed, pen)
  for i, pts in ipairs(polys) do
    if type(pts) == "table" and #pts >= 4 then
      ops[#ops + 1] = { op = "stroke", pts = pts, pen = pen or M.PEN, taper = true,
        phase = ((seed + (i - 1) * 9000) % 62832) / 10000 }
    end
  end
end

-- A curved arrow from (x1, y1) to (x2, y2) with a two-stroke head at the end.
local function arrow(x1, y1, x2, y2, seed)
  local rnd = hand.rng(seed)
  local dx, dy = x2 - x1, y2 - y1
  local len = sqrt(dx * dx + dy * dy)
  if len < 1 then return {} end
  local nx, ny = -dy / len, dx / len
  local bow = (rnd() < 0.5 and -1 or 1) * M.ARROW.bow * len * (0.7 + 0.3 * rnd())
  local cx, cy = (x1 + x2) / 2 + nx * bow, (y1 + y2) / 2 + ny * bow
  local pts = {}
  local n = max(8, floor(len / 6))
  for i = 0, n do
    local t = i / n
    local u = 1 - t
    pts[#pts + 1] = u * u * x1 + 2 * u * t * cx + t * t * x2
    pts[#pts + 1] = u * u * y1 + 2 * u * t * cy + t * t * y2
  end
  -- The head follows the curve's end direction.
  local ex, ey = x2 - cx, y2 - cy
  local el = sqrt(ex * ex + ey * ey)
  if el < 1 then ex, ey, el = dx, dy, len end
  ex, ey = ex / el, ey / el
  local hl = M.ARROW.head
  local out = { pts }
  for _, s in ipairs({ -1, 1 }) do
    local a = M.ARROW.spread * s
    local hx = -(ex * math.cos(a) - ey * math.sin(a))
    local hy = -(ex * math.sin(a) + ey * math.cos(a))
    local seg = hand.line(x2, y2, x2 + hx * hl, y2 + hy * hl, st(), seed + 17 * (s + 2))
    for _, p in ipairs(seg) do out[#out + 1] = p end
  end
  return out
end

-- The point on rect r's edge nearest to (px, py), pulled out by `out` px.
local function edge_point(r, px, py, out)
  local cx, cy = r.x + r.w / 2, r.y + r.h / 2
  local dx, dy = px - cx, py - cy
  if dx == 0 and dy == 0 then return r.x - out, cy end
  local sx = dx ~= 0 and (r.w / 2 + out) / abs(dx) or math.huge
  local sy = dy ~= 0 and (r.h / 2 + out) / abs(dy) or math.huge
  local s = min(sx, sy)
  return cx + dx * s, cy + dy * s
end

--- What mark m looks like: a paint item { id, x, y, w, h, ops } (card-local;
--- x, y, w, h is its paint box: every pixel it draws, nib included), or nil.
function M.item(m)
  if type(m) ~= "table" or not KIND_SET[m.kind or ""] or type(m.box) ~= "table" then return nil end
  local b = m.box
  if not (finite(b.x) and finite(b.y) and finite(b.w) and finite(b.h)) then return nil end
  local seed = finite(m.seed) and floor(m.seed) or hand.seed("mark/" .. tostring(m.id))
  local ops = {}
  local k = m.kind
  local boxes = type(m.boxes) == "table" and #m.boxes > 0 and m.boxes or { b }
  if PER_LINE[k] then
    for i, r in ipairs(boxes) do
      local s = seed + i * 101
      if k == "underline" then
        local y = r.y + r.h + M.GAP
        add(ops, hand.line(r.x - 2, y, r.x + r.w + 2, y, st(), s), s)
      elseif k == "wave" then
        add(ops, { hand.wave(r.x, r.y + r.h + M.GAP + M.WAVE_AMP, r.w, M.WAVE_AMP, s) }, s)
      elseif k == "strike" then
        local y = r.y + r.h * M.STRIKE_AT
        add(ops, hand.line(r.x - 4, y, r.x + r.w + 4, y + 2, st(), s), s)
      elseif k == "brush" then
        add(ops, hand.hatch(r.x - 2, r.y - 2, r.w + 4, r.h + 4, M.BRUSH_GAP, T.hatch.angle, st(), s), s)
      end
    end
  elseif k == "circle" then
    add(ops, hand.ellipse(b.x + b.w / 2, b.y + b.h / 2, b.w / 2 + M.PAD, b.h / 2 + M.PAD, st(), seed), seed)
  elseif k == "box" then
    add(ops, hand.box(b.x - M.PAD, b.y - M.PAD, b.w + 2 * M.PAD, b.h + 2 * M.PAD, st(), seed), seed)
  elseif k == "caret" then
    local s = max(M.CARET.min, min(M.CARET.max, b.h * M.CARET.share))
    local x = m.side == "after" and (b.x + b.w + M.GAP) or (b.x - M.GAP)
    local y = b.y + b.h
    add(ops, hand.line(x - s / 2, y + s * 0.8, x, y - s * 0.1, st(), seed), seed)
    add(ops, hand.line(x, y - s * 0.1, x + s / 2, y + s * 0.8, st(), seed + 7), seed + 7)
  elseif k == "tick" or k == "cross" then
    local s = max(M.TICK.min, min(M.TICK.max, b.h))
    local x, y = b.x + b.w + M.GAP * 2, b.y + (b.h - s) / 2
    if k == "tick" then add(ops, hand.tick(x, y, s, st(), seed), seed)
    else add(ops, hand.cross(x, y, s, st(), seed), seed) end
  elseif k == "bracket" then
    local sf, away = M.BRACKET.serif, M.BRACKET.away
    local y0, y1 = b.y - 2, b.y + b.h + 2
    if m.side == "right" then
      local x = b.x + b.w + away + sf
      add(ops, hand.line(x - sf, y0, x, y0, st(), seed), seed)
      add(ops, hand.line(x, y0, x, y1, st(), seed + 3), seed + 3)
      add(ops, hand.line(x, y1, x - sf, y1, st(), seed + 5), seed + 5)
    else
      local x = b.x - away - sf
      add(ops, hand.line(x + sf, y0, x, y0, st(), seed), seed)
      add(ops, hand.line(x, y0, x, y1, st(), seed + 3), seed + 3)
      add(ops, hand.line(x, y1, x + sf, y1, st(), seed + 5), seed + 5)
    end
  elseif k == "note" then
    local n = m.note
    if type(n) == "table" and finite(n.x) and finite(n.y) and type(n.lines) == "table" then
      for i, line in ipairs(n.lines) do
        if type(line) == "string" then
          ops[#ops + 1] = { op = "text", text = line, x = n.x, y = n.y + (i - 1) * (n.lh or 60), role = M.NOTE.role }
        end
      end
      local nb = { x = n.x, y = n.y, w = n.w or 0, h = n.h or 0 }
      local tx, ty = b.x + b.w / 2, b.y + b.h / 2
      local ax, ay = edge_point(nb, tx, ty, M.ARROW.gap)
      local hx, hy = edge_point(b, ax, ay, M.ARROW.gap)
      add(ops, arrow(ax, ay, hx, hy, seed), seed)
    else
      -- No place for the note: only a ring round the target, so the mark still shows.
      add(ops, hand.ellipse(b.x + b.w / 2, b.y + b.h / 2, b.w / 2 + M.PAD, b.h / 2 + M.PAD, st(), seed), seed)
    end
  end
  if #ops == 0 then return nil end
  -- The paint box: every point, plus the nib's reach; text gets its bleed.
  local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
  local reach = bleed.nib(M.PEN, true)
  for _, op in ipairs(ops) do
    if op.op == "stroke" then
      local pts = op.pts
      for i = 1, #pts - 1, 2 do
        local x, y = pts[i], pts[i + 1]
        if x - reach < x0 then x0 = x - reach end
        if x + reach > x1 then x1 = x + reach end
        if y - reach < y0 then y0 = y - reach end
        if y + reach > y1 then y1 = y + reach end
      end
    end
  end
  if k == "note" and type(m.note) == "table" and finite(m.note.w) then
    local n = m.note
    local tb = bleed.of("text", { size = n.lh or 60 })
    x0, y0 = min(x0, n.x - tb.l), min(y0, n.y - tb.t)
    x1, y1 = max(x1, n.x + n.w + tb.r), max(y1, n.y + n.h + tb.b)
  end
  local px, py = floor(x0), floor(y0)
  return { id = "mark:" .. tostring(m.id), mark = m.id, x = px, y = py, w = ceil(x1) - px, h = ceil(y1) - py, ops = ops }
end

--- The paint box of mark m (card-local), or nil.
function M.paint_box(m)
  local it = M.item(m)
  return it and { x = it.x, y = it.y, w = it.w, h = it.h } or nil
end

--- The paint items of every mark in `list`.
function M.items(list)
  local out = {}
  for _, m in ipairs(type(list) == "table" and list or {}) do
    local ok, it = pcall(M.item, m)
    if ok and it then out[#out + 1] = it end
  end
  return out
end

-- Distance from (px, py) to the segment (ax, ay)-(bx, by).
local function seg_dist(px, py, ax, ay, bx, by)
  local dx, dy = bx - ax, by - ay
  local l2 = dx * dx + dy * dy
  local t = l2 > 0 and ((px - ax) * dx + (py - ay) * dy) / l2 or 0
  t = max(0, min(1, t))
  local x, y = ax + t * dx - px, ay + t * dy - py
  return sqrt(x * x + y * y)
end

--- The ids of Claude's marks drawn within `tol` (HIT_TOL) of card-local
--- point (x, y): near one of its strokes, or on a note's text.
function M.hit(list, x, y, tol)
  tol = finite(tol) and tol or M.HIT_TOL
  local out = {}
  if not (finite(x) and finite(y)) then return out end
  for _, m in ipairs(type(list) == "table" and list or {}) do
    if type(m) == "table" and m.by == "claude" then
      local ok, it = pcall(M.item, m)
      if ok and it and x >= it.x - tol and x <= it.x + it.w + tol and y >= it.y - tol and y <= it.y + it.h + tol then
        local hit = false
        for _, op in ipairs(it.ops) do
          if op.op == "stroke" then
            local pts = op.pts
            for i = 1, #pts - 3, 2 do
              if seg_dist(x, y, pts[i], pts[i + 1], pts[i + 2], pts[i + 3]) <= tol + (op.pen or M.PEN) / 2 then
                hit = true
                break
              end
            end
          elseif op.op == "text" and type(m.note) == "table" then
            local n = m.note
            if x >= n.x - tol and x <= n.x + n.w + tol and y >= n.y - tol and y <= n.y + n.h + tol then hit = true end
          end
          if hit then break end
        end
        if hit then out[#out + 1] = m.id end
      end
    end
  end
  return out
end

--- The ids of marks whose target's handwriting is all gone: no word of `map`
--- (the card's ink map now) overlaps any of its boxes (plan §15).
function M.orphans(list, map)
  local out = {}
  local words = type(map) == "table" and type(map.words) == "table" and map.words or {}
  for _, m in ipairs(type(list) == "table" and list or {}) do
    if type(m) ~= "table" then m = {} end
    local any = false
    for _, r in ipairs(type(m.boxes) == "table" and #m.boxes > 0 and m.boxes or { m.box }) do
      for _, W in ipairs(words) do
        if type(r) == "table" and G.overlaps(r, W.box, 0) then any = true break end
      end
      if any then break end
    end
    if not any then out[#out + 1] = m.id end
  end
  return out
end

-- Files and reports ------------------------------------------------------------------------------

local function rect_out(r)
  if type(r) ~= "table" or not (finite(r.x) and finite(r.y) and finite(r.w) and finite(r.h)) then return nil end
  return { x = floor(r.x + 0.5), y = floor(r.y + 0.5), w = floor(r.w + 0.5), h = floor(r.h + 0.5) }
end

local function rect_in(v)
  local x, y, w, h = get(v, "x"), get(v, "y"), get(v, "w"), get(v, "h")
  if not (finite(x) and finite(y) and finite(w) and finite(h)) or w < 0 or h < 0 then return nil end
  if abs(x) > G.MAX_COORD or abs(y) > G.MAX_COORD or w > G.MAX_COORD or h > G.MAX_COORD then return nil end
  return { x = x, y = y, w = w, h = h }
end

--- The marks as the page file keeps them (JSON-ready; plain tables in a js.array).
function M.encode(list)
  local out = js.array({})
  for _, m in ipairs(type(list) == "table" and list or {}) do
    if #out >= M.LIMITS.marks then break end
    local box = rect_out(m.box)
    if box and KIND_SET[m.kind or ""] and type(m.id) == "string" then
      local boxes = js.array({})
      for _, r in ipairs(type(m.boxes) == "table" and m.boxes or {}) do
        local rr = rect_out(r)
        if rr then boxes[#boxes + 1] = rr end
      end
      local e = { id = m.id, kind = m.kind, by = m.by or "claude", target = m.target, box = box, boxes = boxes,
        side = m.side, seed = finite(m.seed) and floor(m.seed) or nil }
      if m.kind == "note" and type(m.text) == "string" then
        e.text = m.text
        local n = m.note
        if type(n) == "table" and rect_out(n) and type(n.lines) == "table" then
          local lines = js.array({})
          for _, s in ipairs(n.lines) do if type(s) == "string" then lines[#lines + 1] = s end end
          e.note = { x = floor(n.x), y = floor(n.y), w = floor(n.w), h = floor(n.h), lh = floor(n.lh or 60), lines = lines }
        end
      end
      out[#out + 1] = e
    end
  end
  return out
end

--- The marks of a page file (decoded JSON), checked; bad entries are dropped.
function M.decode(v)
  local out = {}
  local l = list_of(v)
  if not l then return out end
  local top = 0
  for i = 1, min(#l, M.LIMITS.marks) do
    local e = l[i]
    local id = str(get(e, "id"), M.LIMITS.id)
    local kind = M.kind(get(e, "kind"))
    local box = rect_in(get(e, "box"))
    if id and kind and box then
      local m = { id = id, kind = kind, box = box, by = get(e, "by") == "claude" and "claude" or "claude",
        target = str(get(e, "target"), 400), side = str(get(e, "side"), 10), boxes = {} }
      local seed = get(e, "seed")
      if finite(seed) then m.seed = floor(seed) end
      for _, r in ipairs(list_of(get(e, "boxes")) or {}) do
        local rr = rect_in(r)
        if rr and #m.boxes < M.LIMITS.targets then m.boxes[#m.boxes + 1] = rr end
      end
      if kind == "note" then
        local text = str(get(e, "text"), 4 * M.LIMITS.text)
        if text then m.text = utf8_cut(text, M.LIMITS.text) end
        local n = get(e, "note")
        local nr = rect_in(n)
        if nr then
          local lh = get(n, "lh")
          nr.lh = finite(lh) and lh > 0 and lh or 60
          nr.lines = {}
          for _, s in ipairs(list_of(get(n, "lines")) or {}) do
            if type(s) == "string" and #nr.lines < M.NOTE.lines then nr.lines[#nr.lines + 1] = utf8_cut(s, M.LIMITS.text) end
          end
          m.note = nr
        end
      end
      local n = tonumber(id:match("^m(%d+)$"))
      if n and n > top then top = n end
      out[#out + 1] = m
    end
  end
  out.next = top
  return out
end

--- What the tablet reports of a card's marks: { id, kind, target, box, text }.
function M.report(list)
  local out = js.array({})
  for _, m in ipairs(type(list) == "table" and list or {}) do
    if type(m) ~= "table" then m = {} end
    local box = M.paint_box(m) or rect_out(m.box)
    out[#out + 1] = { id = m.id, kind = m.kind, target = m.target, box = rect_out(box), text = m.text }
  end
  return out
end

-- Set-of-mark ids -------------------------------------------------------------------------------

--- Where each word's id goes on a set-of-mark image (plan §15 P0): small and
--- grey, above and to the left of its word, else left of it, else above and
--- to the right, never over the ink. o = { measure = function(text) -> px,
--- height = px (the id's line height), words = true, lines = false }.
--- Returns { { id, x, y, w, h }, ... } (card-local; x, y the text's top left).
function M.som_labels(map, o)
  o = type(o) == "table" and o or {}
  local out = {}
  if type(map) ~= "table" or type(map.words) ~= "table" then return out end
  local measure = type(o.measure) == "function" and o.measure or function(s) return #s * 12 end
  local h = finite(o.height) and o.height or 24
  local g = M.SOM.gap
  local ink = {}
  for _, W in ipairs(map.words) do ink[#ink + 1] = W.box end
  local taken = {}
  local function free(r)
    for _, b in ipairs(ink) do if G.overlaps(r, b, 0) then return false end end
    for _, b in ipairs(taken) do if G.overlaps(r, b, 0) then return false end end
    return true
  end
  for _, W in ipairs(map.words) do
    local b = W.box
    if type(b) == "table" and finite(b.x) then
      local ok, tw = pcall(measure, W.id)
      local w = ceil((ok and finite(tw)) and tw or #W.id * 12)
      local spots = {
        { b.x - w / 2, b.y - h - g },   -- above, a little to the left
        { b.x - w - g, b.y },           -- left
        { b.x + b.w - w / 2, b.y - h - g }, -- above, right
        { b.x, b.y + b.h + g },         -- below
      }
      local pick
      for _, s in ipairs(spots) do
        local r = { x = floor(s[1]), y = floor(s[2]), w = w, h = h }
        if free(r) then pick = r break end
      end
      pick = pick or { x = floor(spots[1][1]), y = floor(spots[1][2]), w = w, h = h }
      taken[#taken + 1] = pick
      out[#out + 1] = { id = W.id, x = pick.x, y = pick.y, w = pick.w, h = pick.h }
    end
  end
  return out
end

--- The ink map entries as the bridge gets them: { id, line, box } per word
--- (card-local px, whole numbers), in reading order.
function M.map_list(map)
  local out = js.array({})
  if type(map) ~= "table" or type(map.words) ~= "table" then return out end
  for _, W in ipairs(map.words) do
    local b = rect_out(W.box)
    if b then out[#out + 1] = { id = W.id, line = W.line, box = b } end
  end
  return out
end

return M
