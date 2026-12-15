--[[
The canvas camera: which part of the canvas the screen shows.

  local C = require("eink.canvas.camera")
  local cam = C.new{ x =, y =, scale =, w =, h =, ox =, oy = }
  C.to_screen(cam, x, y)        -- canvas point -> screen point
  C.to_canvas(cam, sx, sy)      -- screen point -> canvas point
  C.rect_to_screen(cam, r)      -- canvas rect -> screen rect, edges rounded outward
  C.rect_to_canvas(cam, r)      -- screen rect -> canvas rect (exact)
  C.view(cam)                   -- the canvas rect the view shows
  C.screen_view(cam)            -- the view on the screen: { x = ox, y = oy, w, h }
  C.pan(cam, dx, dy)            -- move the content by dx, dy screen px (a finger drag)
  C.clamp(cam, bounds)          -- keep some of `bounds` (canvas rect) in view
  C.look_at(cam, r)             -- centre the view on canvas rect r
  C.refresh_rect(cam, r, grid)  -- canvas rect -> screen rect aligned to `grid`
                                -- (default G.GRID), clipped to the view; nil when off-screen
  C.encode(cam), C.decode(t)    -- { x, y, scale } for the canvas index (§1.4)

The camera is { x, y, scale, w, h, ox, oy }. (x, y) is the canvas point at
the top left of the view; `scale` is screen px per canvas unit (D10: fixed at
1 in v1, but nothing here assumes it); (w, h) is the view size in screen px;
(ox, oy) is where the view starts on the screen (below a header, say).

  screen = (canvas - (x, y)) * scale + (ox, oy)

Adapted in part from Ink Away ink/board/view.lua (camera transforms and
clampCam, MIT, see NOTICE.md).

Pure Lua: no globals, no host calls; bad numbers fall back to defaults and
nothing raises.
]]

local G = require("eink.canvas.geom")

local C = {}

local floor, ceil, min, max = math.floor, math.ceil, math.min, math.max

C.LIMITS = {
  scale = { min = 0.125, max = 8 }, -- D10: the range a later zoom may use
  coord = 1e7,                      -- |x|, |y| at most (scene.LIMITS.coord)
}

--- How far past the content the view may go, as a share of the view (Ink
--- Away's PAST, view.lua:64): 0.7 keeps at least 30 % of a view's worth of
--- content-side room on screen.
C.PAST = 0.7

--- The share of the screen one press of a page button pans (plan §4.3).
C.PAGE_STEP = 0.8

local function num(v, d)
  v = G.num(v)
  if v == nil then return d end
  return v
end

local function clampc(v)
  return max(-C.LIMITS.coord, min(C.LIMITS.coord, v))
end

function C.new(t)
  t = type(t) == "table" and t or {}
  local s = num(t.scale, 1)
  if s <= 0 then s = 1 end
  s = max(C.LIMITS.scale.min, min(C.LIMITS.scale.max, s))
  return {
    x = clampc(num(t.x, 0)), y = clampc(num(t.y, 0)), scale = s,
    w = max(1, num(t.w, 1)), h = max(1, num(t.h, 1)),
    ox = num(t.ox, 0), oy = num(t.oy, 0),
  }
end

function C.to_screen(cam, x, y)
  return (x - cam.x) * cam.scale + cam.ox, (y - cam.y) * cam.scale + cam.oy
end

function C.to_canvas(cam, sx, sy)
  return (sx - cam.ox) / cam.scale + cam.x, (sy - cam.oy) / cam.scale + cam.y
end

function C.rect_to_screen(cam, r)
  local x0, y0 = C.to_screen(cam, r.x, r.y)
  local x1, y1 = C.to_screen(cam, r.x + r.w, r.y + r.h)
  x0, y0, x1, y1 = floor(x0), floor(y0), ceil(x1), ceil(y1)
  return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end

function C.rect_to_canvas(cam, r)
  local x0, y0 = C.to_canvas(cam, r.x, r.y)
  return { x = x0, y = y0, w = r.w / cam.scale, h = r.h / cam.scale }
end

function C.view(cam)
  return { x = cam.x, y = cam.y, w = cam.w / cam.scale, h = cam.h / cam.scale }
end

function C.screen_view(cam)
  return { x = cam.ox, y = cam.oy, w = cam.w, h = cam.h }
end

--- Moves the content by (dx, dy) screen px: a finger dragging right by dx
--- shows canvas further left.
function C.pan(cam, dx, dy)
  dx, dy = num(dx, 0), num(dy, 0)
  cam.x = clampc(cam.x - dx / cam.scale)
  cam.y = clampc(cam.y - dy / cam.scale)
  return cam
end

--- Keeps the view within `bounds` grown by PAST of a view on every side, so
--- the content cannot be panned out of sight. Empty bounds: no change.
function C.clamp(cam, bounds)
  if G.empty(bounds) then return cam end
  local v = C.view(cam)
  local px, py = v.w * C.PAST, v.h * C.PAST
  local lo_x, hi_x = bounds.x - px, bounds.x + bounds.w + px - v.w
  local lo_y, hi_y = bounds.y - py, bounds.y + bounds.h + py - v.h
  if hi_x < lo_x then lo_x, hi_x = (lo_x + hi_x) / 2, (lo_x + hi_x) / 2 end
  if hi_y < lo_y then lo_y, hi_y = (lo_y + hi_y) / 2, (lo_y + hi_y) / 2 end
  cam.x = max(lo_x, min(hi_x, cam.x))
  cam.y = max(lo_y, min(hi_y, cam.y))
  return cam
end

--- Centres the view on canvas rect r. At scale 1 the result is whole units,
--- so blits stay pixel-exact.
function C.look_at(cam, r)
  local v = C.view(cam)
  local x = r.x + r.w / 2 - v.w / 2
  local y = r.y + r.h / 2 - v.h / 2
  if cam.scale == 1 then x, y = floor(x + 0.5), floor(y + 0.5) end
  cam.x, cam.y = clampc(x), clampc(y)
  return cam
end

--- A canvas rect as a screen rect for a refresh: rounded outward, aligned to
--- `grid` px, clipped to the view on the screen. Nil when it is off-screen.
function C.refresh_rect(cam, r, grid)
  if G.empty(r) then return nil end
  local s = C.rect_to_screen(cam, r)
  local sv = C.screen_view(cam)
  if not G.intersect(s, sv) then return nil end
  return G.align(s, grid or G.GRID, G.outward(sv))
end

function C.encode(cam)
  return { x = cam.x, y = cam.y, scale = cam.scale }
end

--- The camera from an index entry (untrusted): bad values fall back to 0, 0, 1.
function C.decode(t, w, h, ox, oy)
  t = type(t) == "table" and t or {}
  return C.new{ x = t.x, y = t.y, scale = t.scale, w = w, h = h, ox = ox, oy = oy }
end

return C
