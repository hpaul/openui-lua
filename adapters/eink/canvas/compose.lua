--[[
How the canvas view changes from one camera to the next (plan §5.2, §5.3):
the part of the old view that stays on screen, shifted, and the strips the
shift uncovers, which the host composes from card bitmaps.

  local X = require("eink.canvas.compose")
  local sh = X.shift(old_cam, new_cam)
  sh.dx, sh.dy   -- screen px the content moved (a finger dragging right: dx > 0)
  sh.full        -- true: nothing can be kept (moved a whole view or more,
                 -- a different scale or size, or a shift of part of a pixel)
  sh.keep        -- { sx, sy, dx, dy, w, h }: copy the old view's rect
                 -- (sx, sy, w, h) to (dx, dy) in the new one; nil when full
                 -- or when nothing moved
  sh.strips      -- { { x, y, w, h }, ... }: rects of the new view to compose;
                 -- disjoint, and together with keep's target they cover the
                 -- view exactly (the whole view when full)
  X.snap(cam)    -- rounds the camera's position, so that at scale 1 every
                 -- shift is whole pixels (blits stay exact)

Rects are in view pixels: (0, 0) is the view's top left on the screen (the
camera's ox, oy), whatever the camera's origin. Cameras are those of
eink.canvas.camera: { x, y, scale, w, h, ox, oy }.

Pure Lua: no globals, no host calls; bad cameras give `full`.
]]

local X = {}

local floor, abs = math.floor, math.abs

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function good(cam)
  return type(cam) == "table" and finite(cam.x) and finite(cam.y) and finite(cam.scale) and cam.scale > 0
    and finite(cam.w) and finite(cam.h) and cam.w >= 1 and cam.h >= 1
end

function X.snap(cam)
  if good(cam) and cam.scale == 1 then
    cam.x, cam.y = floor(cam.x + 0.5), floor(cam.y + 0.5)
  end
  return cam
end

function X.shift(old, new)
  if not good(new) then return { dx = 0, dy = 0, full = true, strips = {} } end
  local W, H = floor(new.w), floor(new.h)
  local whole = { { x = 0, y = 0, w = W, h = H } }
  if not good(old) or old.scale ~= new.scale or floor(old.w) ~= W or floor(old.h) ~= H then
    return { dx = 0, dy = 0, full = true, strips = whole }
  end
  local dx = (old.x - new.x) * new.scale
  local dy = (old.y - new.y) * new.scale
  if dx ~= floor(dx) or dy ~= floor(dy) or abs(dx) >= W or abs(dy) >= H then
    return { dx = dx, dy = dy, full = true, strips = whole }
  end
  if dx == 0 and dy == 0 then return { dx = 0, dy = 0, full = false, strips = {} } end
  local kw, kh = W - abs(dx), H - abs(dy)
  local keep = {
    sx = dx < 0 and -dx or 0, sy = dy < 0 and -dy or 0,
    dx = dx > 0 and dx or 0, dy = dy > 0 and dy or 0,
    w = kw, h = kh,
  }
  local strips = {}
  -- The columns the shift uncovered, full height.
  if dx > 0 then
    strips[#strips + 1] = { x = 0, y = 0, w = dx, h = H }
  elseif dx < 0 then
    strips[#strips + 1] = { x = W + dx, y = 0, w = -dx, h = H }
  end
  -- The rows it uncovered, between those columns.
  if dy ~= 0 then
    local x0 = dx > 0 and dx or 0
    if dy > 0 then
      strips[#strips + 1] = { x = x0, y = 0, w = kw, h = dy }
    else
      strips[#strips + 1] = { x = x0, y = H + dy, w = kw, h = -dy }
    end
  end
  return { dx = dx, dy = dy, full = false, keep = keep, strips = strips }
end

return X
