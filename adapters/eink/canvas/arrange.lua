--[[
Puts a list of cards on the canvas in columns (plan §1.3: the paper's pages
copied onto the canvas; a test canvas of fixture pages). Each card goes into
the column whose bottom is highest so far (ties: the leftmost), CARD_GAP
under the card above it, so columns of mixed heights stay even.

  local A = require("eink.canvas.arrange")
  local spots = A.columns(cards, { x =, y =, cols =, col_w =, gap = })
  -- cards: { { w =, h =, bleed = { l, t, r, b } }, ... } (layout size and
  --   paint margins, as eink.canvas.scene keeps them)
  -- spots[i] = { x =, y = }: card i's layout top left, whole units
  A.right_of(scene, gap)   -- x, y: where a new group of columns starts, right
                           -- of everything on the canvas (0, 0 when empty)

Paint boxes (layout box + bleed) never overlap and keep `gap` between them:
the column width is col_w (default: the widest paint box), columns are gap
apart. opts.x, opts.y is the top left of the first column's first paint box.

Pure Lua: no globals, no host calls; bad sizes count as 0, nothing raises.
]]

local bleed = require("eink.bleed")
local S = require("eink.canvas.scene")

local A = {}

local floor, ceil, max = math.floor, math.ceil, math.max

A.COLS = 3

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function n0(v) return finite(v) and v or 0 end

-- The paint size and the bleed's left/top of card c.
local function paint_size(c)
  local b = type(c) == "table" and type(c.bleed) == "table" and c.bleed or {}
  local l, t, r, bb = max(0, n0(b.l)), max(0, n0(b.t)), max(0, n0(b.r)), max(0, n0(b.b))
  local w = type(c) == "table" and max(0, n0(c.w)) or 0
  local h = type(c) == "table" and max(0, n0(c.h)) or 0
  return ceil(w + l + r), ceil(h + t + bb), ceil(l), ceil(t)
end

function A.columns(cards, opts)
  opts = type(opts) == "table" and opts or {}
  cards = type(cards) == "table" and cards or {}
  local gap = finite(opts.gap) and max(0, opts.gap) or bleed.CARD_GAP
  local cols = finite(opts.cols) and max(1, floor(opts.cols)) or A.COLS
  local x0, y0 = floor(n0(opts.x)), floor(n0(opts.y))
  local col_w = finite(opts.col_w) and opts.col_w or nil
  if not col_w then
    col_w = 0
    for _, c in ipairs(cards) do col_w = max(col_w, (paint_size(c))) end
  end
  col_w = ceil(max(0, col_w))
  local bottoms = {}
  for k = 1, cols do bottoms[k] = y0 end
  local spots = {}
  for i, c in ipairs(cards) do
    local _, ph, l, t = paint_size(c)
    local k = 1
    for j = 2, cols do
      if bottoms[j] < bottoms[k] then k = j end
    end
    local px, py = x0 + (k - 1) * (col_w + gap), bottoms[k]
    spots[i] = { x = px + l, y = py + t }
    bottoms[k] = py + ph + gap
  end
  return spots
end

function A.right_of(scene, gap)
  gap = finite(gap) and gap or bleed.CARD_GAP
  local b = type(scene) == "table" and S.bounds(scene) or nil
  if not b then return 0, 0 end
  return ceil(b.x + b.w + gap), floor(b.y)
end

return A
