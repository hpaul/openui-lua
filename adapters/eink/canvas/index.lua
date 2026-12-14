--[[
A uniform-grid spatial index of rectangles (the cards' paint boxes).

  local I = require("eink.canvas.index")
  local ix = I.new{ cell = 512 }
  I.put(ix, id, rect)        -- insert or move; a bad rect removes the id
  I.remove(ix, id)
  I.get(ix, id)              -- the stored rect, or nil
  I.query(ix, rect, out)     -- ids whose rect overlaps `rect` (positive area)
  I.at(ix, x, y, out)        -- ids whose rect contains the point
  I.count(ix)

Results are lists of ids in no particular order; the scene sorts them by z.
`out`, when given, is cleared and reused, so hot loops make no garbage.

Each rect is listed in every grid cell it touches. A query looks at the cells
the query rect touches and checks each candidate's rect exactly, so the result
is the same as a linear scan (tests/canvas_index.lua proves it). A query that
would visit more than SCAN_CELLS cells scans every rect instead, and so does a
rect that would touch more than MAX_CELLS cells (it is kept on a "big" list).

Measured (plan §8): CELL = 512 px gave 0.0026 ms per query for 5,000 cards
against 0.155 ms for a linear scan.

Pure Lua: no globals, no host calls; bad input is ignored, never raised.
]]

local G = require("eink.canvas.geom")

local I = {}

local floor, min, max = math.floor, math.min, math.max

I.CELL = 512          -- px per grid cell
I.MAX_CELLS = 4096    -- a rect touching more cells than this goes on the big list
I.SCAN_CELLS = 4096   -- a query touching more cells than this scans every rect
I.LIMIT = 100000      -- most rects held; more are refused

-- Cell keys: (cy + OFF) * SPAN + (cx + OFF). With coordinates up to 1e8 and
-- cells of at least 16 px the cell numbers stay below OFF.
local OFF = 2 ^ 23
local SPAN = 2 ^ 24

function I.new(t)
  t = type(t) == "table" and t or {}
  local cell = G.num(t.cell)
  if not cell or cell < 16 then cell = I.CELL end
  return { cell = cell, rects = {}, cells = {}, big = {}, n = 0, seen = {} }
end

local function span(ix, r)
  local c = ix.cell
  local cx0, cy0 = floor(r.x / c), floor(r.y / c)
  -- A rect ending exactly on a cell edge does not touch the next cell.
  local cx1 = floor((r.x + r.w) / c)
  local cy1 = floor((r.y + r.h) / c)
  if (r.x + r.w) / c == cx1 and cx1 > cx0 then cx1 = cx1 - 1 end
  if (r.y + r.h) / c == cy1 and cy1 > cy0 then cy1 = cy1 - 1 end
  return cx0, cy0, cx1, cy1
end

local function unlink(ix, id, r)
  if ix.big[id] then
    ix.big[id] = nil
    return
  end
  local cx0, cy0, cx1, cy1 = span(ix, r)
  for cy = cy0, cy1 do
    for cx = cx0, cx1 do
      local key = (cy + OFF) * SPAN + (cx + OFF)
      local bucket = ix.cells[key]
      if bucket then
        bucket[id] = nil
        if next(bucket) == nil then ix.cells[key] = nil end
      end
    end
  end
end

function I.remove(ix, id)
  local r = ix.rects[id]
  if not r then return false end
  unlink(ix, id, r)
  ix.rects[id] = nil
  ix.n = ix.n - 1
  return true
end

function I.put(ix, id, rect)
  if id == nil or id ~= id then return false end
  local r = G.check(rect)
  if not r then
    I.remove(ix, id)
    return false
  end
  local old = ix.rects[id]
  if old then
    unlink(ix, id, old)
  else
    if ix.n >= I.LIMIT then return false end
    ix.n = ix.n + 1
  end
  ix.rects[id] = r
  local cx0, cy0, cx1, cy1 = span(ix, r)
  if (cx1 - cx0 + 1) * (cy1 - cy0 + 1) > I.MAX_CELLS then
    ix.big[id] = true
    return true
  end
  for cy = cy0, cy1 do
    for cx = cx0, cx1 do
      local key = (cy + OFF) * SPAN + (cx + OFF)
      local bucket = ix.cells[key]
      if not bucket then
        bucket = {}
        ix.cells[key] = bucket
      end
      bucket[id] = true
    end
  end
  return true
end

function I.get(ix, id)
  return ix.rects[id]
end

function I.count(ix)
  return ix.n
end

local function clear(t)
  for k in pairs(t) do t[k] = nil end
  for i = #t, 1, -1 do t[i] = nil end
end

local function hits(r, q)
  if q.w <= 0 and q.h <= 0 then
    return G.contains(r, q.x, q.y)
  end
  return G.overlaps(r, q, 0) and r.w > 0 and r.h > 0
end

-- Every id whose rect passes `test` against q, by the grid or by a scan.
local function search(ix, q, out)
  out = out or {}
  clear(out)
  local seen = ix.seen
  clear(seen)
  local cx0, cy0, cx1, cy1 = span(ix, q)
  if (cx1 - cx0 + 1) * (cy1 - cy0 + 1) > min(I.SCAN_CELLS, max(64, ix.n * 4)) then
    for id, r in pairs(ix.rects) do
      if hits(r, q) then out[#out + 1] = id end
    end
    return out
  end
  for cy = cy0, cy1 do
    for cx = cx0, cx1 do
      local bucket = ix.cells[(cy + OFF) * SPAN + (cx + OFF)]
      if bucket then
        for id in pairs(bucket) do
          if not seen[id] then
            seen[id] = true
            if hits(ix.rects[id], q) then out[#out + 1] = id end
          end
        end
      end
    end
  end
  for id in pairs(ix.big) do
    if hits(ix.rects[id], q) then out[#out + 1] = id end
  end
  clear(seen)
  return out
end

--- Ids whose rect overlaps `rect` with positive area. A rect of no width and
--- no height is a point: then the ids whose rect contains it.
function I.query(ix, rect, out)
  local q = G.check(rect)
  if not q then
    out = out or {}
    clear(out)
    return out
  end
  return search(ix, q, out)
end

function I.at(ix, x, y, out)
  return I.query(ix, { x = x, y = y, w = 0, h = 0 }, out)
end

return I
