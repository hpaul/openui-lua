--[[
Removing cards from the canvas (decision D18: the user may remove Claude's
marks, and the user's own; Claude never removes the user's ink): which cards
go together, the question the user is asked, where the delete mark (a hand
drawn cross) of the selected card sits and what a tap on it hits, and what
an eraser stroke on a card means beyond the ink it rubbed out.

  local RM = require("eink.canvas.remove")
  RM.plan(scene, id)              -- { id, answers... }: the card and every card
                                  -- that answers it (from = it, D15), and their
                                  -- answers in turn; {} when id is not there
  RM.question(n)                  -- the confirmation text for a card with n answers
  RM.cross_rect(r, view)          -- the delete mark's tap target: a HIT x HIT screen
                                  -- rect centred on the top-right corner of screen
                                  -- rect r (the selection outline), moved inside
                                  -- `view` and onto ROW px rows; nil when the view
                                  -- is smaller than HIT (a hit: geom contains)
  RM.cross_at(x, y, view)         -- the same target centred on screen point x, y
                                  -- (a tilted card's turned top-right corner)
  RM.touches(points, rects, tol)  -- whether any point { x, y } lies within tol of
                                  -- any rect (an eraser path over a card's items)
  RM.erase{ content =, erased =, touched = }
                                  -- "ask" when an eraser stroke on a card with
                                  -- Claude's text or components (content) took no
                                  -- ink but went over its items (touched): the
                                  -- user rubs out the card itself; else nil (the
                                  -- ink it took is gone at once, as before)
  RM.emptied(answers)             -- an ink card whose last ink was rubbed out:
                                  -- "ask" when cards answer it (they would go too),
                                  -- else "remove" (at once, as before)

Deleting a card that answers another keeps the card it answers (the user's
writing); deleting a card takes its answers along, so no answer is left
pointing at a card that is gone. Nothing below moves up (no pull-up).

Pure Lua: no globals, no host calls; nothing raises on bad input.
]]

local S = require("eink.canvas.scene")
local G = require("eink.canvas.geom")

local M = {}

local floor, max, min = math.floor, math.max, math.min

--- Named sizes (px, screen).
M.T = {
  HIT = 64,    -- the delete mark's tap target (a finger's width on this panel)
  CROSS = 30,  -- the hand-drawn cross inside it
  ROW = 16,    -- the panel driver's refresh rows (plan §5.3): the target sits on them
}

--- The confirmation strings (the hand-drawn banner of koreader.chrome ask, as Clear).
M.ASK = "Delete this card?"
M.ASK_ANSWER = "Delete this card and its answer?"
M.ASK_ANSWERS = "Delete this card and its %d answers?"
M.DELETE = "Delete"
M.KEEP = "Keep"

local finite = G.num

function M.plan(scene, id)
  if type(scene) ~= "table" or id == nil or not S.get(scene, id) then return {} end
  local out, seen = { id }, { [id] = true }
  local i = 1
  while i <= #out do
    for _, a in ipairs(S.linked(scene, out[i])) do
      if not seen[a] then
        seen[a] = true
        out[#out + 1] = a
      end
    end
    i = i + 1
  end
  return out
end

function M.question(n)
  n = finite(n) and floor(n) or 0
  if n <= 0 then return M.ASK end
  if n == 1 then return M.ASK_ANSWER end
  return string.format(M.ASK_ANSWERS, n)
end

function M.cross_rect(r, view)
  r = G.check(r)
  if not r then return nil end
  return M.cross_at(r.x + r.w, r.y, view)
end

function M.cross_at(cx, cy, view)
  cx, cy, view = finite(cx), finite(cy), G.check(view)
  if not cx or not cy or not view then return nil end
  local n, row = M.T.HIT, M.T.ROW
  if view.w < n or view.h < n then return nil end
  local x = cx - n / 2
  local y = cy - n / 2
  x = max(view.x, min(view.x + view.w - n, x))
  y = max(view.y, min(view.y + view.h - n, y))
  -- Onto the rows (the view's top left is on them, plan §5.3).
  x = view.x + floor((x - view.x) / row) * row
  y = view.y + floor((y - view.y) / row) * row
  return { x = x, y = y, w = n, h = n }
end

function M.touches(points, rects, tol)
  if type(points) ~= "table" or type(rects) ~= "table" then return false end
  tol = finite(tol) and max(0, tol) or 0
  local grown = {}
  for _, r in ipairs(rects) do
    r = G.check(r)
    if r then grown[#grown + 1] = G.inflate(r, tol) end
  end
  for _, p in ipairs(points) do
    local x, y = type(p) == "table" and finite(p.x), type(p) == "table" and finite(p.y)
    if x and y then
      for _, r in ipairs(grown) do
        if G.contains(r, x, y) then return true end
      end
    end
  end
  return false
end

function M.erase(o)
  if type(o) ~= "table" then return nil end
  local erased = finite(o.erased) or 0
  if o.content == true and erased <= 0 and o.touched == true then return "ask" end
  return nil
end

function M.emptied(answers)
  if finite(answers) and answers > 0 then return "ask" end
  return "remove"
end

return M
