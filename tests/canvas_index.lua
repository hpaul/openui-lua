-- Checks for the uniform-grid spatial index (adapters/eink/canvas/index.lua):
-- on 1,000 random scenes x 100 queries, with negative coordinates, rects
-- spanning many cells, moves and deletes, the grid gives exactly the ids a
-- linear scan gives. Also points, huge queries (the scan path), huge rects
-- (the big list) and junk input.
--
-- Usage: luajit tests/canvas_index.lua   or   lua tests/canvas_index.lua

local function script_dir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return path:match("^(.*)/[^/]*$") or "."
end
package.path = script_dir() .. "/?.lua;" .. package.path

local L = require("canvas_lib")
local I = require("eink.canvas.index")

local S = L.suite("canvas_index")
local ok = S.ok

-- The oracle, written out on its own: positive-area overlap (open
-- intervals) for a rect query; containment [x, x + w) for a point query.
local function oracle(rects, q)
  local out = {}
  local point = q.w <= 0 and q.h <= 0
  for id, r in pairs(rects) do
    local hit
    if point then
      hit = q.x >= r.x and q.x < r.x + r.w and q.y >= r.y and q.y < r.y + r.h
    else
      hit = r.w > 0 and r.h > 0 and r.x < q.x + q.w and q.x < r.x + r.w and r.y < q.y + q.h and q.y < r.y + r.h
    end
    if hit then out[#out + 1] = id end
  end
  return out
end

local function same(a, b)
  if #a ~= #b then return false end
  local set = {}
  for _, v in ipairs(a) do set[v] = (set[v] or 0) + 1 end
  for _, v in ipairs(b) do
    if not set[v] then return false end
    set[v] = set[v] - 1
    if set[v] == 0 then set[v] = nil end
  end
  return next(set) == nil
end

local function random_rect(r)
  local kind = r.f()
  if kind < 0.05 then -- spans many cells
    return { x = r.int(-6000, 2000), y = r.int(-6000, 2000), w = r.int(2000, 9000), h = r.int(2000, 9000) }
  elseif kind < 0.1 then -- zero size
    return { x = r.int(-3000, 3000), y = r.int(-3000, 3000), w = r.int(0, 1) * 300, h = 0 }
  elseif kind < 0.2 then -- on cell edges
    return { x = r.int(-6, 6) * 512, y = r.int(-6, 6) * 512, w = r.int(1, 3) * 512, h = r.int(1, 3) * 512 }
  end
  return { x = r.num(-4000, 4000), y = r.num(-4000, 4000), w = r.num(1, 1300), h = r.num(1, 1300) }
end

do
  local r = L.rng(101)
  local bad, queries = 0, 0
  for scene = 1, 1000 do
    local ix = I.new{ cell = r.pick({ 512, 512, 256, 1024 }) }
    local rects = {}
    local n = r.int(0, 60)
    for k = 1, n do
      local rect = random_rect(r)
      I.put(ix, k, rect)
      rects[k] = rect
    end
    -- Moves and deletes.
    for _ = 1, r.int(0, 20) do
      local k = r.int(1, math.max(1, n))
      if r.f() < 0.5 then
        local rect = random_rect(r)
        I.put(ix, k, rect)
        rects[k] = rect
      else
        I.remove(ix, k)
        rects[k] = nil
      end
    end
    local count = 0
    for _ in pairs(rects) do count = count + 1 end
    if I.count(ix) ~= count then bad = bad + 1 end
    local buf = {}
    for qi = 1, 100 do
      local q
      if qi % 10 == 0 then
        q = { x = r.num(-5000, 5000), y = r.num(-5000, 5000), w = 0, h = 0 }
      elseif qi % 25 == 0 then
        q = { x = -1e6, y = -1e6, w = 2e6, h = 2e6 } -- the scan path
      else
        q = random_rect(r)
        if q.w == 0 and q.h == 0 then q.w = 1 end
      end
      local got = I.query(ix, q, buf)
      queries = queries + 1
      if not same(got, oracle(rects, q)) then
        bad = bad + 1
        if bad < 4 then print("  scene " .. scene .. " query " .. qi .. ": " .. #got .. " vs " .. #oracle(rects, q)) end
      end
    end
  end
  ok("grid equals the linear scan on " .. queries .. " queries", bad == 0, bad)
end

do -- the big list and the point helper
  local ix = I.new()
  I.put(ix, "huge", { x = -5e6, y = -5e6, w = 1e7, h = 1e7 })
  I.put(ix, "small", { x = 10, y = 10, w = 5, h = 5 })
  ok("a huge rect goes on the big list", ix.big["huge"] == true)
  ok("the big list answers queries", same(I.at(ix, 12, 12), { "huge", "small" }))
  ok("a point outside the small rect", same(I.at(ix, 16, 16), { "huge" }))
  I.remove(ix, "huge")
  ok("removing from the big list", same(I.at(ix, 12, 12), { "small" }) and I.count(ix) == 1)
  I.put(ix, "small", { x = 1000, y = 1000, w = 5, h = 5 })
  ok("a move leaves no trace in old cells", #I.at(ix, 12, 12) == 0 and #I.at(ix, 1002, 1002) == 1)
  local cells = 0
  for _ in pairs(ix.cells) do cells = cells + 1 end
  ok("empty cells are freed", cells == 1, cells)
end

do -- junk never raises; a bad rect removes the id
  local ix = I.new{ cell = 0 / 0 }
  local raised = 0
  for _, j in ipairs(L.JUNK) do
    local good = pcall(function()
      I.put(ix, "a", { x = j, y = 0, w = 10, h = 10 })
      I.put(ix, j, { x = 0, y = 0, w = 10, h = 10 })
      I.query(ix, { x = j, y = j, w = j, h = j })
      I.query(ix, j)
      I.at(ix, j, j)
      I.remove(ix, j)
    end)
    if not good then raised = raised + 1 end
  end
  ok("junk input never raises", raised == 0, raised)
  I.put(ix, "b", { x = 0, y = 0, w = 10, h = 10 })
  I.put(ix, "b", { x = 0 / 0, y = 0, w = 10, h = 10 })
  ok("a bad rect removes the id", I.get(ix, "b") == nil)
  ok("bad cell size falls back", ix.cell == I.CELL)
end

S.done()
