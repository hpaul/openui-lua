--[[
The canvas pan viewer's engine (phase P3): finger contacts go through the
gesture machine (eink.canvas.gesture), pans move the camera, the refresh
planner (eink.canvas.refresh) paces the frames, and each frame shifts the
view bitmap (koreader.canvas.render) and is sent to the panel. When nothing
moves, the cards that were not cached are rendered one by one, and the
cards around the view are rendered ahead.

    local viewer = require("koreader.canvas.viewer")
    local v = viewer.new{
      scene = scene, cam = cam,             -- eink.canvas.scene, eink.canvas.camera
      view = render_view, cache = cache,    -- koreader.canvas.render, koreader.canvas.cache
      screen = { x, y, w, h },              -- the whole screen (for screen rects)
      settle = "full" | "partial" | "ui",   -- the refresh after a pan (see below)
      T = { PAN_FRAME_MS =, PAN_SETTLE = }, -- optional planner timings
      now = function() return seconds end,  -- monotonic clock
      after = function(seconds, fn) end,    -- run fn later (UIManager:scheduleIn)
      pen_near = function() return bool end,-- palm rejection (koreader.pen Pen:near)
      hit = function(x, y) return id end,   -- the card under screen point x, y (P4)
      in_field = function(id, x, y) end,    -- screen point x, y is in a field of card id
      recent_ink_t = function() end,        -- when the last writing ended (s), or nil
      linked = function(id) return { ids } end, -- cards that move with card id (D15)
      pen_tip_hold = true,                  -- the pen tip held still lifts a card (D4)
      knob = true,                          -- the selection shows its rotate handle (P9)
      out = {
        refresh = function(mode, rect, kind) end, -- send screen rect `rect` to the panel
                               -- with `mode` ("a2", "ui", "partial", "flashui", "fast");
                               -- kind "pan" (a frame), "settle", "stream" (a card
                               -- rendered), "ink", "clean"
        settled = function(cam) end,        -- the camera came to rest: save it
        log = function(...) end,
        select = function(id) end,          -- the selection changed (nil: none)
        tap = function(id, x, y) end,       -- a finger tap on card id (screen x, y)
        cancel_ink = function() end,        -- the pen tip lifted a card: drop its stroke
        lifted = function(ids) end,         -- cards were picked up (carry mode starts)
        dropped = function(ids, dx, dy) end,-- they were put down, moved by dx, dy
                                            -- canvas units (0, 0: put back)
        delete = function(id) end,          -- a tap on the selection's delete mark
        turned = function(id, deg) end,     -- the rotate handle let go: card id's angle
      },
    }
    v:input(ev)          -- a finger event (koreader.canvas.input)
    v:carrying()         -- whether a card is picked up (the pen tip then writes nothing)
    v:release(ids)       -- cards ids are being deleted: carry mode and the selection
                         -- end; returns the canvas rects they and the mark covered
    v.cross              -- the delete mark's canvas rect, or nil
    v:panBy(dx, dy)      -- a jump (the page buttons): one frame, then the settle
    v:panTo(x, y, frames, done) -- the view's top left to canvas point x, y (an
                         -- agent's pan_view): a jump, or a glide of `frames`
                         -- pan frames, then the settle; done(cam, why) once
                         -- it is there, or where an input stopped it (why)
    v:redraw(cr, kind)   -- canvas rect cr changed (a card drawn again): compose
                         -- it now, refresh it (kind "stream"/"ui": ui, "ink": fast,
                         -- "spin": a2, paced with the pan and drag frames)
    v:open()             -- the first frame: render the cards in view, compose
    v:close()            -- stop; nothing runs after this
    v.metrics            -- counters and the last pan's frame times (ms)

Pan (D3): one finger. The camera follows the finger's total move since the
contact landed (newest geometry wins), clamped so the content cannot leave
the view (eink.canvas.camera clamp). The planner sends one A2 frame of the
whole view per PAN_FRAME_MS at most, so at most one frame is in flight; a
frame composes the newest camera. After the lift and PAN_SETTLE seconds,
and never before the last frame's time is up, one settle refresh of the
view: `settle` "full" (a flashing refresh, flashui, which clears the A2
ghosting; the plugin's default), "partial" (a full-quality GLR16 refresh,
which brings greys back after A2 without a flash) or "ui" (AUTO). Without
`settle` the viewer uses "partial" (plan §5.3).

Select and carry (phase P4, plan §4.3; carry mode, user 14 Dec): a finger
held still FINGER_HOLD on a card, or the pen tip held still PEN_TIP_HOLD
(outside fields, not right after writing; D4, pen_tip_hold = false turns
this off), picks the card up, with the cards that answer it (linked, D15):
the view is composed without them at their place and with them on top at
their offset (solid outline). They stay up when the hand lifts. A finger or
the tip on a carried card drags it (A2 frames of the old and new place, at
most one per DRAG_FRAME_MS); a finger anywhere else pans, and the carried
cards keep their place on the screen (their offset follows the camera), so
they travel with the view. A finger on the selection's rotate handle (a
knob above its top edge, eink.canvas.tilt; phase P9) turns the card about
its centre while it moves (drag frames), snapping to upright near 0; the
lift reports the angle (out.turned); a palm puts it back. The selection's
delete mark (a hand-drawn cross,
eink.canvas.remove cross_rect) sits on the carried card's top-right corner
(a tilted card's turned corner), inside the view; a tap on it goes to
out.delete (the tip's at its lift). A double tap (finger or
pen) puts the cards down where they show (out.dropped; moved off any card
they would cover, eink.canvas.place unstack), ends carry mode, and asks
for one refresh of the whole view in the settle's mode (kind "flash": the
setting "full" flashes), so no A2 ghost of their old places stays. A finger
tap on a card when nothing is carried goes to out.tap (its buttons). Palm:
a finger landing while the pen is near is ignored until it lifts; a pen
arriving during a pan puts the camera back, during a finger drag the cards
go back to where that finger found them.

Glide (pan_view, demo 14 Dec): panTo with frames > 1 moves the camera in
that many eased steps of one pan, each step when the planner's next A2
frame may go (PAN_FRAME_MS), so each step is one pan frame; the last step
ends the pan and the settle follows as after a finger pan. Any finger or
pen input stops the glide where it is (done gets why), and a finger pan
then goes on from there. A glide with nowhere to go does nothing.
]]

local G = require("eink.canvas.geom")
local C = require("eink.canvas.camera")
local S = require("eink.canvas.scene")
local Gs = require("eink.canvas.gesture")
local R = require("eink.canvas.refresh")
local X = require("eink.canvas.compose")
local render = require("koreader.canvas.render")
local RM = require("eink.canvas.remove")
local P = require("eink.canvas.place")
local Tl = require("eink.canvas.tilt")

local floor, max, min = math.floor, math.max, math.min

local M = {}

M.WORK_DELAY = 0.05  -- s: between two idle card renders (input gets a turn)
M.AHEAD_VIEWS = 1    -- render ahead the cards within this many views of the view
M.AHEAD_MAX = 8      -- cards rendered ahead after one settle
M.AHEAD_FILL = 0.75  -- no rendering ahead once the cache holds this share of its budget
M.SLOW_RENDER_MS = 150 -- a card drawn ahead slower than this is logged (it holds up input)
M.CARRY_TOL = 8      -- px round a carried card that still hits it
M.GLIDE_FRAMES = 4   -- pan frames of a glide (panTo): about one second at PAN_FRAME_MS
M.GLIDE_STOPPED = "the user touched the screen"
M.GLIDE_REPLACED = "another pan took its place"

local V = {}
V.__index = V

local function noop() end

local function ms(a, b) return (b - a) * 1000 end

function M.new(o)
  local self = setmetatable({}, V)
  self.scene, self.cam, self.view, self.cache = o.scene, o.cam, o.view, o.cache
  self.screen = o.screen
  self.view.knob = o.knob ~= false
  self.now, self.after = o.now, o.after
  self.out = o.out or {}
  self.log = self.out.log or noop
  self.pen_near = o.pen_near or function() return false end
  self.settle = (o.settle == "ui" or o.settle == "full") and o.settle or "partial"
  self.gs = Gs.new{ view = C.screen_view(self.cam), pen_tip_hold = o.pen_tip_hold ~= false }
  self.planner = R.new{ screen = o.screen, settle_pan = self.settle == "full" and "flashui" or self.settle, T = o.T }
  self.ctx = {
    hit = function(x, y) return self:hit(x, y, o.hit) end,
    in_field = function(id, x, y) if o.in_field then return o.in_field(id, x, y) end return false end,
    recent_ink_t = function() if o.recent_ink_t then return o.recent_ink_t() end return nil end,
    linked = function(id) if o.linked then return o.linked(id) end return {} end,
    pen_near = function() return self.pen_near() end,
  }
  self.selected = nil -- the selected card's id
  self.drag = nil     -- the carried cards: { ids, hx, hy (the hand's offset), cam0
                      -- (the camera at the lift), dx, dy (their offset now), rects }
  self.cross = nil    -- the delete mark's canvas rect
  self.queue = {}   -- cards to render when idle, in order
  self.queued = {}  -- id -> true
  self.metrics = { pans = 0, frames = 0, settles = 0, renders = 0, last = nil }
  return self
end

function V:close()
  self.closed = true
  Gs.cancel(self.gs)
end

-- Scheduling -------------------------------------------------------------------------------

function V:schedule(at)
  if self.closed or not at then return end
  local t = self.now()
  if self.tick_at and self.tick_at <= at and self.tick_at > t then return end
  self.tick_at = at
  self.after(max(0, at - t), function()
    if self.tick_at == at then self.tick_at = nil end
    if not self.closed then self:tick() end
  end)
end

function V:moving()
  return self.gs.finger ~= nil or self.drag ~= nil or self.planner.motion ~= nil or self.planner.frame ~= nil
end

local function call(self, name, ...)
  local f = self.out[name]
  if f then return f(...) end
end

-- Card id's carried offset (0, 0 when it is not carried).
local function offset_of(self, id)
  local d = self.drag
  if d then
    for _, v in ipairs(d.ids) do
      if v == id then return d.dx, d.dy end
    end
  end
  return 0, 0
end

-- Composes canvas rect cr into the view now (the selection changed).
function V:composeCanvas(cr)
  local r = self.view:view_rect(cr)
  if r then self.view:area(r) end
end

--- Selects card id (nil: none): its outline is drawn, the old one goes.
function V:select(id, t)
  if self.selected == id then return end
  local old = self.selected and S.get(self.scene, self.selected)
  self.selected = id
  self.log("select", id or "none") -- for tools/kobo/watch.sh
  self.view.selected = id
  if self.gs.selected ~= id then self.gs.selected = id end
  t = t or self.now()
  if old then
    local r = render.reach(old, 0, 0, self.view.knob)
    self:composeCanvas(r)
    R.want(self.planner, "ui", r, t)
  end
  local c = id and S.get(self.scene, id)
  if c then
    local r = render.reach(c, 0, 0, self.view.knob)
    self:composeCanvas(r)
    R.want(self.planner, "ink", r, t)
  end
  self:placeCross(t, "ui")
  call(self, "select", id)
end

-- The delete mark ------------------------------------------------------------------------------

--- The canvas rect the selected card's delete mark goes to now (at its
--- carried offset), or nil: the top-right corner of its selection outline,
--- on a tilted card the turned one (user, 14 Dec), moved into the view.
function V:crossRect()
  local c = self.selected and S.get(self.scene, self.selected)
  if not c then return nil end
  local dx, dy = offset_of(self, c.id)
  local cam = self.cam
  local view = C.screen_view(cam)
  local r
  if G.tilted(c) then
    local tr = Tl.outline(c, nil, render.MARK_REACH)[2]
    local sx, sy = C.to_screen(cam, tr.x + dx, tr.y + dy)
    r = RM.cross_at(sx, sy, view)
  else
    r = RM.cross_rect(C.rect_to_screen(cam, render.reach(c, dx, dy)), view)
  end
  return r and C.rect_to_canvas(cam, r) or nil
end

--- Puts the delete mark where it goes now: its old and new place are
--- composed and, with planner kind `kind` (nil: no refresh, a frame of the
--- whole view comes), refreshed.
function V:placeCross(t, kind)
  local old, new = self.cross, self:crossRect()
  if old and new and old.x == new.x and old.y == new.y then return end
  self.cross = new
  self.view.cross = new
  for _, r in ipairs({ old or false, new or false }) do
    if r then
      if kind ~= "drag" then self:composeCanvas(r) end
      if kind then R.want(self.planner, kind, r, t) end
    end
  end
end

--- Whether cards are picked up (carry mode).
function V:carrying() return self.drag ~= nil end

--- What is under screen point x, y for the gesture machine: the delete mark,
--- a carried card where it shows now, else the card there (`base`, the
--- host's hit), not counting the carried cards' empty places.
function V:hit(x, y, base)
  if self.cross and self.selected then
    if G.contains(C.rect_to_screen(self.cam, self.cross), x, y) then return self.selected, "delete" end
  end
  local sel = self.view.knob and self.selected and S.get(self.scene, self.selected)
  if sel then
    local dx, dy = offset_of(self, sel.id)
    local cx, cy = C.to_canvas(self.cam, x, y)
    if Tl.hit(sel, cx - dx, cy - dy) then return sel.id, "turn" end
  end
  local d = self.drag
  if d then
    local cx, cy = C.to_canvas(self.cam, x, y)
    local tol = M.CARRY_TOL / self.cam.scale
    for k = #d.ids, 1, -1 do
      local c = S.get(self.scene, d.ids[k])
      if c then
        local b = c.pb
        if cx >= b.x + d.dx - tol and cx < b.x + d.dx + b.w + tol and cy >= b.y + d.dy - tol and cy < b.y + d.dy + b.h + tol then
          return c.id, "carried"
        end
      end
    end
  end
  local id = base and base(x, y) or nil
  if id ~= nil and d then
    for _, v in ipairs(d.ids) do
      if v == id then return nil end
    end
  end
  return id
end

-- The carried cards keep their place on the screen while the camera moves:
-- their canvas offset is the hand's plus the camera's move since the lift.
local function follow(self)
  local d = self.drag
  if not d then return end
  local cam = self.cam
  d.dx = floor(d.hx + (cam.x - d.cam0.x) + 0.5)
  d.dy = floor(d.hy + (cam.y - d.cam0.y) + 0.5)
  self.view.lifted.dx, self.view.lifted.dy = d.dx, d.dy
  local new = self:crossRect()
  self.cross, self.view.cross = new, new
end

--- Cards ids are being deleted: carry mode and the selection end, with no
--- refresh (the caller redraws). Returns the canvas rects the cards covered
--- (at their place and where they were carried) and the delete mark's.
function V:release(ids)
  local rects = {}
  local gone = {}
  for _, id in ipairs(ids or {}) do gone[id] = true end
  local d = self.drag
  if d then
    local hit = false
    for _, id in ipairs(d.ids) do if gone[id] then hit = true end end
    if hit then
      for _, id in ipairs(d.ids) do
        local c = S.get(self.scene, id)
        if c then rects[#rects + 1] = render.reach(c, d.dx, d.dy) end
      end
      for _, r in ipairs(d.rects or {}) do rects[#rects + 1] = r end
      self.drag, self.view.lifted = nil, nil
      -- The drag motion ends here (no drop comes), so the planner settles.
      R.want(self.planner, "end", nil, self.now())
    end
  end
  for id in pairs(gone) do
    local c = S.get(self.scene, id)
    if c then rects[#rects + 1] = render.reach(c, 0, 0) end
  end
  if self.cross then rects[#rects + 1] = self.cross end
  Gs.release(self.gs, ids or {})
  if self.selected ~= nil and gone[self.selected] then
    self.selected, self.view.selected = nil, nil
    self.log("select none")
    call(self, "select", nil)
  end
  self.cross, self.view.cross = nil, nil
  return rects
end

-- The canvas rects the lifted cards cover now.
local function drag_rects(self)
  local d = self.drag
  local out = {}
  for _, id in ipairs(d.ids) do
    local c = S.get(self.scene, id)
    if c then out[#out + 1] = render.reach(c, d.dx, d.dy, self.view.knob and id == self.selected) end
  end
  return out
end

local function want_drag(self, t)
  local d = self.drag
  for _, r in ipairs(d.rects or {}) do R.want(self.planner, "drag", r, t) end
  d.rects = drag_rects(self)
  local x = self:crossRect()
  if x then d.rects[#d.rects + 1] = x end
  self.cross, self.view.cross = x, x
  for _, r in ipairs(d.rects) do R.want(self.planner, "drag", r, t) end
end

-- Intents ----------------------------------------------------------------------------------

local function set_cam(self, x, y)
  local cam = self.cam
  cam.x, cam.y = x, y
  C.clamp(cam, S.bounds(self.scene))
  X.snap(cam)
end

function V:apply(intents, t)
  for _, it in ipairs(intents) do
    local k = it.kind
    if k == "pan" or k == "pan_end" then
      local p = self.pan
      if not p then
        p = { x0 = self.cam.x, y0 = self.cam.y, t0 = t, frames = {}, first = nil }
        self.pan = p
        self.metrics.pans = self.metrics.pans + 1
        if self.drag then self.log("carry pan", self.drag.ids[1]) end
      end
      set_cam(self, p.x0 - it.dx / self.cam.scale, p.y0 - it.dy / self.cam.scale)
      follow(self)
      R.want(self.planner, "pan", nil, t)
      if k == "pan_end" then
        R.want(self.planner, "end", nil, t)
        p.ended = t
      end
    elseif k == "pan_cancel" then
      local p = self.pan
      if p then
        set_cam(self, p.x0, p.y0)
        follow(self)
        R.want(self.planner, "pan", nil, t)
        R.want(self.planner, "end", nil, t)
        p.ended, p.cancelled = t, true
      end
    elseif k == "timer" then
      self:schedule(it.at)
    elseif k == "select" then
      self:select(it.id, t)
    elseif k == "deselect" then
      self:select(nil, t)
    elseif k == "lift" then
      local ids = {}
      for _, id in ipairs(it.ids or { it.id }) do
        if S.get(self.scene, id) then ids[#ids + 1] = id end
      end
      if #ids > 0 then
        self.drag = { ids = ids, hx = 0, hy = 0, dx = 0, dy = 0, cam0 = { x = self.cam.x, y = self.cam.y },
          by = it.by, t0 = t }
        self.view.lifted = { ids = ids, dx = 0, dy = 0 }
        self.metrics.drags = (self.metrics.drags or 0) + 1
        want_drag(self, t)
        self.log("carry start", ids[1], "by", tostring(it.by), #ids > 1 and ("with " .. table.concat(ids, ",", 2)) or "")
        call(self, "lifted", ids)
      end
    elseif k == "drag" then
      local d = self.drag
      if d then
        d.hx, d.hy = it.dx / self.cam.scale, it.dy / self.cam.scale
        follow(self)
        want_drag(self, t)
      end
    elseif k == "drop" or k == "cancel_drag" then
      local d = self.drag
      if d then
        local dx, dy = 0, 0
        if k == "drop" then dx, dy = d.dx, d.dy end
        -- Where they showed last (a pan may have carried them since the last drag frame).
        for _, r in ipairs(d.rects or {}) do R.want(self.planner, "drag", r, t) end
        for _, r in ipairs(drag_rects(self)) do R.want(self.planner, "drag", r, t) end
        if self.cross then R.want(self.planner, "drag", self.cross, t) end
        self.drag = nil
        self.view.lifted = nil
        local nx, ny, how = 0, 0, "clear"
        if k == "drop" then nx, ny, how = P.put_down(self.scene, d.ids, dx, dy, { view = C.view(self.cam) }) end
        for _, id in ipairs(d.ids) do
          local c = S.get(self.scene, id)
          if c then R.want(self.planner, "drag", render.reach(c, 0, 0), t) end
        end
        R.want(self.planner, "end", nil, t)
        if k == "drop" then
          -- One refresh of the whole view, in the settle's mode: no A2 ghost stays.
          R.want(self.planner, "flash", nil, t)
          local c = S.get(self.scene, d.ids[1])
          self.log(string.format("drop %s at %d,%d (%s)", d.ids[1], c and c.x or 0, c and c.y or 0,
            it.by == "double_tap" and "double tap" or tostring(it.by)))
          if nx ~= 0 or ny ~= 0 then
            self.log(string.format("drop %s nudged by %d,%d off the cards it covered (%s)", d.ids[1], nx, ny, how))
          end
        else
          self.log(k, table.concat(d.ids, ","))
        end
        call(self, "dropped", d.ids, dx + nx, dy + ny)
      end
    elseif k == "turn" then
      self:turn(it, t)
    elseif k == "tap" then
      call(self, "tap", it.id, it.x, it.y)
    elseif k == "delete" then
      self.log("delete mark tapped", it.id)
      call(self, "delete", it.id)
    elseif k == "cancel_ink" then
      call(self, "cancel_ink")
    elseif k ~= "ink" and k ~= "erase" and k ~= "button" then
      self.log("intent", k, "ignored on the canvas")
    end
  end
end

--- A turn intent (the rotate handle): the card turns about its centre where
--- it shows (at its carried offset); drag frames show the old and new place.
function V:turn(it, t)
  local c = S.get(self.scene, it.id)
  if not c then
    self.turning = nil
    return
  end
  local dx, dy = offset_of(self, c.id)
  if it.phase == "start" then
    local cx, cy = C.to_canvas(self.cam, it.x, it.y)
    self.turning = Tl.start(c, cx - dx, cy - dy)
    self.log("turn start", c.id)
    return
  end
  local st = self.turning
  if not st or st.id ~= c.id then return end
  local rot = st.rot0
  if it.phase ~= "cancel" then
    local cx, cy = C.to_canvas(self.cam, it.x, it.y)
    rot = Tl.move(st, cx - dx, cy - dy)
  end
  if rot ~= c.rot then
    local before = render.reach(c, dx, dy, true)
    S.rotate(self.scene, c.id, rot)
    if self.drag then
      want_drag(self, t)
    else
      local r = G.union(before, render.reach(c, dx, dy, true))
      self:composeCanvas(r)
      R.want(self.planner, "drag", r, t)
    end
  end
  if it.phase == "end" or it.phase == "cancel" then
    self.turning = nil
    self.log(string.format("turn %s to %g deg%s", c.id, c.rot, it.phase == "cancel" and " (cancelled)" or ""))
    if it.phase == "end" and c.rot ~= st.rot0 then call(self, "turned", c.id, c.rot) end
  end
end

--- A finger event (koreader.canvas.input).
function V:input(ev)
  if self.closed then return end
  self:stopGlide(M.GLIDE_STOPPED)
  self:apply(Gs.input(self.gs, ev, self.ctx), ev.t)
  -- The machine's timers run against the event's time here: a hold comes
  -- only from the timer (tick with no time), after waiting input was read.
  self:tick(ev.t)
end

--- Moves the content by dx, dy screen px at once (a page button).
function V:panBy(dx, dy)
  if self.closed then return end
  self:panTo(self.cam.x - dx / self.cam.scale, self.cam.y - dy / self.cam.scale, 1)
end

-- One step of the glide under way: the camera eased toward its target, one
-- pan frame; the last step ends the pan (the settle follows).
local function glide_step(self, g)
  if self.closed or self.glide ~= g then return end
  g.i = g.i + 1
  local k = g.i / g.n
  k = 1 - (1 - k) * (1 - k) -- ease out: quick first, slow into place
  local t = self.now()
  set_cam(self, g.x0 + (g.x1 - g.x0) * k, g.y0 + (g.y1 - g.y0) * k)
  follow(self)
  R.want(self.planner, "pan", nil, t)
  if g.i >= g.n then
    self.glide = nil
    R.want(self.planner, "end", nil, t)
    if self.pan then self.pan.ended = t end
    self:tick()
    if g.done then g.done(self.cam) end
    return
  end
  self:tick()
  local due = self.planner.frame_due or t
  self.after(max(0, due - self.now()), function() glide_step(self, g) end)
end

--- The view's top left to canvas point x, y, clamped as a finger pan: at
--- once (frames 1: one frame) or gliding in `frames` pan frames, then the
--- settle. done(cam, why) once the camera is there, or where an input
--- stopped the glide (why).
function V:panTo(x, y, frames, done)
  if self.closed then return end
  self:stopGlide(M.GLIDE_REPLACED)
  local x0, y0 = self.cam.x, self.cam.y
  local t = self.now()
  frames = max(1, floor(tonumber(frames) or 1))
  set_cam(self, x, y)
  local x1, y1 = self.cam.x, self.cam.y
  if frames > 1 and x1 == x0 and y1 == y0 then
    if done then done(self.cam) end
    return
  end
  self.pan = { x0 = x0, y0 = y0, t0 = t, frames = {}, jump = frames == 1 or nil }
  self.metrics.pans = self.metrics.pans + 1
  if frames == 1 then
    follow(self)
    R.want(self.planner, "pan", nil, t)
    R.want(self.planner, "end", nil, t)
    self.pan.ended = t
    self:tick()
    if done then done(self.cam) end
    return
  end
  self.cam.x, self.cam.y = x0, y0
  self.glide = { x0 = x0, y0 = y0, x1 = x1, y1 = y1, n = frames, i = 0, done = done }
  glide_step(self, self.glide)
end

--- Stops the glide under way where it is (its done gets why); the pan ends
--- there, and a finger pan that follows goes on from there.
function V:stopGlide(why)
  local g = self.glide
  if not g then return end
  self.glide = nil
  local t = self.now()
  local p = self.pan
  if p then p.x0, p.y0, p.ended = self.cam.x, self.cam.y, t end
  R.want(self.planner, "end", nil, t)
  self:tick()
  if g.done then g.done(self.cam, why) end
end

-- Frames -----------------------------------------------------------------------------------


local function enqueue(self, cards, front)
  for _, c in ipairs(cards) do
    if not self.queued[c.id] then
      self.queued[c.id] = true
      if front then table.insert(self.queue, 1, c) else self.queue[#self.queue + 1] = c end
    end
  end
end

--- One drag frame: the frame's rect composed (the lifted cards on top at
--- their offset, or in their new place after the drop), then sent.
function V:dragFrame(item, t)
  local c = self.cam
  local vr = G.intersect({ x = item.rect.x - c.ox, y = item.rect.y - c.oy, w = item.rect.w, h = item.rect.h },
    { x = 0, y = 0, w = floor(c.w), h = floor(c.h) })
  local t0 = self.now()
  local st = vr and self.view:area(vr) or { missing = {} }
  self.metrics.drag_frames = (self.metrics.drag_frames or 0) + 1
  self.metrics.drag_compose = ms(t0, self.now())
  enqueue(self, st.missing or {}, true)
  self.out.refresh(item.mode, item.rect, "drag")
end

function V:frame(item, t)
  local t0 = self.now()
  local st = self.view:pan_to(self.cam)
  local t1 = self.now()
  self.out.refresh(item.mode, item.rect, "pan")
  local t2 = self.now()
  self.metrics.frames = self.metrics.frames + 1
  enqueue(self, st.missing, true)
  local p = self.pan
  if p then
    if not p.first then p.first = ms(p.t0, t2) end
    p.frames[#p.frames + 1] = { at = t, compose = ms(t0, t1), submit = ms(t1, t2), strips = st.strips,
      blits = st.blits, full = st.full, missing = #st.missing }
  end
end

local function pct(list, key, q)
  local v = {}
  for i, f in ipairs(list) do v[i] = f[key] end
  if #v == 0 then return 0 end
  table.sort(v)
  return v[max(1, math.ceil(#v * q))]
end

function V:settled(item)
  self.out.refresh(item.mode, item.rect, "settle")
  self.metrics.settles = self.metrics.settles + 1
  local p = self.pan
  self.pan = nil
  if p then
    local f = p.frames
    local gaps = {}
    for i = 2, #f do gaps[#gaps + 1] = { v = ms(f[i - 1].at, f[i].at) } end
    local last = {
      frames = #f, first = p.first, cancelled = p.cancelled, jump = p.jump,
      compose_p50 = pct(f, "compose", 0.5), compose_max = pct(f, "compose", 1),
      submit_p50 = pct(f, "submit", 0.5), submit_max = pct(f, "submit", 1),
      gap_min = pct(gaps, "v", 0), settle = item.mode,
    }
    self.metrics.last = last
    self.log(string.format("pan%s: %d frames, first after %.0f ms, compose p50 %.1f max %.1f ms, "
      .. "refresh call p50 %.1f max %.1f ms, closest frames %.0f ms apart, settle %s", p.cancelled and " (cancelled)" or "",
      #f, p.first or -1, last.compose_p50, last.compose_max, last.submit_p50, last.submit_max, last.gap_min or -1, item.mode))
  end
  if self.out.settled then self.out.settled(self.cam) end
  self:planAhead()
end

--- Sends what the planner says is due now, and schedules the next step.
--- `te`: the time of the input event this tick follows (nil: a timer).
function V:tick(te)
  if self.closed then return end
  local t = self.now()
  local tg = te and math.min(te, t) or t
  local due = Gs.next_timer(self.gs)
  -- A finger's hold comes due on a timer: first let the input that waits be
  -- read (UIManager runs its tasks before it reads input; a move made before
  -- the hold time that waits behind a long card render must win).
  local fh = self.gs.timers.finger
  if not te and fh and fh <= t and self.hold_check ~= fh then
    self.hold_check = fh
    self.after(0, function() if not self.closed then self:tick() end end)
    due = nil
  end
  if due and due <= tg then self:apply(Gs.step(self.gs, tg, self.ctx), tg) end
  local list, next_t = R.step(self.planner, t, self.cam)
  for _, item in ipairs(list) do
    if item.kind == "pan" then
      self:frame(item, t)
    elseif item.kind == "drag" then
      self:dragFrame(item, t)
    elseif item.kind == "settle" then
      self:settled(item)
    else
      self.out.refresh(item.mode, item.rect, item.kind)
    end
  end
  local at = next_t
  local g = Gs.next_timer(self.gs)
  if g and (not at or g < at) then at = g end
  if at then self:schedule(at) end
  if not self:moving() and #self.queue > 0 then self:workSoon() end
end

-- Cards rendered when nothing moves ----------------------------------------------------------

function V:inView()
  return S.query(self.scene, C.view(self.cam))
end

--- The cards around the view that are not cached yet, nearest first.
function V:planAhead()
  local cache = self.cache
  if cache.bytes >= cache.budget * M.AHEAD_FILL then return end
  local v = C.view(self.cam)
  local big = G.inflate(v, v.w * M.AHEAD_VIEWS, v.h * M.AHEAD_VIEWS, v.w * M.AHEAD_VIEWS, v.h * M.AHEAD_VIEWS)
  local cx, cy = v.x + v.w / 2, v.y + v.h / 2
  local list = {}
  for _, c in ipairs(S.query(self.scene, big)) do
    if not cache:get(c) then
      local b = c.pb
      list[#list + 1] = { c = c, d = G.distance(b, { x = cx, y = cy, w = 0, h = 0 }) }
    end
  end
  table.sort(list, function(a, b) return a.d < b.d or (a.d == b.d and a.c.id < b.c.id) end)
  local cards = {}
  for i = 1, min(#list, M.AHEAD_MAX) do cards[i] = list[i].c end
  enqueue(self, cards, false)
  if #self.queue > 0 then self:workSoon() end
end

function V:workSoon()
  if self.working or self.closed then return end
  self.working = true
  self.after(M.WORK_DELAY, function()
    self.working = false
    if self.closed then return end
    self:work()
  end)
end

--- Renders one card from the queue, when nothing moves.
function V:work()
  if self:moving() then return end
  local card = table.remove(self.queue, 1)
  if not card then return end
  self.queued[card.id] = nil
  if S.get(self.scene, card.id) ~= card then return self:workSoon() end
  local before = G.copy(card.pb)
  if not self.cache:get(card) then
    local t0 = self.now()
    local bb, why = self.cache:render(card)
    self.metrics.renders = self.metrics.renders + 1
    local took = ms(t0, self.now())
    if took > M.SLOW_RENDER_MS then self.log(string.format("card %s drawn ahead in %.0f ms", card.id, took)) end
    if not bb then self.log("card", card.id, "could not be drawn:", why) end
    -- The cards on screen stay; others may go.
    local pinned = {}
    for _, c in ipairs(self:inView()) do pinned[c.id] = true end
    self.cache:trim(pinned)
  end
  local area = G.union(before, card.pb)
  local r = self.view:view_rect(area)
  if r then
    self.view:area(r)
    R.want(self.planner, "ui", area, self.now())
  end
  self:tick()
  if #self.queue > 0 then self:workSoon() end
end

--- The first frame: the cards in view are rendered now (they are needed at
--- once), the whole view is composed, and the cards around it come later.
function V:open()
  for _, c in ipairs(self:inView()) do
    if not self.cache:get(c) then
      local bb, why = self.cache:render(c)
      self.metrics.renders = self.metrics.renders + 1
      if not bb then self.log("card", c.id, "could not be drawn:", why) end
    end
  end
  local st = self.view:full(self.cam)
  enqueue(self, st.missing, true)
  self:planAhead()
  return st
end

--- Canvas rect cr changed (a card was drawn again, moved, or its outline):
--- composed into the view now, refreshed when nothing moves (planner kind
--- `kind`: "stream" and "ui" are ui, held during a pan or drag; "ink" is fast;
--- "spin" is a2, never with another a2 frame in flight).
function V:redraw(cr, kind)
  if self.closed or not cr then return end
  local m = render.MARK_REACH
  cr = G.inflate(cr, m, m, m, m)
  self:composeCanvas(cr)
  R.want(self.planner, kind or "stream", cr, self.now())
  self:tick()
end

--- The whole view composed again (a size change, a new scene).
function V:recompose()
  local st = self.view:full(self.cam)
  enqueue(self, st.missing, true)
  return st
end

return M
