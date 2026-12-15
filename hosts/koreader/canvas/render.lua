--[[
The canvas view bitmap (plan §5.2, §5.3): one screen-sized bitmap of the
canvas area, composed from the cards' cached bitmaps. A pan shifts it with
one blit into a spare bitmap and composes only the strips the shift
uncovered (eink.canvas.compose); a jump of a whole view composes it all.
The widget's paintTo blits this bitmap, so any repaint shows the same frame.

    local render = require("koreader.canvas.render")
    local v = render.new{
      BB = Blitbuffer,                 -- ffi/blitbuffer, or a fake in tests
      type = Screen.bb:getType(),      -- the view's bitmap type (the screen's)
      scene = scene, cache = cache,    -- eink.canvas.scene, koreader.canvas.cache
    }
    v:full(cam)          -- compose the whole view at camera cam
    v:pan_to(cam)        -- shift to cam, composing the uncovered strips
    v:area(r)            -- compose view rect r again at the current camera
    v.bb, v.cam          -- the bitmap, and the camera it shows
    v:free()
    v.selected = id      -- the selected card gets a dashed outline (phase P4)
    v.lifted = { ids = { id, ... }, dx =, dy = } -- cards being dragged: left out
                         -- of their place, drawn on top at their offset
                         -- (canvas units), with a solid outline; nil: none
    v.cross = { x, y, w, h } -- the selection's delete mark (canvas rect), drawn
    v.cross_bb = bitmap      -- on top of everything from this bitmap (its size);
                             -- nil: none (koreader.canvas.viewer places it)
    v.knob = true            -- the selected card shows its rotate handle (a knob
                             -- on a stem above its top edge, eink.canvas.tilt)
    v.overlay = function(bb, cam, r) end -- draws more into view rect r of bb
                         -- at camera cam, over the cards, under lifted cards
                         -- (the canvas's spinner, koreader.canvas.app)

Each call returns stats: { strips =, blits =, missing = { card, ... },
full = bool }. A card that is not in the cache is not rendered here (that
would stall a pan frame): its layout box is outlined in grey and it is
listed in `missing`, so the host renders it when nothing moves and calls
v:area again for its rect.

View rects have (0, 0) at the view's top left on the screen. An upright
card's bitmap is blitted at its paint rect. A tilted card (plan §19, phase
P9) comes from the cache as a grey + alpha bitmap of its paint box (the
cache turns the upright one, koreader.canvas.card tilt) and is blended
there (alphablitFrom), so the paper round it does not cover a card it is
carried over; its selection outline turns with it. M.reach(card, dx, dy,
knob) is the canvas rect a card, its outline and its knob cover.
The camera's scale must be 1 (D10: zoom is not in v1).
]]

local G = require("eink.canvas.geom")
local C = require("eink.canvas.camera")
local S = require("eink.canvas.scene")
local X = require("eink.canvas.compose")
local Tl = require("eink.canvas.tilt")

local floor, max, min, sqrt = math.floor, math.max, math.min, math.sqrt

local M = {}

M.GREY = 0xAA -- placeholder outline grey (Color8)
M.MARK = 0x22 -- selection outline (Color8): near black, so A2 frames keep it
M.MARK_W = 4  -- px: its width
M.MARK_GAP = 6 -- px between a card's paint rect and its outline
M.DASH, M.DASH_GAP = 24, 12 -- px: the selected card's dashes

local View = {}
View.__index = View

local function copy_cam(c)
  return { x = c.x, y = c.y, scale = c.scale, w = c.w, h = c.h, ox = c.ox, oy = c.oy }
end

--- Blits bitmap `bmp` into view bitmap `bb` with its top left at canvas
--- point (x, y) of camera cam, clipped to view rect r; `alpha` blends it
--- (alphablitFrom, when bb has it). True when any of it was in r.
function M.blit_at(bb, bmp, cam, x, y, r, alpha)
  local sx, sy = C.to_screen(cam, x, y)
  local bx, by = floor(sx - cam.ox + 0.5), floor(sy - cam.oy + 0.5)
  local i = G.intersect({ x = bx, y = by, w = bmp:getWidth(), h = bmp:getHeight() }, r)
  if not i then return false end
  if alpha and bb.alphablitFrom then
    bb:alphablitFrom(bmp, i.x, i.y, i.x - bx, i.y - by, i.w, i.h)
  else
    bb:blitFrom(bmp, i.x, i.y, i.x - bx, i.y - by, i.w, i.h)
  end
  return true
end

function M.new(opts)
  local self = setmetatable({}, View)
  self.BB = opts.BB
  self.type = opts.type
  self.scene, self.cache = opts.scene, opts.cache
  self.white = opts.white or self.BB.COLOR_WHITE
  self.grey = opts.grey or (self.BB.Color8 and self.BB.Color8(M.GREY)) or M.GREY
  self.mark = opts.mark or (self.BB.Color8 and self.BB.Color8(M.MARK)) or M.MARK
  return self
end

function View:alloc(w, h)
  if self.bb and self.bb:getWidth() == w and self.bb:getHeight() == h then return end
  self:free()
  self.bb = self.BB.new(w, h, self.type)
  self.spare = self.BB.new(w, h, self.type)
  self.bb:fill(self.white)
  self.spare:fill(self.white)
end

function View:free()
  if self.bb then self.bb:free() end
  if self.spare then self.spare:free() end
  self.bb, self.spare, self.cam = nil, nil, nil
end

-- A grey outline of canvas rect `cr` (the card's layout box), clipped to view rect r.
local function outline(self, cam, cr, r)
  local s = C.rect_to_screen(cam, cr)
  local x0, y0 = s.x - cam.ox, s.y - cam.oy
  local lines = {
    { x = x0, y = y0, w = s.w, h = 2 }, { x = x0, y = y0 + s.h - 2, w = s.w, h = 2 },
    { x = x0, y = y0, w = 2, h = s.h }, { x = x0 + s.w - 2, y = y0, w = 2, h = s.h },
  }
  for _, l in ipairs(lines) do
    local i = G.intersect(l, r)
    if i then self.bb:paintRect(i.x, i.y, i.w, i.h, self.grey) end
  end
end

-- The view rect of card's paint rect shifted by (dx, dy) canvas units.
local function card_rect(cam, card, dx, dy)
  local pr = G.paint_rect(card)
  local s = C.rect_to_screen(cam, { x = card.x + pr.x + dx, y = card.y + pr.y + dy, w = pr.w, h = pr.h })
  return { x = s.x - cam.ox, y = s.y - cam.oy, w = s.w, h = s.h }
end

-- Blits card's bitmap (or its outline when not cached) at offset (dx, dy):
-- an upright one at the paint rect, a turned one blended at the paint box.
local function draw_card(self, cam, card, r, st, dx, dy)
  local bmp, turned
  if self.cache then bmp, turned = self.cache:get(card) end
  if bmp then
    local x, y
    if turned then
      local pb = card.pb or G.paint_box(card)
      x, y = pb.x + dx, pb.y + dy
    else
      local pr = G.paint_rect(card)
      x, y = card.x + pr.x + dx, card.y + pr.y + dy
    end
    if M.blit_at(self.bb, bmp, cam, x, y, r, turned) then st.blits = st.blits + 1 end
  else
    outline(self, cam, { x = card.x + dx, y = card.y + dy, w = card.w, h = card.h }, r)
    if not st.seen[card.id] then
      st.seen[card.id] = true
      st.missing[#st.missing + 1] = card
    end
  end
end

-- A selection outline round view rect b (a card's paint rect), clipped to r:
-- dashed for the selected card, solid for a lifted one.
local function mark(self, b, r, dashed)
  local g, t = M.MARK_GAP, M.MARK_W
  local x0, y0, x1, y1 = b.x - g - t, b.y - g - t, b.x + b.w + g, b.y + b.h + g
  local function seg(x, y, w, h)
    local i = G.intersect({ x = x, y = y, w = w, h = h }, r)
    if i then self.bb:paintRect(i.x, i.y, i.w, i.h, self.mark) end
  end
  local function hline(y)
    if not dashed then return seg(x0, y, x1 + t - x0, t) end
    local x = x0
    while x < x1 + t do
      seg(x, y, math.min(M.DASH, x1 + t - x), t)
      x = x + M.DASH + M.DASH_GAP
    end
  end
  local function vline(x)
    if not dashed then return seg(x, y0, t, y1 + t - y0) end
    local y = y0
    while y < y1 + t do
      seg(x, y, t, math.min(M.DASH, y1 + t - y))
      y = y + M.DASH + M.DASH_GAP
    end
  end
  hline(y0); hline(y1); vline(x0); vline(x1)
end

--- How far a selection outline reaches past a card's paint rect (px).
M.MARK_REACH = M.MARK_GAP + M.MARK_W

-- A line of width t from view point (x0, y0) to (x1, y1), as t x t squares
-- one px apart, clipped to view rect r; dashed: DASH on, DASH_GAP off.
local function thick_line(self, x0, y0, x1, y1, t, r, dashed)
  local dx, dy = x1 - x0, y1 - y0
  local len = sqrt(dx * dx + dy * dy)
  local n = math.max(1, math.ceil(len))
  -- the squares' bounds first: nothing to do when the line misses r
  local bx0, by0 = min(x0, x1) - t, min(y0, y1) - t
  if not G.intersect({ x = bx0, y = by0, w = math.abs(dx) + 2 * t, h = math.abs(dy) + 2 * t }, r) then return end
  local period = M.DASH + M.DASH_GAP
  local h = t / 2
  for k = 0, n do
    local s = len * k / n
    if not dashed or s % period < M.DASH then
      local i = G.intersect({ x = floor(x0 + dx * k / n - h + 0.5), y = floor(y0 + dy * k / n - h + 0.5), w = t, h = t }, r)
      if i then self.bb:paintRect(i.x, i.y, i.w, i.h, self.mark) end
    end
  end
end

-- A filled disc of radius rad round view point (cx, cy), clipped to r.
local function disc(self, cx, cy, rad, color, r)
  for yy = -rad, rad do
    local half = floor(sqrt(rad * rad - yy * yy) + 0.5)
    local i = G.intersect({ x = floor(cx + 0.5) - half, y = floor(cy + 0.5) + yy, w = 2 * half + 1, h = 1 }, r)
    if i then self.bb:paintRect(i.x, i.y, i.w, i.h, color) end
  end
end

-- The view point of canvas point (x, y) shifted by (dx, dy).
local function vpt(cam, x, y, dx, dy)
  local sx, sy = C.to_screen(cam, x + dx, y + dy)
  return sx - cam.ox, sy - cam.oy
end

-- A card's selection outline at offset (dx, dy), clipped to view rect r:
-- round its paint rect, turned with a tilted card.
local function mark_card(self, cam, card, dx, dy, r, dashed)
  if not G.tilted(card) then return mark(self, card_rect(cam, card, dx, dy), r, dashed) end
  local t = M.MARK_W
  local q = Tl.outline(card, nil, M.MARK_GAP + t / 2)
  for k = 1, 4 do
    local a, b = q[k], q[k % 4 + 1]
    local x0, y0 = vpt(cam, a.x, a.y, dx, dy)
    local x1, y1 = vpt(cam, b.x, b.y, dx, dy)
    thick_line(self, x0, y0, x1, y1, t, r, dashed)
  end
end

-- The rotate handle of a card at offset (dx, dy): a stem from the middle of
-- its top edge to a ring with a dot, turned with the card.
local function knob(self, cam, card, dx, dy, r)
  local ax, ay, bx, by = Tl.stem(card)
  local x0, y0 = vpt(cam, ax, ay, dx, dy)
  local x1, y1 = vpt(cam, bx, by, dx, dy)
  -- the stem stops at the ring
  local len = sqrt((x1 - x0) ^ 2 + (y1 - y0) ^ 2)
  if len > Tl.KNOB_R then
    local f = (len - Tl.KNOB_R) / len
    thick_line(self, x0, y0, x0 + (x1 - x0) * f, y0 + (y1 - y0) * f, Tl.LINE_W, r, false)
  end
  disc(self, x1, y1, Tl.KNOB_R, self.mark, r)
  disc(self, x1, y1, Tl.KNOB_R - Tl.LINE_W, self.white, r)
  disc(self, x1, y1, Tl.DOT_R, self.mark, r)
end

--- The canvas rect card covers at offset (dx, dy) with its selection outline,
--- and with its rotate handle when `with_knob`.
function M.reach(card, dx, dy, with_knob)
  dx, dy = dx or 0, dy or 0
  local out = G.inflate(card.pb or G.paint_box(card), M.MARK_REACH)
  if G.tilted(card) then
    -- the turned outline, one px more for the rounding of its squares
    local o = G.bounds_of(card, G.inflate(G.paint_rect(card), M.MARK_REACH))
    out = G.union(out, G.outward(G.inflate(o, 1)))
  end
  if with_knob then out = G.union(out, Tl.reach(card)) end
  out.x, out.y = out.x + dx, out.y + dy
  return out
end

--- Composes view rect r (whole px) of self.bb at camera cam.
function View:compose(cam, r, st)
  if G.empty(r) then return end
  self.bb:paintRect(r.x, r.y, r.w, r.h, self.white)
  local cr = C.rect_to_canvas(cam, { x = r.x + cam.ox, y = r.y + cam.oy, w = r.w, h = r.h })
  local L = self.lifted
  local skip = {}
  if L then for _, id in ipairs(L.ids) do skip[id] = true end end
  for _, card in ipairs(S.query(self.scene, cr)) do
    if not skip[card.id] then draw_card(self, cam, card, r, st, 0, 0) end
  end
  local sel = self.selected and S.get(self.scene, self.selected)
  if sel and not skip[sel.id] then mark_card(self, cam, sel, 0, 0, r, true) end
  if self.overlay then self.overlay(self.bb, cam, r) end
  if L then
    local dx, dy = L.dx or 0, L.dy or 0
    for _, id in ipairs(L.ids) do
      local card = S.get(self.scene, id)
      if card then
        draw_card(self, cam, card, r, st, dx, dy)
        mark_card(self, cam, card, dx, dy, r, false)
      end
    end
  end
  if sel and self.knob then
    local dx, dy = 0, 0
    if skip[sel.id] then dx, dy = L.dx or 0, L.dy or 0 end
    knob(self, cam, sel, dx, dy, r)
  end
  local x, bmp = self.cross, self.cross_bb
  if x and bmp then M.blit_at(self.bb, bmp, cam, x.x, x.y, r) end
  st.strips = st.strips + 1
end

local function stats() return { strips = 0, blits = 0, missing = {}, seen = {}, full = false } end

function View:full(cam)
  local W, H = floor(cam.w), floor(cam.h)
  self:alloc(W, H)
  local st = stats()
  st.full = true
  self.cam = copy_cam(cam)
  self:compose(self.cam, { x = 0, y = 0, w = W, h = H }, st)
  return st
end

function View:pan_to(cam)
  if not self.bb or not self.cam then return self:full(cam) end
  -- Lifted cards move with the hand, not with the content: compose all.
  if self.lifted then return self:full(cam) end
  local sh = X.shift(self.cam, cam)
  if sh.full then return self:full(cam) end
  local st = stats()
  if not sh.keep then
    self.cam = copy_cam(cam)
    return st
  end
  local k = sh.keep
  -- The spare gets the kept part at its new place, then becomes the view.
  self.spare:blitFrom(self.bb, k.dx, k.dy, k.sx, k.sy, k.w, k.h)
  self.bb, self.spare = self.spare, self.bb
  self.cam = copy_cam(cam)
  for _, r in ipairs(sh.strips) do self:compose(self.cam, r, st) end
  return st
end

--- Composes view rect r again at the current camera (a card was rendered).
function View:area(r)
  local st = stats()
  if not self.bb or not self.cam then return st end
  local W, H = self.bb:getWidth(), self.bb:getHeight()
  local c = G.intersect(G.outward(r), { x = 0, y = 0, w = W, h = H })
  if c then self:compose(self.cam, c, st) end
  return st
end

--- The view rect of canvas rect cr at the current camera, or nil.
function View:view_rect(cr)
  if not self.cam or G.empty(cr) then return nil end
  local s = C.rect_to_screen(self.cam, cr)
  return G.intersect({ x = s.x - self.cam.ox, y = s.y - self.cam.oy, w = s.w, h = s.h },
    { x = 0, y = 0, w = floor(self.cam.w), h = floor(self.cam.h) })
end

return M
