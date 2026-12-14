--[[
Draws one canvas card into its own grey bitmap (plan §5.2): the card's page
(a doc page record, hosts/koreader/doc.lua) laid out with the e-ink layout
(adapters/eink/layout.lua), its removed parts hidden in place, its
handwriting (free ink and field ink, in card coordinates) on top, and
Claude's marks on the handwriting over it (page.marks, eink.canvas.marks,
phase P6). A page
whose root is not a Card gets a hand-drawn frame, so every card reads as a
card on the canvas.

Width (D6): a card with a fixed width (size.w, a paper page) is laid out at
that width; any other card is content-sized, FIT between size.min_w and
size.max_w (default eink.canvas.scene FIT_MIN..FIT_MAX, 320..800 px), and the
layout says the width (page.width, through env.fit). A layout that fails is
logged once per card with its reason (env.log, or the error raised), and
the card shows the layout's error card (or one with the same ERROR_TEXT),
never nothing.

The bleed (plan §17): the card's paint margins are the card-frame bleed,
grown to whatever the layout's paint boxes (page.pb) or the ink reach past
the layout box, so the bitmap never cuts a stroke.

    local card = require("koreader.canvas.card")
    local lay = card.layout(c, library)  -- { items, ink, w, h, bleed, framed, error } (no drawing)
    local lay = card.layout_sheet(c, sheet) -- the same from a live sheet (koreader.sheet)
    local bb, bytes = card.paint(c, lay) -- a TYPE_BB8 bitmap of the card's paint rect
    card.render(c, library, scene)       -- both; the card's height in the scene
                                         -- follows the layout (S.resize)
    card.width(c)                        -- the layout width: size.w, else size.max_w
    local tb, bytes = card.tilt(c, bb)   -- a tilted card's upright bitmap turned into
                                         -- a TYPE_BB8A bitmap of its paint box (nil, why)

Card coordinates: (0, 0) is the layout box's top left; the bitmap covers the
paint rect (layout box + bleed, eink.canvas.geom paint_rect), so strokes that
wobble past the box are kept (plan §17). Pressed-button marks are drawn
while a card is live (layout_sheet adds its sheet's marks); a card laid out
from its page alone (layout) has none.

Tilt (plan §19, phase P9): a tilted card is drawn upright as above, then
turned by openui_clay.rotate (native/clay/rotate.c, in the Clay module) into
a grey + alpha bitmap of its paint box (eink.canvas.geom paint_box,
sample_map); paper around the turned card is transparent, so the view
blends it (alphablitFrom). TILT_MODE "crisp" keeps black-and-white ink
black and white, so A2 frames show it unbroken (tools/clay/rotate_bench.lua
measured it against bilinear and nearest).
]]

local openui = require("openui")
local T = require("eink.tokens")
local hand = require("eink.hand")
local layout = require("eink.layout")
local bleed = require("eink.bleed")
local G = require("eink.canvas.geom")
local S = require("eink.canvas.scene")
local paint = require("koreader.paint")
local doc = require("koreader.doc")
local marks = require("eink.canvas.marks")

local Blitbuffer = require("ffi/blitbuffer")
local logger = require("logger")

local floor, ceil, max, min = math.floor, math.ceil, math.max, math.min

local M = {}

-- Type size and spacing follow the paper app's pages (koreader.paper_app
-- SCALE, SPACE), so a page reads the same on paper and on the canvas.
local paper_app = require("koreader.paper_app")
M.SCALE = paper_app.SCALE
M.SPACE = paper_app.SPACE
M.PAD = T.space.m  -- px inside the frame of a card whose root is not a Card
M.MIN_H = 96       -- px: the smallest card
M.INK_PAD = 8      -- px under the lowest ink
M.PEN = T.pen.medium
M.HANDWRITING = "(handwriting)" -- a written field's stand-in value (koreader.sheet)
M.TILT_MODE = "crisp" -- openui_clay.rotate's sampling for tilted cards
M.ERROR_TEXT = layout.ERROR_TEXT -- one wording with the layout's own error card

local warned = {} -- card id -> true: its layout error is logged once

local function warn_once(id, why)
  if warned[id] then return end
  warned[id] = true
  logger.warn("openui canvas: card", id, "could not be laid out:", why)
end

function M.width(c)
  local s = c.size or {}
  return floor(s.w or s.max_w or S.FIT_MAX)
end

-- Grows box `b` ({ x0, y0, x1, y1 }) to the ink's reach (nib included).
local function ink_bounds(strokes, dx, dy, b)
  for _, s in ipairs(strokes) do
    for _, p in ipairs(type(s) == "table" and s or {}) do
      if type(p) == "table" and type(p.x) == "number" and type(p.y) == "number" then
        local r = (p.w or M.PEN) / 2
        local x, y = p.x + dx, p.y + dy
        if not b then
          b = { x - r, y - r, x + r, y + r }
        else
          b[1], b[2], b[3], b[4] = min(b[1], x - r), min(b[2], y - r), max(b[3], x + r), max(b[4], y + r)
        end
      end
    end
  end
  return b
end

--- The padding of a card whose root is `root`: a page whose root is not a
--- Card gets a hand-drawn frame and PAD inside it.
function M.pad_of(root)
  local framed = not (root and root.type == "Card")
  return framed and M.PAD or 0, framed
end

--- The layout width of card c before its layout: its fixed width, else the
--- widest a FIT layout may take; and the env.fit range (nil when fixed),
--- both inside a padding of `pad`.
function M.fit_of(c, pad)
  local size = type(c.size) == "table" and c.size or {}
  local w = M.width(c)
  if type(size.w) == "number" then return w, nil end
  return w, { min = max(1, floor(size.min_w or S.FIT_MIN) - 2 * pad), max = w - 2 * pad }
end

-- The common end of a layout (M.layout, M.layout_sheet): `page` is what the
-- e-ink layout gave (items, boxes, bottom, width, pb), at width w inside a
-- padding of pad; removed parts are hidden, field ink follows its field,
-- and the size and paint margins come out.
local function finish(c, rec, root, page, w, framed, pad)
  local size = type(c.size) == "table" and c.size or {}
  local fixed = type(size.w) == "number"
  if not fixed then
    if root and type(page.width) == "number" and page.width > 0 then
      -- A content-sized card takes the width its layout chose (D6).
      w = min(w, ceil(page.width) + 2 * pad)
    elseif not root then
      -- Only handwriting (an ink card): its own width (koreader.canvas.ink).
      w = max(1, floor(size.min_w or S.FIT_MIN))
    end
  end
  -- Removed parts are hidden in place (no reflow), as on paper.
  if type(rec.removed) == "table" and #rec.removed > 0 and root then
    local hidden = doc.hidden(root, rec.removed)
    if next(hidden) then
      local items = {}
      for _, item in ipairs(page.items) do
        if not hidden[item.id] then items[#items + 1] = item end
      end
      page.items = items
    end
  end
  -- Field ink follows its field's box; a written field hides its stand-in text.
  local ink = { { strokes = type(rec.ink) == "table" and rec.ink or {}, dx = 0, dy = 0 } }
  local written = {}
  for path, f in pairs(type(rec.fields) == "table" and rec.fields or {}) do
    local node = root and doc.node_at(root, path)
    local b = node and page.boxes and page.boxes[node.id]
    if b and type(f) == "table" and type(f.strokes) == "table" then
      ink[#ink + 1] = { strokes = f.strokes, dx = b.x - (f.x or 0), dy = b.y - (f.y or 0) }
      written[node.id] = true
    end
  end
  if next(written) then
    for _, item in ipairs(page.items) do
      if item.tap == "write" and written[item.id] and item.ops then
        local kept = {}
        for _, op in ipairs(item.ops) do
          if not (op.op == "text" and op.text == M.HANDWRITING) then kept[#kept + 1] = op end
        end
        item.ops = kept
      end
    end
  end
  local low = (page.bottom or pad) + pad
  local reach
  for _, set in ipairs(ink) do reach = ink_bounds(set.strokes, set.dx, set.dy, reach) end
  if reach and reach[4] + M.INK_PAD > low then low = reach[4] + M.INK_PAD end
  local h = max(M.MIN_H, ceil(low))
  -- Paint margins: the frame's bleed, grown to what the items and the ink reach.
  local bl = bleed.card(w, h)
  bl = { l = bl.l, t = bl.t, r = bl.r, b = bl.b }
  local function grow(x0, y0, x1, y1)
    bl.l, bl.t = max(bl.l, ceil(-x0)), max(bl.t, ceil(-y0))
    bl.r, bl.b = max(bl.r, ceil(x1 - w)), max(bl.b, ceil(y1 - h))
  end
  local pb = type(page.pb) == "table" and page.pb or nil
  if pb and type(pb.x) == "number" and type(pb.w) == "number" then grow(pb.x, pb.y, pb.x + pb.w, pb.y + pb.h) end
  if reach then grow(reach[1], reach[2], reach[3], reach[4]) end
  -- Claude's marks (phase P6, eink.canvas.marks) are drawn over the ink; the bitmap holds all of them.
  local mk = marks.items(rec.marks)
  for _, it in ipairs(mk) do grow(it.x, it.y, it.x + it.w, it.y + it.h) end
  return { items = page.items, ink = ink, marks = mk, h = h, w = w, bleed = bl, framed = framed and root ~= nil,
    error = page.error }
end

--- Lays out card c's page at the card's width. No drawing.
function M.layout(c, library)
  local rec = c.page or {}
  local session = openui.session{ library = library, state = rec.state }
  local text = type(rec.text) == "string" and rec.text or ""
  if text ~= "" then session:update(text, false) end
  local root = session:root()
  local pad, framed = M.pad_of(root)
  local w, fit = M.fit_of(c, pad)
  local page = { items = {}, boxes = {}, bottom = pad }
  if root then
    paint.scale = M.SCALE
    local env = paint.env(pad, pad, w - 2 * pad)
    env.scale = M.SPACE
    env.whole = true
    env.selected = {}
    env.card = type(c.id) == "string" and c.id or nil
    env.fit = fit
    env.log = function(message) warn_once(c.id, message) end
    if type(rec.below) == "table" and #rec.below > 0 then env.below = doc.below_ids(root, rec.below) end
    local ok, built = pcall(layout.build, root, env)
    paint.scale = 1
    if ok then
      page = built
      if page.error then warn_once(c.id, page.error) end
    else
      -- No second layout engine (D2): a plain card that says so.
      warn_once(c.id, built)
      framed, pad = true, M.PAD
      page = { items = { { id = "error", x = pad, y = pad, w = w - 2 * pad, h = 40,
        ops = { { op = "text", text = M.ERROR_TEXT, x = pad, y = pad, role = "label" } } } },
        boxes = {}, bottom = pad + 2 * T.space.l, error = tostring(built) }
    end
  end
  return finish(c, rec, root, page, w, framed, pad)
end

--- The same as M.layout, from a sheet that shows card c (koreader.sheet,
--- laid out by its place hook at the card's padding and width): its items,
--- with the hand marks of pressed buttons, and the record's ink (stash the
--- sheet first). Used while a card is live (streaming, written on).
function M.layout_sheet(c, sheet)
  local rec = c.page or {}
  local root = sheet.session and sheet.session:root()
  local pad, framed = M.pad_of(root)
  local w = M.fit_of(c, pad)
  local view = sheet.view or {}
  local items = {}
  for i, item in ipairs(view.items or {}) do items[i] = item end
  for _, m in ipairs(sheet.marks or {}) do items[#items + 1] = m end
  local page = { items = items, boxes = view.boxes or {}, bottom = view.bottom or pad, width = view.width,
    pb = view.pb, error = view.error }
  return finish(c, rec, root, page, w, framed, pad)
end

--- Whether bleeds a and b differ.
local function bleed_differs(a, b)
  if type(a) ~= "table" or type(b) ~= "table" then return a ~= b end
  return a.l ~= b.l or a.t ~= b.t or a.r ~= b.r or a.b ~= b.b
end
M.bleed_differs = bleed_differs

local seg = { 0, 0, 0, 0 }

-- One stroke ({ { x, y, w }, ... }) at offset (ox, oy), as koreader.pen draws ink.
local function draw_stroke(bb, ox, oy, s)
  local n = #s
  if n == 0 then return end
  if n == 1 then
    local p = s[1]
    local w = p.w or M.PEN
    bb:paintRect(floor(ox + p.x - w / 2 + 0.5), floor(oy + p.y - w / 2 + 0.5), w, w, paint.INK)
    return
  end
  for i = 2, n do
    local a, b = s[i - 1], s[i]
    seg[1], seg[2], seg[3], seg[4] = a.x, a.y, b.x, b.y
    paint.stroke(bb, ox, oy, seg, b.w or M.PEN, nil, false)
  end
end

--- Draws card c (its size set from lay) into a new BB8 bitmap of its paint rect.
function M.paint(c, lay)
  local pr = G.paint_rect(c)
  local bw, bh = max(1, ceil(pr.w)), max(1, ceil(pr.h))
  local bb = Blitbuffer.new(bw, bh, Blitbuffer.TYPE_BB8)
  bb:fill(Blitbuffer.COLOR_WHITE)
  local ox, oy = -floor(pr.x), -floor(pr.y)
  if lay.framed then
    for _, pts in ipairs(hand.box(0, 0, c.w, c.h, T.style("frame"), hand.seed("card/" .. tostring(c.id)))) do
      paint.stroke(bb, ox, oy, pts, M.PEN)
    end
  end
  paint.scale = M.SCALE
  local ok, err = pcall(paint.draw, bb, ox, oy, lay.items)
  paint.scale = 1
  if not ok then
    bb:free()
    error(err, 0)
  end
  for _, set in ipairs(lay.ink) do
    for _, s in ipairs(set.strokes) do
      if type(s) == "table" then draw_stroke(bb, ox + set.dx, oy + set.dy, s) end
    end
  end
  if lay.marks and #lay.marks > 0 then
    paint.scale = M.SCALE
    local mok, merr = pcall(paint.draw, bb, ox, oy, lay.marks)
    paint.scale = 1
    if not mok then logger.warn("openui canvas: the marks of card", c.id, "could not be drawn:", merr) end
  end
  return bb, bw * bh
end

local rotate -- openui_clay.rotate, or false when the module lacks it
local ffi

--- Turns tilted card c's upright bitmap `bb` (card.paint) into a new
--- TYPE_BB8A bitmap of the card's paint box. Returns it and its bytes, or
--- nil and why (the card is upright, or the module is missing).
function M.tilt(c, bb)
  if not G.tilted(c) then return nil, "upright" end
  if rotate == nil then
    local ok, mod = pcall(require, "openui_clay")
    rotate = ok and type(mod) == "table" and type(mod.rotate) == "function" and mod.rotate or false
    if rotate then ffi = require("ffi") end
    if not rotate then logger.warn("openui canvas: no openui_clay.rotate; tilted cards show upright:", ok and "old module" or tostring(mod)) end
  end
  if not rotate then return nil, "no openui_clay.rotate" end
  local box = G.paint_box(c)
  local tb = Blitbuffer.new(box.w, box.h, Blitbuffer.TYPE_BB8A)
  local ok, err = pcall(rotate, {
    src = tonumber(ffi.cast("uintptr_t", bb.data)), sw = bb:getWidth(), sh = bb:getHeight(),
    sstride = tonumber(bb.stride),
    dst = tonumber(ffi.cast("uintptr_t", tb.data)), dw = box.w, dh = box.h,
    dstride = tonumber(tb.stride), dstep = 2,
    map = G.sample_map(c, box), mode = M.TILT_MODE,
  })
  if not ok then
    tb:free()
    return nil, tostring(err)
  end
  return tb, box.w * box.h * 2
end

--- Lays out and draws card c; its size in `scene` follows the layout.
--- With `sheet` (the card's live sheet), its layout is used instead.
function M.render(c, library, scene, sheet)
  local lay = sheet and M.layout_sheet(c, sheet) or M.layout(c, library)
  local in_scene = scene and S.get(scene, c.id) == c
  if c.w ~= lay.w or c.h ~= lay.h then
    if in_scene then S.resize(scene, c.id, lay.w, lay.h) else c.w, c.h = lay.w, lay.h end
  end
  if bleed_differs(c.bleed, lay.bleed) then
    if in_scene then S.set_bleed(scene, c.id, lay.bleed) else c.bleed = lay.bleed end
  end
  return M.paint(c, lay)
end

return M
