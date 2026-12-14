--[[
The only door to the Clay layout engine (the openui_clay C module: Clay,
third_party/clay, through clay_lua_bindings, third_party/clay_lua_bindings;
built by tools/clay/build.sh). Every value is checked here, in Lua, before it
reaches C, and nothing raises into the caller.

  local F = require("eink.clay")
  F.available()                  -- true, or false and why (the module is missing)
  local res, why = F.layout({ w = 1168, measure = fn }, function(D)
    D.open{ tag = 1, dir = "col", gap = 24, pad = { 24, 24, 24, 24 }, w = { "fixed", 1168 } }
      D.text({ tag = 2, w = { "grow" } }, "Some words", 1, 54, 70)
      D.leaf{ tag = 3, w = { "grow", 0, 500 }, h = { "fixed", 312 } }   -- no aspect ratios (see below)
    D.close()
  end)
  -- res.boxes[tag] = { x, y, w, h } (floats, layout origin 0, 0)
  -- res.lines[tag] = { { text, x, y, w, h }, ... } (the lines of the text in D.text)
  -- res.order = { tag, ... } in Clay's order (parents before children)

`measure(text, font_id)` returns the width and height of one word (or of one
space " ") in px; it runs inside pcall, and anything that is not a finite
number becomes 0. Clay caches it per word and font id across layouts
(RESET_AFTER).

Why this much checking (plan §3.5, P0 finding H5): these inputs crash the
whole process inside the C module, pcall or not, on LuaJIT and Lua 5.x:
  1. a builder method that raises between element() and open()/close()
     (a string width, a table padding): the half-built element segfaults at
     the next endLayout. Here every number and kind is checked before
     C.element() is called, and the builder calls run only with good values;
  2. one close() more than was opened: the facade counts its own depth and
     never closes more than it opened; after an error it closes what is
     still open;
  3. more than about 11,000 words in one text: LIMITS.words per layout;
  4. more than about 4,600 text elements in one layout: LIMITS.texts and
     LIMITS.elements;
  5. one word longer than about 31,000 bytes: words longer than
     LIMITS.word_bytes are split;
and programs with an aspect ratio made Clay's endLayout loop for ever (P0:
aspectRatio, a PERCENT height and a padding larger than the parent; P7
fuzzing: an aspect ratio on a leaf of FIT width and GROW height, with no
PERCENT anywhere). So the facade offers no aspect ratio at all (charts and
images get their height in Lua), PERCENT sizes only on floating overlays,
and paddings and gaps are whole numbers 0..255.

Clay's sizing loops also never end when a container must squeeze children
that are very tall: Clay works in 32-bit floats, and past about 131,072 px a
step smaller than a pixel no longer changes a size (P7 fuzzing: 3,683 one
letter lines of 66 px in a narrow column). So nothing is ever squeezed
along the vertical axis: an element with children has no FIXED or PERCENT
height and no maximum height (only leaves may), and a layout whose content
could be taller than LIMITS.layout_h, counted the worst way (every word on a
line of its own, every height, padding and gap added up), is refused.

When a layout breaks a limit, F.layout returns nil and the reason; the
caller shows an error card (plan D2: no second layout engine).

Pure Lua around a C module: no other host calls, no globals.
]]

local F = {}

--- Per layout. A card that needs more is shown as an error card.
F.LIMITS = {
  elements = 4000, -- Clay elements per layout (texts count twice: the wrapper and the text)
  texts = 1500, -- text elements per layout
  text_bytes = 20000, -- bytes of text per layout
  words = 6000, -- words per layout
  word_bytes = 512, -- a longer word is split into pieces of this many bytes
  depth = 64, -- open elements inside each other
  size = 20000, -- px: any width, height, min or max
  layout_h = 1000000, -- px: the most a layout's content may be tall, counted the worst way (see `tall`)
  pad = 255, -- px: any padding or gap
  font_ids = 255,
  font_size = 400,
  line_height = 1000,
}

-- Clay's own capacity: well above the limits above (P0: crashes began near
-- 6,200 texts with 16,384 elements, and 15,500 words with 65,536 cache words).
F.CLAY_MAX_ELEMENTS = 16384
F.CLAY_MAX_WORDS = 65536
--- New words measured since the last cache reset; after this many the
--- word cache is emptied (it also holds words of cards long gone).
F.RESET_AFTER = 30000

local floor, huge, max = math.floor, math.huge, math.max

local C -- the C module once loaded
local state = { tried = false, ok = false, why = nil, ready = false }
local measure_now -- the measure function of the layout running
local misses = 0 -- new words measured since the last reset
F.stats = { layouts = 0, failed = 0, measured = 0, resets = 0 }

local function finite(v)
  return type(v) == "number" and v == v and v ~= huge and v ~= -huge
end

--- v as a number from lo to hi, or `default` when it is not a finite number.
local function num(v, lo, hi, default)
  if not finite(v) then return default end
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

local function whole(v, lo, hi, default)
  local n = num(v, lo, hi, nil)
  if n == nil then return default end
  return floor(n + 0.5)
end

--- Loads the C module once. Returns true, or false and the reason.
function F.available()
  if not state.tried then
    state.tried = true
    local ok, mod = pcall(require, "openui_clay")
    if ok and type(mod) == "table" and type(mod.initialize) == "function" then
      C, state.ok = mod, true
    else
      state.why = "the Clay module openui_clay is missing: " .. tostring(mod)
    end
  end
  return state.ok, state.why
end

--- For tests: use this table as the C module (or nil to forget it).
function F._use(mod)
  C = mod
  state = { tried = true, ok = mod ~= nil, why = mod == nil and "no module" or nil, ready = false }
end

-- The order Clay needs (P0: setMeasureTextFunction before initialize segfaults).
local function init()
  if state.ready then return true end
  local ok, err = pcall(function()
    C.setMaxElementCount(F.CLAY_MAX_ELEMENTS)
    C.setMaxMeasureTextCacheWordCount(F.CLAY_MAX_WORDS)
    C.initialize(C.minMemorySize(), 1168, F.LIMITS.layout_h)
    C.setCullingEnabled(false) -- every element must come back, also below the screen
    C.setMeasureTextFunction(function(text, font_id)
      misses = misses + 1
      F.stats.measured = F.stats.measured + 1
      local fn = measure_now
      if not fn then return 0, 0 end
      local okm, w, h = pcall(fn, text, font_id)
      if not okm then return 0, 0 end
      return num(w, 0, F.LIMITS.size, 0), num(h, 0, F.LIMITS.line_height, 0)
    end)
  end)
  if not ok then
    state.ok, state.why = false, "Clay did not start: " .. tostring(err)
    return false
  end
  state.ready = true
  return true
end

--- Empties Clay's word cache (for example when the type scale changes).
function F.reset_cache()
  if state.ready then
    pcall(C.resetMeasureTextCache)
    misses = 0
    F.stats.resets = F.stats.resets + 1
  end
end

-- Sizing kinds and directions: a whitelist. --------------------------------------------------

local KINDS = { fit = "SIZING_FIT", grow = "SIZING_GROW", fixed = "SIZING_FIXED", percent = "SIZING_PERCENT" }
local AX = { left = "ALIGN_X_LEFT", center = "ALIGN_X_CENTER", right = "ALIGN_X_RIGHT" }
local AY = { top = "ALIGN_Y_TOP", center = "ALIGN_Y_CENTER", bottom = "ALIGN_Y_BOTTOM" }
local WRAP = { words = "TEXT_WRAP_WORDS", none = "TEXT_WRAP_NONE", newlines = "TEXT_WRAP_NEWLINES" }
local ALIGN = { left = "TEXT_ALIGN_LEFT", center = "TEXT_ALIGN_CENTER", right = "TEXT_ALIGN_RIGHT" }

--- A sizing { kind, a, b } checked: returns kind, a, b (b may be nil), or nil.
local function sizing(s, allow_percent)
  if type(s) ~= "table" then return nil end
  local kind = KINDS[s[1]]
  if not kind then return nil end
  local L = F.LIMITS.size
  if kind == "SIZING_PERCENT" then
    if not allow_percent then return nil end
    return kind, num(s[2], 0, 1, 1)
  elseif kind == "SIZING_FIXED" then
    return kind, num(s[2], 0, L, 0)
  end
  local a = num(s[2], 0, L, 0)
  local b = num(s[3], 0, L, 0)
  if b > 0 and b < a then b = a end
  return kind, a, b
end

--- A padding: a number for every side, or { l, t, r, b }.
local function padding(p)
  local P = F.LIMITS.pad
  if type(p) == "table" then
    return whole(p[1], 0, P, 0), whole(p[2], 0, P, 0), whole(p[3], 0, P, 0), whole(p[4], 0, P, 0)
  end
  local a = whole(p, 0, P, 0)
  return a, a, a, a
end

-- One layout --------------------------------------------------------------------------------

local L_ -- the layout being declared: counters and tags

local function fail(why)
  if L_ and not L_.failed then L_.failed = why end
  return false
end

--- Adds px to the worst-case height of the layout (see the top).
local function tall(px)
  L_.tall = L_.tall + px
  if L_.tall > F.LIMITS.layout_h then return fail("content may be taller than " .. F.LIMITS.layout_h .. " px") end
  return true
end

--- The worst-case height an element `v` adds: its own height, its padding,
--- and its parent's gap before it.
local function tall_of(v)
  local h = 0
  if v.hk == "SIZING_FIXED" then h = v.ha or 0 elseif v.hk then h = max(v.ha or 0, v.hb or 0) end
  return h + v.pt + v.pb + (L_.gaps[L_.depth] or 0)
end

local function count(n)
  if L_.failed then return false end
  L_.elements = L_.elements + (n or 1)
  if L_.elements > F.LIMITS.elements then return fail("more than " .. F.LIMITS.elements .. " elements") end
  return true
end

local function tag_of(t)
  if t == nil then return nil end
  local i = #L_.tags + 1
  L_.tags[i] = t
  return i
end

--- Checks a spec fully and returns the plain values, so that the builder
--- calls that follow cannot raise half way.
local function check(spec, leaf)
  if type(spec) ~= "table" then spec = {} end
  local v = {}
  v.row = spec.dir == "row"
  v.gap = whole(spec.gap, 0, F.LIMITS.pad, 0)
  v.pl, v.pt, v.pr, v.pb = padding(spec.pad)
  -- A floating overlay attaches only to an element declared before it.
  local floating = leaf and type(spec.float) == "table" and type(spec.float.to) == "string"
    and L_.ids[spec.float.to:sub(1, 200)] == true
  v.wk, v.wa, v.wb = sizing(spec.w, floating)
  v.hk, v.ha, v.hb = sizing(spec.h, floating)
  if not leaf then
    -- Never a squeezed column (see the top): no fixed or capped height on
    -- an element with children.
    if v.hk == "SIZING_FIXED" or v.hk == "SIZING_PERCENT" then v.hk, v.ha, v.hb = nil, nil, nil end
    if v.hb then v.hb = 0 end
  end
  v.ax = AX[spec.ax] or "ALIGN_X_LEFT"
  v.ay = AY[spec.ay] or "ALIGN_Y_TOP"
  if floating then
    v.float_to = spec.float.to:sub(1, 200)
    v.expand = whole(spec.float.pad, 0, F.LIMITS.pad, 0)
    v.z = whole(spec.float.z, 0, 100, 1)
    v.pl, v.pt, v.pr, v.pb, v.gap = 0, 0, 0, 0, 0
  end
  v.id = type(spec.id) == "string" and spec.id ~= "" and spec.id:sub(1, 200) or nil
  -- Ids are unique per layout (Clay reports a second one as an error).
  if v.id then
    if L_.ids[v.id] then v.id = nil else L_.ids[v.id] = true end
  end
  v.tag = tag_of(spec.tag)
  return v
end

local function set_size(e, axis, kind, a, b)
  if not kind then return end
  if kind == "SIZING_FIXED" or kind == "SIZING_PERCENT" then
    e[axis](e, C[kind], a)
  elseif b and b > 0 then
    e[axis](e, C[kind], a, b)
  else
    e[axis](e, C[kind], a)
  end
end

--- C.element() with checked values `v`; returns the builder (not opened).
local function build(v)
  local e = v.id and C.element(C.id(v.id)) or C.element()
  if v.row then e:row() else e:col() end
  e:gap(v.gap)
  e:padding(v.pl, v.pt, v.pr, v.pb)
  e:childAlignment(C[v.ax], C[v.ay])
  set_size(e, "width", v.wk, v.wa, v.wb)
  set_size(e, "height", v.hk, v.ha, v.hb)
  if v.tag then e:customData(v.tag) end
  if v.float_to then
    e:floating():to(C.id(v.float_to)):attach("lt", "lt"):expand(v.expand, v.expand):zIndex(v.z):done()
  end
  return e
end

local D = {}

--- An element with children; close it with D.close(). Returns false (and
--- declares nothing) when a limit is reached.
function D.open(spec)
  if not L_ or L_.failed then return false end
  if L_.depth >= F.LIMITS.depth then return fail("nested deeper than " .. F.LIMITS.depth) end
  if not count() then return false end
  local v = check(spec, false)
  if not tall(tall_of(v)) then return false end
  build(v):open()
  L_.depth = L_.depth + 1
  L_.gaps[L_.depth] = v.gap
  return true
end

--- An element without children.
function D.leaf(spec)
  if not L_ or L_.failed then return false end
  if not count() then return false end
  local v = check(spec, true)
  if not tall(tall_of(v)) then return false end
  build(v):close()
  return true
end

--- Closes the element D.open() opened last; never more than were opened.
function D.close()
  if not L_ or L_.depth <= 0 then return end
  L_.depth = L_.depth - 1
  C.close()
end

--- Words longer than LIMITS.word_bytes split into pieces (a 31 KB word
--- crashed Clay). Runs of spaces and tabs become one space; line breaks stay.
local function clean(s)
  s = s:gsub("[ \t\r\f\v]+", " ")
  local W = F.LIMITS.word_bytes
  if #s > W then
    s = s:gsub("[^ \n]+", function(word)
      if #word <= W then return nil end
      local parts = {}
      for i = 1, #word, W do parts[#parts + 1] = word:sub(i, i + W - 1) end
      return table.concat(parts, " ")
    end)
  end
  return s
end

--- One text inside a wrapper element (`spec`, which gets the tag), so its
--- lines can be told from other texts: res.lines[spec.tag]. `font_id`
--- 1..255 is passed to the measure function; `size` and `lh` (line height)
--- in px; `align` left/center/right; `wrap` words (default), none, newlines.
function D.text(spec, s, font_id, size, lh, align, wrap)
  if not L_ or L_.failed then return false end
  if type(s) == "number" and finite(s) then s = tostring(s) end
  if type(s) ~= "string" or s == "" then return false end
  local L = F.LIMITS
  if L_.bytes + #s > L.text_bytes then return fail("more than " .. L.text_bytes .. " bytes of text") end
  s = clean(s)
  local _, words = s:gsub("[^ \n]+", "")
  if L_.words + words > L.words then return fail("more than " .. L.words .. " words") end
  if L_.texts + 1 > L.texts then return fail("more than " .. L.texts .. " texts") end
  if L_.depth >= L.depth then return fail("nested deeper than " .. L.depth) end
  if not count(2) then return false end
  L_.bytes, L_.words, L_.texts = L_.bytes + #s, L_.words + words, L_.texts + 1
  local v = check(spec, false)
  -- Lines belong to the wrapper's tag; a text without one gets its own, so
  -- its lines are never counted as another text's.
  if not v.tag then v.tag = tag_of({}) end
  local fid = whole(font_id, 1, L.font_ids, 1)
  local fsz = whole(size, 1, L.font_size, 16)
  local flh = whole(lh, 0, L.line_height, 0)
  local mode = C[WRAP[wrap] or "TEXT_WRAP_WORDS"]
  local al = C[ALIGN[align] or "TEXT_ALIGN_LEFT"]
  -- Worst case: every word on a line of its own (a line without a line
  -- height is as tall as the measure says, at most LIMITS.line_height).
  local _, breaks = s:gsub("\n", "")
  if not tall(tall_of(v) + (words + breaks + 1) * (flh > 0 and flh or L.line_height)) then return false end
  build(v):open()
  C.text(s):fontId(fid):fontSize(fsz):lineHeight(flh):wrapMode(mode):textAlignment(al):close()
  C.close()
  return true
end

local CUSTOM, TEXT

--- Runs `declare(D)` inside one Clay layout `opts.w` wide. Returns the
--- result (see the top of this file), or nil and why. Never raises.
function F.layout(opts, declare)
  local ok_mod, why = F.available()
  if not ok_mod then return nil, why end
  if not init() then return nil, state.why end
  if L_ then return nil, "a layout is already running" end
  opts = type(opts) == "table" and opts or {}
  CUSTOM, TEXT = C.RENDER_CUSTOM, C.RENDER_TEXT
  if misses > F.RESET_AFTER then F.reset_cache() end
  measure_now = type(opts.measure) == "function" and opts.measure or nil
  L_ = { depth = 0, elements = 0, texts = 0, bytes = 0, words = 0, tags = {}, failed = nil, tall = 0, gaps = {}, ids = {} }
  local lay = L_
  local w = num(opts.w, 1, F.LIMITS.size, 1168)
  local h = num(opts.h, 1, F.LIMITS.layout_h, F.LIMITS.layout_h)
  local res = { boxes = {}, lines = {}, order = {} }
  local ok_begin, err_begin = pcall(function()
    C.setLayoutDimensions(w, h)
    C.beginLayout()
  end)
  if not ok_begin then
    L_, measure_now = nil, nil
    return nil, "Clay did not begin: " .. tostring(err_begin)
  end
  local ok, err = pcall(declare, D)
  -- Whatever happened, close what is still open, so Clay's tree is whole.
  while lay.depth > 0 do D.close() end
  local ok_end, err_end = pcall(function()
    local tags = lay.tags
    local owner
    for kind, x, y, cw, ch, _, _, _, _, _, _, _, _, _, _, _, _, text, _, _, _, _, payload in C.endLayoutFast(0) do
      if kind == CUSTOM then
        local t = tags[payload]
        if t ~= nil then
          res.boxes[t] = { x, y, cw, ch }
          res.order[#res.order + 1] = t
        end
        owner = t
      elseif kind == TEXT and owner ~= nil then
        local list = res.lines[owner]
        if not list then
          list = {}
          res.lines[owner] = list
        end
        list[#list + 1] = { text, x, y, cw, ch }
      end
    end
  end)
  L_, measure_now = nil, nil
  F.stats.layouts = F.stats.layouts + 1
  local reason
  if not ok then
    reason = "declare: " .. tostring(err)
  elseif not ok_end then
    reason = "Clay: " .. tostring(err_end)
  elseif lay.failed then
    reason = "limit: " .. lay.failed
  end
  if reason then
    F.stats.failed = F.stats.failed + 1
    return nil, reason
  end
  return res
end

return F
