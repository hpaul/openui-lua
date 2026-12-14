--[[
The canvas card bitmap cache (plan §5.2): one grey bitmap per card, of the
card's paint rect (layout box + bleed, plan §17), so panning blits bitmaps
instead of laying cards out and drawing them again. Least recently used
bitmaps go first once the cache holds more than its byte budget; cards on
screen are never evicted.

    local cache = require("koreader.canvas.cache")
    local c = cache.new{
      budget = 32 * 1024 * 1024,                 -- bytes (BUDGET)
      render = function(card) return bb, bytes end, -- or nil, why
      free = function(bb) bb:free() end,
      tilt = function(card, bb) return tbb, bytes end, -- optional (see below)
    }
    c:get(card)            -- the bitmap of the card as it is now, or nil; and
                           -- true when it is the turned bitmap of a tilted card
    c:render(card)         -- render it now (and keep it); bb, or nil and why
    c:invalidate(id)       -- the card changed: its bitmap is dropped
    c:trim(pinned)         -- evict until within budget; pinned[id] stays
    c:clear()              -- free everything (the app closes)
    c:stats()              -- { count, bytes, hits, misses, renders, evicted, failed }

A bitmap belongs to a card version: the card's layout width and its page's
`rev` (the host bumps page.rev when what the card shows changes). A get with
another version is a miss, and the stale bitmap is freed.

A tilted card (plan §19, phase P9) keeps its upright bitmap and, made from
it by `tilt` at the first get, a turned bitmap of its paint box (the host:
koreader.canvas.card tilt). The turned bitmap's key is the angle and the
fractions of the card's x and y (they decide how the paint box rounds), so a
turn or a move by part of a pixel makes a new one from the upright bitmap
(one C call, no layout), and a move by whole pixels keeps it. A tilt that
fails is not tried again for that key; the card then shows upright. Without
`tilt`, tilted cards show upright.

Written for this host (plan §5.2 names Ink Away's Scene:card as the model;
no code is copied from it). No KOReader module is required here:
the host passes render and free, so tests run it with fake bitmaps.
]]

local G = require("eink.canvas.geom")

local M = {}

M.BUDGET = 32 * 1024 * 1024 -- bytes, about 18 screen-sized grey cards (plan §5.2)

local Cache = {}
Cache.__index = Cache

function M.new(opts)
  opts = opts or {}
  local self = setmetatable({}, Cache)
  self.budget = opts.budget or M.BUDGET
  self.render_fn = opts.render
  self.free_fn = opts.free or function(bb) if bb and bb.free then bb:free() end end
  self.tilt_fn = opts.tilt
  self.entries = {} -- id -> { ver, bb, bytes, used, tilt = { key, bb, bytes } or nil }
  self.bytes = 0
  self.clock = 0
  self.n = { hits = 0, misses = 0, renders = 0, evicted = 0, failed = 0, tilts = 0, tilt_failed = 0 }
  return self
end

--- The version a bitmap of `card` must have.
function M.version(card)
  local page = card.page
  return tostring(card.w) .. "x" .. tostring(card.h) .. "/" .. tostring(page and page.rev or 0)
end

--- The key a turned bitmap of `card` must have, or nil when it is upright.
function M.tilt_key(card)
  if not G.tilted(card) then return nil end
  return string.format("%.9g@%.9g,%.9g", card.rot, card.x % 1, card.y % 1)
end

local function drop_tilt(self, e)
  local t = e.tilt
  if not t then return end
  e.tilt = nil
  self.bytes = self.bytes - (t.bytes or 0)
  if t.bb then pcall(self.free_fn, t.bb) end
end

function Cache:drop(id)
  local e = self.entries[id]
  if not e then return end
  self.entries[id] = nil
  drop_tilt(self, e)
  self.bytes = self.bytes - e.bytes
  pcall(self.free_fn, e.bb)
end
Cache.invalidate = Cache.drop

-- The turned bitmap of tilted card `card` for entry e, made when missing; nil
-- when it cannot be made (the upright one is shown).
local function turned(self, e, card, key)
  local t = e.tilt
  if t and t.key ~= key then
    drop_tilt(self, e)
    t = nil
  end
  if not t then
    local ok, tb, bytes = pcall(self.tilt_fn, card, e.bb)
    if ok and tb then
      t = { key = key, bb = tb, bytes = bytes or 0 }
      self.bytes = self.bytes + t.bytes
      self.n.tilts = self.n.tilts + 1
    else
      t = { key = key, why = ok and tostring(bytes or "no bitmap") or tostring(tb) }
      self.n.tilt_failed = self.n.tilt_failed + 1
    end
    e.tilt = t
  end
  return t.bb
end

function Cache:get(card)
  local e = self.entries[card.id]
  if e and e.ver ~= M.version(card) then
    self:drop(card.id)
    e = nil
  end
  if not e then
    self.n.misses = self.n.misses + 1
    return nil
  end
  self.clock = self.clock + 1
  e.used = self.clock
  self.n.hits = self.n.hits + 1
  local key = self.tilt_fn and M.tilt_key(card)
  if not key then
    drop_tilt(self, e)
    return e.bb, false
  end
  local tb = turned(self, e, card, key)
  if tb then return tb, true end
  return e.bb, false
end

--- Why the card's turned bitmap could not be made, or nil.
function Cache:tiltError(id)
  local e = self.entries[id]
  return e and e.tilt and e.tilt.why or nil
end

--- Keeps bitmap bb (bytes) as card's, replacing an older one.
function Cache:put(card, bb, bytes)
  self:drop(card.id)
  self.clock = self.clock + 1
  self.entries[card.id] = { ver = M.version(card), bb = bb, bytes = bytes or 0, used = self.clock }
  self.bytes = self.bytes + (bytes or 0)
end

--- Renders card now and keeps the bitmap. The render may change the card's
--- size (its layout gave another height), so the version is read after it.
function Cache:render(card)
  if not self.render_fn then return nil, "no renderer" end
  local ok, bb, bytes = pcall(self.render_fn, card)
  if not ok or not bb then
    self.n.failed = self.n.failed + 1
    return nil, ok and (bytes or "no bitmap") or tostring(bb)
  end
  self.n.renders = self.n.renders + 1
  self:put(card, bb, bytes)
  return bb
end

--- Evicts the least recently used bitmaps until the cache is within its
--- budget. Cards in `pinned` (id -> true) stay, even over budget.
function Cache:trim(pinned)
  pinned = pinned or {}
  while self.bytes > self.budget do
    local oldest, at
    for id, e in pairs(self.entries) do
      if not pinned[id] and (not at or e.used < at) then oldest, at = id, e.used end
    end
    if not oldest then break end
    self:drop(oldest)
    self.n.evicted = self.n.evicted + 1
  end
end

function Cache:clear()
  for id in pairs(self.entries) do self:drop(id) end
end

function Cache:has(id) return self.entries[id] ~= nil end

function Cache:stats()
  local count = 0
  for _ in pairs(self.entries) do count = count + 1 end
  return { count = count, bytes = self.bytes, hits = self.n.hits, misses = self.n.misses,
    renders = self.n.renders, evicted = self.n.evicted, failed = self.n.failed,
    tilts = self.n.tilts, tilt_failed = self.n.tilt_failed }
end

return M
