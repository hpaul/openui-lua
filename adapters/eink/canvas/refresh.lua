--[[
The canvas refresh planner (plan §5.4): what to refresh, how, and when.

  local R = require("eink.canvas.refresh")
  local p = R.new{ screen = { x = 0, y = 0, w = 1264, h = 1680 } }
  R.want(p, kind, rect, t, space)   -- something changed (see the kinds below)
  local list, next_t = R.step(p, t, cam)
  -- list = { { mode = "a2"|"fast"|"ui"|"partial"|"flashui", rect = { x, y, w, h },
  --            kind = }, ... } screen rects to refresh now, in this order;
  -- next_t: when to call step again (nil: nothing waits; a time at or
  -- before t: at once)
  R.next(p)                         -- the same next_t without stepping

Rects are in canvas units (paint boxes, plan §17) unless `space` is
"screen" (the header, a marker). At step time they go through the camera
(eink.canvas.camera), are rounded outward, aligned to GRID px (the MTK
driver widens every rect to 16 px, plan §5.3) and clipped: canvas rects to
the view, screen rects to the screen. A nil rect means the whole view.

Kinds and their refresh modes (R.MODE):
  pan     a2       one frame per PAN_FRAME_MS at most, of the whole view;
                   the newest camera wins (the host composes once per frame)
  drag    a2       one frame per DRAG_FRAME_MS at most, of the union of the
                   rects asked for since the last frame (old and new place)
  end     -        the pan or drag is over: settle after PAN_SETTLE
  ink     fast     pen ink, at once, never merged with an a2 frame
  stream  ui       a card that changed (Claude streaming); held while a pan or
  ui      ui       drag is on, then dropped if the settle covers it
  clean   flashui  a manual clean (the header's Refresh), at once
  spin    a2       a frame of the spinner's symbol (koreader.canvas.app): when
                   nothing moves and no a2 frame is in flight; it counts as
                   the frame in flight (DRAG_FRAME_MS), so a pan or drag that
                   starts right after waits for it (one frame in flight)
  flash   settle   the whole view once, in the pan settle's mode (SETTLE_PAN, or
                   the host's settle_pan: "flashui" for the setting "full"),
                   when nothing moves: after a carried card is dropped or a
                   card is deleted, so no A2 ghost of its old places stays
                   (user, 14 Dec). It takes the place of a pending drag
                   settle, and covers the content changes it holds.
The settle after a pan is SETTLE_PAN ("partial": a full-quality refresh,
because "ui" (AUTO) does not bring greys back after A2, plan §5.3 P0
correction); after a drag it is SETTLE_DRAG ("ui") of the swept area, and
every CLEAN_EVERY-th drag settle is a "partial" instead. Every FLASH_EVERY-th
partial is a "flashui" to clear ghosting.

Pure Lua, no clock inside: time is passed in. No globals, no host calls;
bad input is ignored, never raised.
]]

local G = require("eink.canvas.geom")
local C = require("eink.canvas.camera")

local R = {}

local max = math.max

--- Named timings (plan §5.1; tuned by the P0-device bench).
R.T = {
  PAN_FRAME_MS = 260,   -- A2 full screen measured 253 ms; one frame in flight
  DRAG_FRAME_MS = 190,  -- A2 608 x 608 measured 179 ms
  PAN_SETTLE = 0.25,    -- s after the motion ends
}
R.GRID = 16
R.CLEAN_EVERY = 4
R.FLASH_EVERY = 20
R.SETTLE_PAN = "partial"
R.SETTLE_DRAG = "ui"

R.MODE = { pan = "a2", drag = "a2", ink = "fast", stream = "ui", ui = "ui", clean = "flashui", spin = "a2" }

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

function R.new(opts)
  opts = type(opts) == "table" and opts or {}
  local T = {}
  for k, v in pairs(R.T) do T[k] = v end
  if type(opts.T) == "table" then
    for k, v in pairs(opts.T) do
      if R.T[k] ~= nil and finite(v) and v >= 0 then T[k] = v end
    end
  end
  return {
    T = T,
    screen = G.check(opts.screen) or { x = 0, y = 0, w = 1264, h = 1680 },
    grid = finite(opts.grid) and opts.grid >= 1 and opts.grid or R.GRID,
    settle_pan = opts.settle_pan or R.SETTLE_PAN,
    settle_drag = opts.settle_drag or R.SETTLE_DRAG,
    motion = nil,        -- { kind = "pan"|"drag", swept = canvas rect, ended = t }
    frame = nil,         -- the frame waiting: { kind, rects = { {rect, space} } }
    frame_due = nil,     -- the earliest time the next a2 frame may go
    ink = {},            -- { {rect, space} } waiting
    held = {},           -- stream/ui rects: { {rect, space, kind} }
    flash = false,       -- a settle of the whole view is wanted (kind "flash")
    clean = {},          -- clean rects
    spin = {},           -- spinner symbol rects waiting
    settles = 0,         -- drag settles so far
    partials = 0,        -- partial refreshes so far
  }
end

local function rect_or_view(rect)
  if rect == nil then return "view" end
  return G.check(rect)
end

--- Something changed (see the header).
function R.want(p, kind, rect, t, space)
  if not finite(t) then return false end
  space = space == "screen" and "screen" or "canvas"
  local r = rect_or_view(rect)
  if r == nil then return false end
  if kind == "pan" or kind == "drag" then
    local m = p.motion
    if not m or m.ended then
      p.motion = { kind = kind, swept = nil, start = t }
      m = p.motion
    end
    if kind == "pan" then m.kind = "pan" end
    if r ~= "view" and space == "canvas" then m.swept = G.union(m.swept, r) end
    local f = p.frame
    if not f then
      f = { kind = kind, rects = {} }
      p.frame = f
    end
    if kind == "pan" or r == "view" then
      f.kind = "pan"
      f.rects = {}
    elseif f.kind == "drag" then
      f.rects[#f.rects + 1] = { r, space }
    end
    return true
  end
  if kind == "end" then
    if p.motion and not p.motion.ended then p.motion.ended = t end
    return true
  end
  if kind == "ink" then
    p.ink[#p.ink + 1] = { r, space }
    return true
  end
  if kind == "stream" or kind == "ui" then
    p.held[#p.held + 1] = { r, space, kind }
    return true
  end
  if kind == "clean" then
    p.clean[#p.clean + 1] = { r, space }
    return true
  end
  if kind == "flash" then
    p.flash = true
    return true
  end
  if kind == "spin" then
    p.spin[#p.spin + 1] = { r, space }
    return true
  end
  return false
end

-- A wanted rect on the screen: aligned, clipped; nil when off-screen.
local function to_screen(p, cam, r, space)
  if r == "view" then
    return G.align(C.screen_view(cam), p.grid, G.outward(C.screen_view(cam)))
  end
  if space == "screen" then return G.align(r, p.grid, p.screen) end
  return C.refresh_rect(cam, r, p.grid)
end

-- Unions the screen rects of a list, merging those that overlap; a list of
-- disjoint aligned rects, in first-seen order.
local function merged(p, cam, list)
  local out = {}
  for _, e in ipairs(list) do
    local s = to_screen(p, cam, e[1], e[2])
    if s then
      local placed = false
      for i, o in ipairs(out) do
        if G.overlaps(o, s, 0) then
          out[i] = G.union(o, s)
          placed = true
          break
        end
      end
      if not placed then out[#out + 1] = s end
    end
  end
  -- A union may now overlap another: merge until stable.
  local again = true
  while again do
    again = false
    for i = 1, #out do
      for j = i + 1, #out do
        if out[i] and out[j] and G.overlaps(out[i], out[j], 0) then
          out[i] = G.union(out[i], out[j])
          table.remove(out, j)
          again = true
          break
        end
      end
      if again then break end
    end
  end
  return out
end

local function partial(p, rect, kind, out)
  p.partials = p.partials + 1
  local mode = "partial"
  if p.partials % R.FLASH_EVERY == 0 then mode = "flashui" end
  out[#out + 1] = { mode = mode, rect = rect, kind = kind }
end

local function settle_at(p)
  local m = p.motion
  if not m or not m.ended then return nil end
  local at = m.ended + p.T.PAN_SETTLE
  -- Not before the last a2 frame is done (one frame in flight).
  if p.frame_due then at = max(at, p.frame_due) end
  return at
end

--- What to refresh at time t with camera `cam` (see the header).
function R.step(p, t, cam)
  local out = {}
  if not finite(t) or type(cam) ~= "table" then return out, R.next(p) end
  -- Manual clean first.
  if #p.clean > 0 then
    for _, s in ipairs(merged(p, cam, p.clean)) do
      out[#out + 1] = { mode = "flashui", rect = s, kind = "clean" }
    end
    p.clean = {}
  end
  -- Pen ink at once.
  if #p.ink > 0 then
    for _, s in ipairs(merged(p, cam, p.ink)) do
      out[#out + 1] = { mode = "fast", rect = s, kind = "ink" }
    end
    p.ink = {}
  end
  -- The motion frame, paced.
  local f = p.frame
  if f and (not p.frame_due or t >= p.frame_due) then
    if f.kind == "pan" then
      local s = to_screen(p, cam, "view")
      if s then out[#out + 1] = { mode = "a2", rect = s, kind = "pan" } end
      p.frame_due = t + p.T.PAN_FRAME_MS / 1000
    else
      local list = merged(p, cam, f.rects)
      local u
      for _, s in ipairs(list) do u = G.union(u, s) end
      if u then out[#out + 1] = { mode = "a2", rect = u, kind = "drag" } end
      p.frame_due = t + p.T.DRAG_FRAME_MS / 1000
    end
    p.frame = nil
  end
  -- The settle, once the motion is over and quiet.
  local m = p.motion
  local sat = settle_at(p)
  if m and sat and t >= sat and not p.frame then
    local area
    if m.kind == "pan" or p.flash then
      local kind = (m.kind ~= "pan" and p.flash) and "flash" or "settle"
      p.flash = false
      area = to_screen(p, cam, "view")
      if area then
        if p.settle_pan == "partial" then partial(p, area, kind, out)
        else out[#out + 1] = { mode = p.settle_pan, rect = area, kind = kind } end
      end
    else
      area = m.swept and C.refresh_rect(cam, m.swept, p.grid) or nil
      if area then
        p.settles = p.settles + 1
        if p.settles % R.CLEAN_EVERY == 0 or p.settle_drag == "partial" then partial(p, area, "settle", out)
        else out[#out + 1] = { mode = p.settle_drag, rect = area, kind = "settle" } end
      end
    end
    -- Held content: what the settle covered is done; the rest goes now.
    local rest = {}
    for _, e in ipairs(p.held) do
      local s = to_screen(p, cam, e[1], e[2])
      if s and not (area and G.inside(s, area)) then rest[#rest + 1] = e end
    end
    p.held = rest
    p.motion = nil
    p.frame_due = nil
  end
  -- The whole view once (a drop, a delete), when nothing moves.
  if p.flash and not p.motion and not p.frame then
    p.flash = false
    local area = to_screen(p, cam, "view")
    if area then
      if p.settle_pan == "partial" then partial(p, area, "flash", out)
      else out[#out + 1] = { mode = p.settle_pan, rect = area, kind = "flash" } end
      local rest = {}
      for _, e in ipairs(p.held) do
        local s = to_screen(p, cam, e[1], e[2])
        if s and not G.inside(s, area) then rest[#rest + 1] = e end
      end
      p.held = rest
    end
  end
  -- A spinner frame, when nothing moves and no a2 frame is in flight.
  if #p.spin > 0 and not p.motion and not p.frame and (not p.frame_due or t >= p.frame_due) then
    local u
    for _, s in ipairs(merged(p, cam, p.spin)) do u = G.union(u, s) end
    p.spin = {}
    if u then
      out[#out + 1] = { mode = "a2", rect = u, kind = "spin" }
      p.frame_due = t + p.T.DRAG_FRAME_MS / 1000
    end
  end
  -- Content changes, when nothing moves.
  if not p.motion and #p.held > 0 then
    for _, s in ipairs(merged(p, cam, p.held)) do
      out[#out + 1] = { mode = "ui", rect = s, kind = "stream" }
    end
    p.held = {}
  end
  return out, R.next(p)
end

--- When step should run next, or nil.
function R.next(p)
  local at
  local function cand(v) if v and (not at or v < at) then at = v end end
  if #p.ink > 0 or #p.clean > 0 then cand(-math.huge) end
  if p.frame then cand(p.frame_due or -math.huge) end
  cand(settle_at(p))
  if not p.motion and (#p.held > 0 or (p.flash and not p.frame)) then cand(-math.huge) end
  if not p.motion and not p.frame and #p.spin > 0 then cand(p.frame_due or -math.huge) end
  return at
end

return R
