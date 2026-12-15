--[[
Draws e-ink adapter items (adapters/eink/layout.lua) on KOReader.

    local paint = require("koreader.paint")
    local env = paint.env(x, y, width)    -- text measuring for layout.build
    paint.draw(bb, ox, oy, page.items, clip_bottom)

Fonts: the handwriting fonts in adapters/eink/fonts (Caveat for prose and
headings: the `hand` of tokens T.hands; Playpen Sans for labels and data;
both SIL OFL 1.1),
served to KOReader as
fonts/openui/ (tools/koreader-emulator/run.sh links them in the emulator,
openui-kobo install copies them to the device). Text goes through
TextWidget, which shapes with HarfBuzz, so the fonts' contextual alternates
(several shapes per letter) are used. If a font is missing, the role falls
back to a font KOReader bundles.

Handwritten lines come with `words` (adapters/eink/layout.lua): each word is
drawn at its own x, with its baseline shifted by `dy` and its size scaled by
`scale`, so a line does not look printed. Strokes with a `phase` keep that
pen-pressure pattern wherever they are drawn.
]]

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local FontList = require("fontlist")
local ImageWidget = require("ui/widget/imagewidget")
local TextWidget = require("ui/widget/textwidget")
local lfs = require("libs/libkoreader-lfs")
local T = require("eink.tokens")

local Screen = Device.screen
local floor, max, abs, ceil = math.floor, math.max, math.abs, math.ceil

local P = {}

-- Font slots from tokens.type[role].font. `scale` corrects for how large a
-- font looks next to the handwriting font its token size was chosen for.
-- `bold_index` picks the Bold named instance of a variable font
-- (FreeType face index = instance << 16; instances read from each fvar table).
P.FONTS = {
  prose = { file = "openui/Caveat-VF.ttf", bold_index = 2 * 65536, scale = 1,
    fallback = { file = "noto/NotoSerif-Italic.ttf", bold = "noto/NotoSerif-BoldItalic.ttf", scale = 0.8 } },
  label = { file = "openui/PlaypenSans-VF.ttf", bold_index = 7 * 65536, scale = 1,
    fallback = { file = "noto/NotoSans-Regular.ttf", bold = "noto/NotoSans-Bold.ttf", scale = 0.85 } },
  code = { file = "droid/DroidSansMono.ttf", scale = 0.9 },
}

-- The prose hands (tokens T.hands): the font a card's prose and headings are
-- written in. Caveat only (user decision, 14 Dec 2026); an unknown hand
-- falls back to the prose font slot.
P.HANDS = {
  caveat = P.FONTS.prose,
}

-- Characters no font of a role has, such as emoji (😀 🎄 🎁), come from Noto
-- Emoji (monochrome, SIL OFL 1.1, fonts/openui/ like the others). This is
-- KOReader's own mechanism: TextWidget shapes with xtext, which looks up every
-- character the face lacks in the fonts of Font.fallbacks (ui/font.lua), in
-- order, when it measures and when it draws, so P.text_width and P.text give
-- the same width. Noto Emoji goes last, so it only gets what no other font
-- has (✓ ★ ♥ keep their glyphs); it is drawn in the text's colour, at the
-- face's size, on its baseline. xtext reads 15 fallbacks at most.
P.EMOJI = "openui/NotoEmoji-VF.ttf"
local MAX_FALLBACKS = 15

local function add_fallback(file)
  local list = Font.fallbacks
  if type(list) ~= "table" then return end
  for _, f in ipairs(list) do
    if f == file then return end
  end
  -- A missing file is left out: KOReader would look for it again for every face.
  if lfs.attributes(FontList.fontdir .. "/" .. file, "mode") ~= "file" then return end
  table.insert(list, math.min(#list + 1, MAX_FALLBACKS), file)
end
add_fallback(P.EMOJI)

P.INK = Blitbuffer.COLOR_BLACK
P.PAPER = Blitbuffer.COLOR_WHITE
P.GREY = Blitbuffer.COLOR_GRAY

-- Scales every type size, for example 0.72 for a compact answer. Pair it
-- with the same kind of `scale` in the layout env. Set it with
-- P.with_scale, which puts it back.
P.scale = 1

local function finish(old, ok, ...)
  P.scale = old
  if not ok then error((...), 0) end
  return ...
end

--- Runs fn(...) with P.scale set to `scale`, then puts the scale back as it
--- was, also when fn raises (the error goes on). Returns what fn returns.
function P.with_scale(scale, fn, ...)
  local old = P.scale
  P.scale = scale
  return finish(old, pcall(fn, ...))
end

local faces = {}

--- The KOReader face for a role. Token sizes are device pixels; getFace
--- scales its size by the screen DPI, so divide that factor out first.
local function open(slot, size, bold)
  local px = max(1, floor(size * slot.scale * P.scale + 0.5))
  local file = bold and slot.bold or slot.file
  local index = bold and slot.bold_index or nil
  local key = file .. ":" .. px .. ":" .. tostring(index)
  local face = faces[key]
  if face == nil then
    local per = Screen:scaleBySize(1000) / 1000
    face = Font:getFace(file, px / per, index) or false
    faces[key] = face
  end
  return face or nil
end

--- The face for a role; `hand` (a T.hands name) picks the prose font,
--- `size_scale` (optional) a word's size variation.
function P.face(role, bold, hand, size_scale)
  local t = T.type[role] or T.type.prose
  local slot = (t.font == "prose" and hand and P.HANDS[hand]) or P.FONTS[t.font] or P.FONTS.prose
  bold = bold or t.bold
  local size = t.size * (size_scale or 1)
  local face = open(slot, size, bold)
  if not face and slot.fallback then
    slot = slot.fallback
    face = open(slot, size, bold)
  end
  -- A bold role with neither a bold file nor a bold instance is emboldened.
  return face, bold and not (slot.bold or slot.bold_index)
end

-- Measured widths, keyed by face and text. Cleared when it grows large.
local widths, nwidths = {}, 0

local function widget(text, face, synth, color)
  return TextWidget:new{ text = text, face = face, bold = synth, fgcolor = color or P.INK, padding = 0 }
end

function P.text_width(text, role, bold, hand)
  local face, synth = P.face(role, bold, hand)
  local key = tostring(face) .. tostring(synth) .. text
  local w = widths[key]
  if not w then
    local tw = widget(text, face, synth)
    w = tw:getSize().w
    tw:free()
    if nwidths > 4000 then widths, nwidths = {}, 0 end
    widths[key], nwidths = w, nwidths + 1
  end
  return w
end

function P.line_height(role, hand)
  local face = P.face(role, nil, hand)
  local h = face.ftsize:getHeightAndAscender()
  return floor(h * 1.1 + 0.5)
end

--- Whether an image source can be shown: a local file for now. Fetching
--- URLs is left to the host app (network, cache), not this painter.
function P.can_image(src)
  return type(src) == "string" and src:sub(1, 1) == "/" and lfs.attributes(src, "mode") == "file"
end

--- The env table layout.build needs.
function P.env(x, y, width)
  return { x = x, y = y, width = width, text_width = P.text_width, line_height = P.line_height,
    can_image = P.can_image }
end

--- A polyline drawn with a nib of `pen` pixels. With `taper` the stroke is
--- thin where the pen lands and lifts (the first and last 10% of its
--- length), like ink from a real pen. Nibs of 4 and more get their corners
--- cut, which reads as round.
function P.stroke(bb, ox, oy, pts, pen, color, taper, dash, phase0)
  color = color or P.INK
  local total = 0
  if taper then
    for i = 1, #pts - 3, 2 do
      total = total + math.sqrt((pts[i + 2] - pts[i]) ^ 2 + (pts[i + 3] - pts[i + 1]) ^ 2)
    end
  end
  local run = 0
  local lx, ly, lw
  -- A fixed phase per stroke: the seeded one from the layout, or one from
  -- where the stroke starts, so redraws match.
  local phase = phase0 or ((pts[1] or 0) * 0.37 + (pts[2] or 0) * 0.71) % 6.283
  for i = 1, #pts - 3, 2 do
    local x1, y1, x2, y2 = pts[i], pts[i + 1], pts[i + 2], pts[i + 3]
    local dx, dy = x2 - x1, y2 - y1
    local seg = math.sqrt(dx * dx + dy * dy)
    local n = max(1, ceil(max(abs(dx), abs(dy))))
    for k = 0, n do
      local w = pen
      if taper and total > 0 then
        local d = run + seg * k / n
        local t = d / total
        local e = math.min(1, t / 0.1, (1 - t) / 0.1)
        -- Pressure: the width also swells and thins slowly along the stroke.
        local pressure = 0.82 + 0.36 * (0.5 + 0.5 * math.sin(d / 47 + phase))
        w = max(1, floor(pen * (0.35 + 0.65 * e) * pressure + 0.5))
      end
      local x = floor(x1 + dx * k / n - w / 2 + 0.5)
      local y = floor(y1 + dy * k / n - w / 2 + 0.5)
      local gap = dash and floor((run + seg * k / n) / 14) % 2 == 1
      if not gap and (x ~= lx or y ~= ly or w ~= lw) then
        if w >= 4 then
          bb:paintRect(ox + x + 1, oy + y, w - 2, w, color)
          bb:paintRect(ox + x, oy + y + 1, w, w - 2, color)
        else
          bb:paintRect(ox + x, oy + y, w, w, color)
        end
        lx, ly, lw = x, y, w
      end
    end
    run = run + seg
  end
end

--- Every polyline of a hand shape (eink.hand), drawn with a nib of `pen`
--- pixels (as the adapter's draw.strokes makes them ops).
function P.strokes(bb, ox, oy, polylines, pen)
  for _, pts in ipairs(polylines) do P.stroke(bb, ox, oy, pts, pen) end
end

--- Fills a closed polygon (flat point list) with ink, scanline by scanline.
function P.fill(bb, ox, oy, pts, color)
  color = color or P.INK
  local n = #pts / 2
  if n < 3 then return end
  local y0, y1 = math.huge, -math.huge
  for i = 2, #pts, 2 do
    y0, y1 = math.min(y0, pts[i]), math.max(y1, pts[i])
  end
  local xs = {}
  for y = floor(y0), ceil(y1) do
    local yc = y + 0.5
    local c = 0
    for i = 1, n do
      local j = i % n + 1
      local ax, ay, bx, by = pts[2 * i - 1], pts[2 * i], pts[2 * j - 1], pts[2 * j]
      if (ay <= yc and by > yc) or (by <= yc and ay > yc) then
        c = c + 1
        xs[c] = ax + (yc - ay) * (bx - ax) / (by - ay)
      end
    end
    for k = c + 1, #xs do xs[k] = nil end
    table.sort(xs)
    for k = 1, c - 1, 2 do
      local a, b = floor(xs[k] + 0.5), floor(xs[k + 1] + 0.5)
      if b > a then bb:paintRect(ox + a, oy + y, b - a, 1, color) end
    end
  end
end

function P.text(bb, ox, oy, op, color)
  local face, synth = P.face(op.role, op.bold, op.font)
  local tw = widget(op.text, face, synth, color)
  if type(op.words) ~= "table" or #op.words == 0 then
    -- TextWidget centres its line in the face height; top-align with our line box.
    tw:paintTo(bb, ox + op.x, oy + op.y)
    tw:free()
    return
  end
  -- Word by word: each on the line's baseline, shifted by its dy, at its size.
  local base = tw:getBaseline()
  tw:free()
  for _, w in ipairs(op.words) do
    if type(w.text) == "string" and type(w.x) == "number" then
      local sc = type(w.scale) == "number" and w.scale or 1
      local wf, ws = face, synth
      if sc ~= 1 then wf, ws = P.face(op.role, op.bold, op.font, sc) end
      local ww = widget(w.text, wf or face, ws, color)
      local dy = type(w.dy) == "number" and w.dy or 0
      ww:paintTo(bb, ox + w.x, oy + op.y + dy + base - ww:getBaseline())
      ww:free()
    end
  end
end

--- Draws items; items that start below `clip_bottom` are left out.
function P.draw(bb, ox, oy, items, clip_bottom)
  for _, item in ipairs(items) do
    if not clip_bottom or item.y < clip_bottom then
      for _, op in ipairs(item.ops) do
        if op.op == "stroke" then
          P.stroke(bb, ox, oy, op.pts, op.pen, op.color == "grey" and P.GREY or nil, op.taper ~= false, op.dash,
            op.phase)
        elseif op.op == "fill" then
          P.fill(bb, ox, oy, op.pts, op.color == "paper" and P.PAPER or nil)
        elseif op.op == "image" then
          local iw = ImageWidget:new{ file = op.src, width = op.w, height = op.h, scale_factor = 0 }
          iw:paintTo(bb, ox + op.x, oy + op.y)
          iw:free()
        elseif op.op == "text" then
          if not clip_bottom or op.y < clip_bottom then
            P.text(bb, ox, oy, op, op.color == "paper" and P.PAPER or op.color == "grey" and P.GREY or nil)
          end
        end
      end
    end
  end
end

return P
