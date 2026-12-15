--[[
The canvas scene: cards in z-order, with a spatial index of their paint boxes.

  local S = require("eink.canvas.scene")
  local scene = S.new()
  S.card(t)                     -- a clean card record from untrusted t, or nil, why
  S.add(scene, t, z)            -- add a card (on top, or at z); returns it, or nil, why
  S.remove(scene, id)           -- returns the card removed, or nil
  S.get(scene, id)              -- the card, or nil
  S.z(scene, id)                -- its place in the z-order (1 = bottom), or nil
  S.raise(scene, id)            -- put it on top
  S.move(scene, id, x, y)       -- place its layout box's top left
  S.shift(scene, ids, dx, dy)   -- move several cards by the same amount
  S.resize(scene, id, w, h)     -- the size its layout gave it (D6: content-sized)
  S.rotate(scene, id, deg)      -- tilt it (§19)
  S.set_bleed(scene, id, bl)    -- its paint margins { l, t, r, b } (§17)
  S.paint_box(scene, id)        -- its canvas paint box
  S.bounds(scene)               -- union of all paint boxes, or nil
  S.query(scene, rect)          -- cards whose paint box overlaps rect, bottom to top
  S.hit(scene, x, y, tol)       -- the top card under canvas point (x, y), and the
                                -- card-local point (inverse transform, §19)
  S.linked(scene, id)           -- the cards placed as answers to card id (from = id)
  S.sizing(layout, screen_w)    -- a card's sizing from a model's layout hint (§3.8)
  S.full_w(screen_w)            -- FULL: the widest card a hint may ask for
  S.encode(scene, cam)          -- the canvas keys of the index file (§1.4)
  S.decode(t)                   -- a scene and the camera fields from them; never raises

A card (plan §1.2, D6, §17, §19):

  { id = "kobo-17",        -- the same ids as doc pages
    x = 120, y = -640,     -- canvas units: the upright layout box's top left
    w = 560, h = 812,      -- the size its layout gave it; 0 until laid out
    rot = 0,               -- tilt in degrees, about the layout box centre
    size = { min_w =, max_w =, w = }, -- how its layout sizes it: FIT between
                           -- min_w and max_w, or FIXED w (D6)
    bleed = { l, t, r, b },-- paint margins around the layout box, card units
    from = "kobo-16",      -- the card this one answers (D15), or nil
    page = <doc page record>, -- text, ink (card-local), fields, removed, ...
    pb = { x, y, w, h } }  -- derived: the canvas paint box (do not set)

The page record is the one hosts/koreader/doc.lua keeps; the scene stores it
and never looks inside. Card files stay doc.encode_page / decode_page.

Every change bumps scene.rev (cache keys, save debounce). Bad values from
files or the bridge are clamped or dropped, never raised (CLAUDE.md).

Pure Lua: no globals, no host calls.
]]

local G = require("eink.canvas.geom")
local js = require("openui.js")
local I = require("eink.canvas.index")
local bleed = require("eink.bleed")

local S = {}

local floor, min, max = math.floor, math.min, math.max

--- Named limits (plan §1.2).
S.LIMITS = {
  cards = 2000,                    -- cards on one canvas
  card_w = { min = 320, max = 2400 }, -- px, a card's width
  card_h = 20000,                  -- px, a card's height
  coord = 1e7,                     -- |x|, |y| at most
  id = 64,                         -- bytes of an id
  rot = 180,                       -- |rot| at most (any angle: §19)
  rot_hint = 15,                   -- |rotate| a model may ask for (§19)
  bleed = 256,                     -- px of bleed on one side at most
}

--- D6: content-sized cards. FIT between FIT_MIN and FIT_MAX unless a
--- layout hint says otherwise; FULL (S.full_w) is the screen width less two
--- margins, the widest a hint may ask for.
S.FIT_MIN = 320
S.FIT_MAX = 800 -- px, user decision: about two thirds of the screen; a width hint can go wider, up to FULL
S.MARGIN = 48

-- A finite number (any size: the callers clamp), or nil.
local function num(v)
  if not js.is_finite(v) then return nil end
  return v
end

local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

--- FULL: the widest card a layout hint may ask for, the screen width less
--- two margins (1168 px on the 1264 px portrait screen). It follows the
--- screen width it is given, so it changes when the screen turns; inside
--- LIMITS.card_w. `screen_w` defaults to FIT_MAX plus two margins.
function S.full_w(screen_w)
  screen_w = num(screen_w) or (S.FIT_MAX + 2 * S.MARGIN)
  return clamp(floor(screen_w - 2 * S.MARGIN), S.LIMITS.card_w.min, S.LIMITS.card_w.max)
end

local function clean_id(v)
  if js.is_finite(v) then v = tostring(v) end
  if type(v) ~= "string" or #v == 0 or #v > S.LIMITS.id then return nil end
  return v
end

local function clean_size(t)
  local L = S.LIMITS.card_w
  local out = { min_w = S.FIT_MIN, max_w = S.FIT_MAX }
  if type(t) ~= "table" then return out end
  local w, lo, hi = num(t.w), num(t.min_w), num(t.max_w)
  if lo then out.min_w = clamp(floor(lo), L.min, L.max) end
  if hi then out.max_w = clamp(floor(hi), L.min, L.max) end
  if out.max_w < out.min_w then out.max_w = out.min_w end
  if w then out.w = clamp(floor(w), L.min, L.max) end
  return out
end

local function clean_bleed(b)
  local d = bleed.card(600, 400)
  if type(b) ~= "table" then return { l = d.l, t = d.t, r = d.r, b = d.b } end
  local out = {}
  for _, k in ipairs({ "l", "t", "r", "b" }) do
    local v = num(b[k])
    out[k] = v and clamp(v, 0, S.LIMITS.bleed) or d[k]
  end
  return out
end

--- A clean card from untrusted `t`: coordinates clamped, sizes clamped, the
--- angle normalized, unknown fields dropped (except `page`, kept as given
--- when it is a table). Returns nil and a reason when there is no usable id.
function S.card(t)
  if type(t) ~= "table" then return nil, "not a table" end
  local id = clean_id(t.id)
  if not id then return nil, "bad id" end
  local C = S.LIMITS.coord
  local card = {
    id = id,
    x = clamp(num(t.x) or 0, -C, C),
    y = clamp(num(t.y) or 0, -C, C),
    w = clamp(num(t.w) or 0, 0, S.LIMITS.card_w.max),
    h = clamp(num(t.h) or 0, 0, S.LIMITS.card_h),
    rot = G.norm_deg(num(t.rot) or 0),
    size = clean_size(t.size),
    bleed = clean_bleed(t.bleed),
    from = clean_id(t.from),
    page = type(t.page) == "table" and t.page or nil,
  }
  if card.from == id then card.from = nil end
  card.pb = G.paint_box(card)
  return card
end

function S.new(t)
  t = type(t) == "table" and t or {}
  return { v = 1, cards = {}, by_id = {}, rev = 0, index = I.new{ cell = t.cell } }
end

local function reindex(scene, from)
  local cards = scene.cards
  for i = from or 1, #cards do scene.by_id[cards[i].id] = i end
end

local function touch(scene, card)
  card.pb = G.paint_box(card)
  I.put(scene.index, card.id, card.pb)
  scene.rev = scene.rev + 1
end

function S.get(scene, id)
  local i = scene.by_id[id]
  return i and scene.cards[i] or nil
end

function S.z(scene, id)
  return scene.by_id[id]
end

function S.count(scene)
  return #scene.cards
end

--- Adds a card (cleaned by S.card) on top, or at z-place `z`.
function S.add(scene, t, z)
  local card, why = S.card(t)
  if not card then return nil, why end
  if scene.by_id[card.id] then return nil, "duplicate id" end
  if #scene.cards >= S.LIMITS.cards then return nil, "too many cards" end
  local n = #scene.cards
  z = num(z)
  z = z and clamp(floor(z), 1, n + 1) or n + 1
  table.insert(scene.cards, z, card)
  reindex(scene, z)
  touch(scene, card)
  return card
end

function S.remove(scene, id)
  local i = scene.by_id[id]
  if not i then return nil end
  local card = table.remove(scene.cards, i)
  scene.by_id[id] = nil
  reindex(scene, i)
  I.remove(scene.index, id)
  scene.rev = scene.rev + 1
  return card
end

function S.raise(scene, id)
  local i = scene.by_id[id]
  if not i then return false end
  if i == #scene.cards then return true end
  local card = table.remove(scene.cards, i)
  scene.cards[#scene.cards + 1] = card
  reindex(scene, i)
  scene.rev = scene.rev + 1
  return true
end

function S.move(scene, id, x, y)
  local card = S.get(scene, id)
  x, y = num(x), num(y)
  if not card or not x or not y then return false end
  local C = S.LIMITS.coord
  card.x, card.y = clamp(x, -C, C), clamp(y, -C, C)
  touch(scene, card)
  return true
end

function S.shift(scene, ids, dx, dy)
  dx, dy = num(dx), num(dy)
  if type(ids) ~= "table" or not dx or not dy then return 0 end
  local moved = 0
  for _, id in ipairs(ids) do
    local card = S.get(scene, id)
    if card and S.move(scene, id, card.x + dx, card.y + dy) then moved = moved + 1 end
  end
  return moved
end

function S.resize(scene, id, w, h)
  local card = S.get(scene, id)
  w, h = num(w), num(h)
  if not card or not w or not h then return false end
  card.w = clamp(w, 0, S.LIMITS.card_w.max)
  card.h = clamp(h, 0, S.LIMITS.card_h)
  touch(scene, card)
  return true
end

function S.rotate(scene, id, deg)
  local card = S.get(scene, id)
  deg = num(deg)
  if not card or not deg then return false end
  card.rot = G.norm_deg(deg)
  touch(scene, card)
  return true
end

function S.set_bleed(scene, id, bl)
  local card = S.get(scene, id)
  if not card or type(bl) ~= "table" then return false end
  card.bleed = clean_bleed(bl)
  touch(scene, card)
  return true
end

function S.paint_box(scene, id)
  local card = S.get(scene, id)
  return card and G.copy(card.pb) or nil
end

function S.bounds(scene)
  local b
  for _, card in ipairs(scene.cards) do b = G.union(b, card.pb) end
  return b
end

local function by_z(scene, ids)
  local out = {}
  for _, id in ipairs(ids) do
    local i = scene.by_id[id]
    if i then out[#out + 1] = i end
  end
  table.sort(out)
  for k, i in ipairs(out) do out[k] = scene.cards[i] end
  return out
end

--- Cards whose paint box overlaps `rect`, bottom to top.
function S.query(scene, rect)
  return by_z(scene, I.query(scene.index, rect))
end

--- The top card whose layout box, grown by `tol` (card units), holds canvas
--- point (x, y); tilted cards are tested through their inverse transform.
--- Returns the card and the card-local point, or nil.
function S.hit(scene, x, y, tol)
  x, y, tol = num(x), num(y), num(tol) or 0
  if not x or not y then return nil end
  tol = max(0, tol)
  local cands = by_z(scene, I.query(scene.index, { x = x - tol - 1, y = y - tol - 1, w = 2 * tol + 2, h = 2 * tol + 2 }))
  for k = #cands, 1, -1 do
    local on, lx, ly = G.hit_card(cands[k], x, y, tol)
    if on then return cands[k], lx, ly end
  end
  return nil
end

--- The ids of the cards that answer card `id` (their `from` is id), in
--- z-order: they move with it (D15). An answer card's own lift moves only it.
function S.linked(scene, id)
  local out = {}
  for _, card in ipairs(scene.cards) do
    if card.from == id and card.id ~= id then out[#out + 1] = card.id end
  end
  return out
end

-- One CSS width value of a layout hint: "full", "half", "<n>px", "<p>%",
-- or a bare number of px, at most `full` (FULL). Nil when it is none of
-- those.
local function width_value(v, screen_w, full)
  local w
  if type(v) == "number" then
    w = num(v)
  elseif type(v) == "string" then
    v = v:lower():gsub("^%s+", ""):gsub("%s+$", "")
    if v == "full" then
      w = full
    elseif v == "half" then
      w = floor((full - S.MARGIN) / 2)
    else
      local n = v:match("^(%-?[%d%.]+)px$") or v:match("^(%-?[%d%.]+)$")
      local p = v:match("^(%-?[%d%.]+)%%$")
      if n then
        w = num(tonumber(n))
      elseif p then
        p = num(tonumber(p))
        w = p and screen_w * p / 100 or nil
      end
    end
  end
  if w and w > full then w = full end
  return w
end

--- A card's sizing from a model's `layout` hint (plan §3.8, D6, §19): the
--- CSS names width, min-width, max-width (also min_width, max_width) and
--- rotate (degrees). A width may go past FIT_MAX up to FULL (S.full_w of
--- `screen_w`); "full" is FULL, and a wider one is cut to it. Returns the
--- size record, the angle (or nil) and the list of keys that were ignored.
--- Never raises.
function S.sizing(layout, screen_w)
  screen_w = num(screen_w) or (S.FIT_MAX + 2 * S.MARGIN)
  local full = S.full_w(screen_w)
  local size = { min_w = S.FIT_MIN, max_w = S.FIT_MAX }
  local ignored, rot = {}, nil
  if type(layout) ~= "table" then return clean_size(size), nil, ignored end
  local keys = {}
  for k in pairs(layout) do keys[#keys + 1] = tostring(k) end
  table.sort(keys)
  for _, k in ipairs(keys) do
    local v = layout[k]
    if k == "width" then
      local w = width_value(v, screen_w, full)
      if w then size.w = w else ignored[#ignored + 1] = k end
    elseif k == "min-width" or k == "min_width" then
      local w = width_value(v, screen_w, full)
      if w then size.min_w = w else ignored[#ignored + 1] = k end
    elseif k == "max-width" or k == "max_width" then
      local w = width_value(v, screen_w, full)
      if w then size.max_w = w else ignored[#ignored + 1] = k end
    elseif k == "rotate" then
      local d = type(v) == "string" and tonumber((v:gsub("deg%s*$", ""))) or v
      d = num(d)
      if d then
        rot = clamp(d, -S.LIMITS.rot_hint, S.LIMITS.rot_hint)
      else
        ignored[#ignored + 1] = k
      end
    else
      ignored[#ignored + 1] = k
    end
  end
  return clean_size(size), rot, ignored
end

--- The canvas keys of the index file (§1.4). The doc index keeps each
--- page's own keys (kind, file, answer, cont); a host merges these per id.
function S.encode(scene, cam)
  local cards = {}
  for i, c in ipairs(scene.cards) do
    local e = { id = c.id, x = c.x, y = c.y, w = c.w, h = c.h }
    if G.tilted(c) then e.rot = c.rot end
    if c.from then e.from = c.from end
    local s = c.size
    if s and (s.w or s.min_w ~= S.FIT_MIN or s.max_w ~= S.FIT_MAX) then
      e.size = { w = s.w, min_w = s.min_w, max_w = s.max_w }
    end
    cards[i] = e
  end
  local out = { layout = "canvas", cards = cards }
  if type(cam) == "table" then out.cam = { x = cam.x, y = cam.y, scale = cam.scale } end
  return out
end

--- A scene from the canvas keys of an index file (untrusted). Bad entries are
--- dropped (listed in the third result), duplicates keep the first, the
--- count is capped by LIMITS.cards. `pages` (optional) maps id -> page record.
--- Returns the scene, the camera fields (a table, possibly empty) and the
--- list of dropped entries' reasons.
function S.decode(t, pages)
  local scene = S.new()
  local dropped = {}
  if type(t) ~= "table" then return scene, {}, { "not a table" } end
  local list = t.cards
  if type(list) ~= "table" then list = t.pages end
  if type(list) ~= "table" then list = {} end
  for i = 1, #list do
    local e = list[i]
    if type(e) == "table" and type(pages) == "table" and e.page == nil then
      local id = clean_id(e.id)
      local p = id and pages[id]
      if type(p) == "table" then
        local c = {}
        for k, v in pairs(e) do c[k] = v end
        c.page = p
        e = c
      end
    end
    local card, why = S.add(scene, e)
    if not card then dropped[#dropped + 1] = tostring(i) .. ": " .. tostring(why) end
  end
  local cam = {}
  if type(t.cam) == "table" then
    cam.x, cam.y, cam.scale = num(t.cam.x), num(t.cam.y), num(t.cam.scale)
  end
  return scene, cam, dropped
end

return S
