--[[
Batching for slow e-ink screens (docs/eink/refresh-policy.md).

The host feeds every changeset from the session into the batcher and asks it
on a timer whether a batch is due. Rules:

  1. The first visible content is drawn right away.
  2. While the model streams, content is drawn at most once per `interval`.
  3. After the stream ends, user input (press, write) is drawn right away.
  4. The batch that ends the stream is `final`: the host follows it with one
   full refresh to clear ghosting.

Between batches the host may draw a small pen mark with a fast refresh, so
the reader sees the answer is still being written.

  local batcher = require("eink.batcher")
  local b = batcher.new{ interval = 1.5 }
  b:add(session:push(chunk))
  if b:due(now) then
    local merged, final = b:take(now, has_visible_content)
    local rect = batcher.region(old_boxes, new_boxes, merged, pad)
  end

Pure Lua: no host calls, no globals. `now` is any clock in seconds.
]]

local B = {}
B.__index = B

function B.new(opts)
  opts = opts or {}
  return setmetatable({
    interval = opts.interval or 1.5,
    added = {}, changed = {}, removed = {},
    dirty = false, -- changes wait to be drawn
    shown = false, -- visible content was drawn once
    stable = false, -- the stream has ended
    ending = false, -- the stream ended since the last batch
    last = nil, -- time of the last batch
    batches = 0,
  }, B)
end

--- Merges one changeset. A node added and removed inside one batch was
--- never drawn, so it drops out.
function B:add(ch)
  for _, id in ipairs(ch.added or {}) do
    self.added[id] = true
    self.dirty = true
  end
  for _, id in ipairs(ch.changed or {}) do
    if not self.added[id] then self.changed[id] = true end
    self.dirty = true
  end
  for _, id in ipairs(ch.removed or {}) do
    if self.added[id] then
      self.added[id] = nil
    else
      self.removed[id] = true
    end
    self.changed[id] = nil
    self.dirty = true
  end
  if ch.stable and not self.stable then self.ending = true end
  self.stable = ch.stable and true or false
end

--- True when the host should draw a batch now.
function B:due(now)
  if self.ending then return true end
  if not self.dirty then return false end
  if not self.shown or self.stable then return true end
  return now - (self.last or now) >= self.interval
end

local function keys(set)
  local list = {}
  for id in pairs(set) do list[#list + 1] = id end
  table.sort(list)
  return list
end

--- Takes the merged changes and starts a new batch. `visible` tells whether
--- the host had anything to draw; until it had, rule 1 keeps every batch due.
--- Returns the merged changeset and whether this batch ends the stream.
function B:take(now, visible)
  local merged = { added = keys(self.added), changed = keys(self.changed), removed = keys(self.removed),
    stable = self.stable }
  local final = self.ending
  self.added, self.changed, self.removed = {}, {}, {}
  self.dirty, self.ending = false, false
  if visible then self.shown = true end
  self.last = now
  self.batches = self.batches + 1
  return merged, final
end

--- The one rectangle to refresh for a batch: the old and new boxes of every
--- node in `merged`, of every node that moved or changed size, and of every
--- box that appeared or went away (place-holding outlines have no node).
--- Returns { x, y, w, h } padded by `pad`, or nil when nothing shows.
function B.region(old, new, merged, pad)
  local x0, y0, x1, y1
  local function grow(b)
    if not b then return end
    x0 = x0 and math.min(x0, b.x) or b.x
    y0 = y0 and math.min(y0, b.y) or b.y
    x1 = x1 and math.max(x1, b.x + b.w) or b.x + b.w
    y1 = y1 and math.max(y1, b.y + b.h) or b.y + b.h
  end
  for _, list in ipairs({ merged.added, merged.changed, merged.removed }) do
    for _, id in ipairs(list) do
      grow(old[id])
      grow(new[id])
    end
  end
  for id, b in pairs(new) do
    local o = old[id]
    if not o then
      grow(b)
    elseif o.x ~= b.x or o.y ~= b.y or o.w ~= b.w or o.h ~= b.h then
      grow(o)
      grow(b)
    end
  end
  for id, o in pairs(old) do
    if not new[id] then grow(o) end
  end
  if not x0 then return nil end
  pad = pad or 0
  return { x = x0 - pad, y = y0 - pad, w = x1 - x0 + 2 * pad, h = y1 - y0 + 2 * pad }
end

return B
