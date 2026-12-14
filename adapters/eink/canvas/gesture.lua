--[[
The canvas gesture state machine (plan §4.3, with decisions D3, D4, D15).

  local Gs = require("eink.canvas.gesture")
  local m = Gs.new{ view = { x, y, w, h }, pen_tip_hold = true, T = { ... } }
  local intents = Gs.input(m, ev, ctx)   -- one input event
  local intents = Gs.step(m, t, ctx)     -- timers due by time t
  Gs.next_timer(m)                       -- when to call step next, or nil
  Gs.cancel(m)                           -- drop every contact (the app closes)
  Gs.release(m, ids)                     -- cards ids left the canvas (deleted): a
                                         -- carry or selection of them ends, silently
  Gs.palm_contact(c)                     -- whether a contact the stylus callback
                                         -- got is a palm (plan §4.4 point 2)

Time is passed in; there are no timers inside. When an answer holds
{ kind = "timer", at = t }, the host calls Gs.step(m, t) at that time.

Events: { src =, phase =, x =, y =, t =, slot = }, in screen px and seconds.
  src "tip"     the pen tip: down, move, up
  src "eraser"  the eraser end: down, move, up
  src "button"  the pen's side button: down, up (D3: today's "tap at once")
  src "finger"  one touch contact (slot = its id): down, move, up, hold
                (KOReader's own hold, optional: the machine also times it),
                cancel (the contact was dropped)

ctx (all optional):
  ctx.hit(x, y) -> id, part     the top card under screen point (x, y); part
                                "delete" on the selected card's delete mark,
                                "turn" on its rotate handle (eink.canvas.tilt),
                                "carried" on a carried card where it shows now
  ctx.in_field(id, x, y)        the point is in a form field of card id
  ctx.recent_ink_t()            when the last writing ended (seconds), or nil
  ctx.pen_near(t)               the pen hovers or was just seen (host's Pen:near)
  ctx.linked(id) -> { ids }     cards that move with card id (D15: its answers)

Intents (screen px; the host turns them into canvas moves via the camera):
  { kind = "ink", phase =, x =, y =, t = }  pass the pen tip on to the pen
  { kind = "cancel_ink" }                   drop the stroke the tip started
  { kind = "erase", phase =, x =, y =, t = }
  { kind = "button", phase =, x =, y =, t = }
  { kind = "pan", dx =, dy = }              content moved by dx, dy since the
                                            pan's contact landed (cumulative)
  { kind = "pan_end", dx =, dy = }
  { kind = "pan_cancel" }                   put the camera back where the
                                            contact started (a palm after all)
  { kind = "select", id = }, { kind = "deselect", id = }
  { kind = "lift", id =, ids =, by = "tip"|"finger" }  carry mode starts
  { kind = "drag", id =, ids =, dx =, dy = } the carried cards' offset moved by
                                            hand since the lift (cumulative over
                                            every contact that dragged them; the
                                            host adds the camera's own moves, so
                                            a pan carries them along)
  { kind = "drop", id =, ids =, dx =, dy =, by = "double_tap" } carry mode ends
                                            (a deselect follows)
  { kind = "cancel_drag", id =, ids = }     put the cards back (Gs.cancel)
  { kind = "tap", x =, y =, id = }          a finger tap on card id
  { kind = "delete", id = }                 a tap (tip or finger) on the
                                            selection's delete mark (at the
                                            lift: tip up, or the finger's
                                            TAP_DELAY after its up)
  { kind = "turn", phase =, id =, x =, y = } a finger on the selection's rotate
                                            handle: phase "start" (it landed),
                                            "move", "end" (lifted), "cancel"
                                            (a palm after all: put the angle back)
  { kind = "timer", at = }

The rules, in short (the table in plan §4.3 has every row):
  - the pen tip writes; held still (STILL) on a card, outside fields
    and not within DOT_TIME of writing, for PEN_TIP_HOLD it picks the card
    up (D4; opts.pen_tip_hold = false turns this off);
  - one finger: moving PAN_THRESHOLD on either axis pans; held still for
    FINGER_HOLD on a card it picks the card up (then a move drags it), on
    empty canvas the move after it pans; a quick tap on empty canvas
    deselects, on a card it is a tap (both after TAP_DELAY, so a palm can
    still cancel);
  - carry mode (user, 14 Dec): a card picked up stays up when the hand
    lifts. A finger or the tip that lands on it drags it further; a finger
    on anything else pans, and the host keeps the carried cards at their
    place on the screen, so they travel with the view. The tip writes
    nothing while a card is carried. Single taps do nothing (no drop by
    accident), except on the delete mark; a double tap (finger or pen, two
    taps within DOUBLE_TAP_TIME and DOUBLE_TAP_DIST) drops the cards where
    they show and ends carry mode. There is no edge pan: a pan carries;
  - no two-finger, side-button or pen pan (D3); a second finger is ignored;
  - palm: a finger landing while the pen is near (down, seen within
    PALM_WINDOW, or ctx.pen_near) is a palm until it lifts (PALM_LATCH); a
    pen event during a finger gesture cancels it and latches it as a palm;
  - lifting a card lifts the cards ctx.linked gives (D15);
  - a finger that lands on the selected card's rotate handle turns the card
    (phase P9): no threshold, no hold, no tap; it ends at the lift.

Pure Lua: no globals, no host calls. Bad events (missing numbers, unknown
src or phase) are ignored, never raised.
]]

local pen = require("eink.pen")

local Gs = {}

local abs, sqrt, max = math.abs, math.sqrt, math.max
local MM = pen.MM
local TH = pen.THRESHOLDS

--- Named timings and distances (plan §4.2, decisions D3, D4).
Gs.T = {
  FINGER_HOLD = 0.5,              -- s: KOReader's ges_hold_interval
  PAN_THRESHOLD = 66,             -- px per axis: KOReader's PAN_THRESHOLD
                                  -- (scaleByDPI(35) on the Libra Colour)
  PEN_TIP_HOLD = 0.8,             -- s: the pen tip held still selects and lifts (D4)
  STILL = TH.tap.move * MM,       -- px: "still" for the pen, as the recognizer's tap
  HOLD_DRAG = TH.tap.move * MM,   -- px: after a hold, a move this far drags or pans
  DOT_TIME = TH.dot.time,         -- s: no pen-tip lift this soon after writing
  TAP_TIME = TH.hold.time,        -- s: a tap is shorter than this
  DESELECT_SLOP = TH.tap.move * MM, -- px: a pen tap on empty canvas moves less
  PALM_WINDOW = 1.0,              -- s: koreader.pen PALM_WINDOW
  TAP_DELAY = 0.25,               -- s: koreader.pen TAP_DELAY, a finger tap waits
  DOUBLE_TAP_TIME = 0.4,          -- s: from the first tap's lift to the second's touch
  DOUBLE_TAP_DIST = 40,           -- px: the second tap lands this near the first
}

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

function Gs.new(opts)
  opts = type(opts) == "table" and opts or {}
  local T = {}
  for k, v in pairs(Gs.T) do T[k] = v end
  if type(opts.T) == "table" then
    for k, v in pairs(opts.T) do
      if Gs.T[k] ~= nil and finite(v) and v >= 0 then T[k] = v end
    end
  end
  if finite(opts.pan_threshold) and opts.pan_threshold > 0 then T.PAN_THRESHOLD = opts.pan_threshold end
  local view = opts.view
  if type(view) ~= "table" or not (finite(view.x) and finite(view.y) and finite(view.w) and finite(view.h)) then
    view = nil
  end
  return {
    T = T,
    view = view,
    pen_tip_hold = opts.pen_tip_hold ~= false,
    pen = nil,        -- the tip or eraser contact
    pen_t = nil,      -- last time the pen was seen
    finger = nil,     -- the one finger contact that counts
    palms = {},       -- slot -> true: latched palms
    extra = {},       -- slot -> true: further fingers, ignored
    lifted = nil,     -- the carried cards: { id, ids, by, hx, hy } (hx, hy: the
                      -- offset the hand gave them, screen px)
    selected = nil,
    tap = nil,        -- a finger tap waiting for TAP_DELAY
    last_tap = nil,   -- while carrying: the last single tap { src, x, y, t }
    timers = {},      -- name -> time
  }
end

local function emit(out, t) out[#out + 1] = t end

local function call(ctx, name, ...)
  local f = ctx and ctx[name]
  if type(f) ~= "function" then return nil end
  local ok, a, b = pcall(f, ...)
  if not ok then return nil end
  return a, b
end

local function near(m, t, ctx)
  if m.pen then return true end
  if m.pen_t and t - m.pen_t <= m.T.PALM_WINDOW then return true end
  return call(ctx, "pen_near", t) == true
end

function Gs.next_timer(m)
  local at
  for _, v in pairs(m.timers) do
    if not at or v < at then at = v end
  end
  return at
end

local function timer_intent(m, out)
  local at = Gs.next_timer(m)
  if at then emit(out, { kind = "timer", at = at }) end
end

local function ids_of(m, id, ctx)
  local ids = { id }
  local more = call(ctx, "linked", id)
  if type(more) == "table" then
    for _, v in ipairs(more) do
      if v ~= id then ids[#ids + 1] = v end
    end
  end
  return ids
end

local function lift(m, id, by, ctx, out)
  if m.selected ~= id then
    m.selected = id
    emit(out, { kind = "select", id = id })
  end
  m.lifted = { id = id, ids = ids_of(m, id, ctx), by = by, hx = 0, hy = 0 }
  m.last_tap = nil
  emit(out, { kind = "lift", id = id, ids = m.lifted.ids, by = by })
end

-- The carried cards dragged by a contact that started at hand offset bx, by
-- and moved dx, dy since.
local function drag(m, bx, by, dx, dy, out)
  local L = m.lifted
  L.hx, L.hy = bx + dx, by + dy
  emit(out, { kind = "drag", id = L.id, ids = L.ids, dx = L.hx, dy = L.hy })
end

-- Carry mode ends: the cards stay where they show (a double tap).
local function drop(m, out)
  local L = m.lifted
  emit(out, { kind = "drop", id = L.id, ids = L.ids, dx = L.hx, dy = L.hy, by = "double_tap" })
  emit(out, { kind = "deselect", id = L.id })
  m.lifted, m.selected, m.last_tap = nil, nil, nil
end

local function has(list, id)
  for _, v in ipairs(list or {}) do if v == id then return true end end
  return false
end

-- A single tap while carrying: true when it is the second of a double tap.
local function second_tap(m, src, x, y, t0, t)
  local T, lt = m.T, m.last_tap
  if lt and lt.src == src and t0 - lt.t <= T.DOUBLE_TAP_TIME
    and sqrt((x - lt.x) ^ 2 + (y - lt.y) ^ 2) <= T.DOUBLE_TAP_DIST then
    m.last_tap = nil
    return true
  end
  m.last_tap = { src = src, x = x, y = y, t = t }
  return false
end

-- Ends the finger's gesture as a palm after all, and latches its slot.
local function palm_finger(m, out)
  local f = m.finger
  if not f then return end
  if f.state == "panning" then
    emit(out, { kind = "pan_cancel" })
  elseif f.state == "turning" then
    emit(out, { kind = "turn", phase = "cancel", id = f.id })
  elseif f.state == "dragging" and m.lifted then
    -- The cards go back to where this contact found them; they stay carried.
    drag(m, f.bx, f.by, 0, 0, out)
  end
  m.palms[f.slot] = true
  m.finger = nil
  m.timers.finger = nil
end

local function pen_seen(m, t, out)
  m.pen_t = t
  if m.finger then palm_finger(m, out) end
  if m.tap then
    m.tap, m.timers.tap = nil, nil
  end
end

-- The pen tip ----------------------------------------------------------------

local tip
function tip(m, ev, ctx, out)
  local t, x, y = ev.t, ev.x, ev.y
  local T = m.T
  if ev.phase == "down" then
    if m.pen and m.pen.mode ~= "erase" then
      -- A second down without an up: end the first contact where it was.
      local p = m.pen
      tip(m, { src = "tip", phase = "up", x = p.x or p.x0, y = p.y or p.y0, t = t }, ctx, out)
    end
    pen_seen(m, t, out)
    local id, part = call(ctx, "hit", x, y)
    if id ~= nil and part == "delete" and id == m.selected then
      -- The delete mark acts on the tip's lift, as a finger tap does: the
      -- contact stays the machine's until then (no stray pen nearby).
      m.pen = { mode = "delete", id = id, x0 = x, y0 = y, t0 = t }
      return
    end
    local L = m.lifted
    if L then
      -- Carrying: the tip writes nothing; on a carried card it drags it.
      local on = id ~= nil and part == "carried" and has(L.ids, id)
      m.pen = { mode = on and "carry" or "carry_tap", x0 = x, y0 = y, t0 = t, bx = L.hx, by = L.hy }
      return
    end
    m.pen = { mode = "ink", x0 = x, y0 = y, t0 = t, id = id }
    emit(out, { kind = "ink", phase = "down", x = x, y = y, t = t })
    if m.pen_tip_hold and id ~= nil and call(ctx, "in_field", id, x, y) ~= true then
      local last = call(ctx, "recent_ink_t")
      if not (finite(last) and t - last < T.DOT_TIME) then
        m.timers.tip = t + T.PEN_TIP_HOLD
      end
    end
    return
  end
  local p = m.pen
  if not p or p.mode == "erase" then return end
  m.pen_t = t
  local dx, dy = x - p.x0, y - p.y0
  if ev.phase == "move" then
    p.x, p.y = x, y
    if p.mode == "ink" then
      emit(out, { kind = "ink", phase = "move", x = x, y = y, t = t })
      if m.timers.tip then
        if sqrt(dx * dx + dy * dy) > T.STILL then m.timers.tip = nil end
      end
    elseif p.mode == "carry" and m.lifted then
      drag(m, p.bx, p.by, dx, dy, out)
    end
  elseif ev.phase == "up" then
    m.timers.tip = nil
    local tap = t - p.t0 < T.TAP_TIME and sqrt(dx * dx + dy * dy) <= T.DESELECT_SLOP
    if p.mode == "ink" then
      emit(out, { kind = "ink", phase = "up", x = x, y = y, t = t })
      if m.selected and tap and call(ctx, "hit", x, y) == nil then
        emit(out, { kind = "deselect", id = m.selected })
        m.selected = nil
      end
    elseif p.mode == "delete" then
      local id, part = call(ctx, "hit", x, y)
      if tap and id == p.id and part == "delete" and m.selected == p.id then emit(out, { kind = "delete", id = p.id }) end
    elseif (p.mode == "carry" or p.mode == "carry_tap") and m.lifted then
      if p.mode == "carry" then drag(m, p.bx, p.by, dx, dy, out) end
      -- The tip that picked the card up does not count as a tap.
      if tap and not p.lifting and second_tap(m, "pen", p.x0, p.y0, p.t0, t) then drop(m, out) end
    end
    m.pen = nil
  end
end

local function eraser(m, ev, out)
  if ev.phase == "down" then
    pen_seen(m, ev.t, out)
    if m.pen then return end
    m.pen = { mode = "erase", x0 = ev.x, y0 = ev.y, t0 = ev.t }
    emit(out, { kind = "erase", phase = "down", x = ev.x, y = ev.y, t = ev.t })
    return
  end
  if not m.pen or m.pen.mode ~= "erase" then return end
  m.pen_t = ev.t
  emit(out, { kind = "erase", phase = ev.phase, x = ev.x, y = ev.y, t = ev.t })
  if ev.phase == "up" then m.pen = nil end
end

-- One finger -------------------------------------------------------------------

local finger

-- A finger that moved far enough from where it landed (or from its hold):
-- it drags the carried cards when it landed on them, else it pans.
local function start_moving(m, f, dx, dy, out)
  local L = m.lifted
  if L and f.part == "carried" and has(L.ids, f.id) then
    f.state, f.bx, f.by = "dragging", L.hx, L.hy
    drag(m, f.bx, f.by, dx, dy, out)
  else
    f.state = "panning"
    emit(out, { kind = "pan", dx = dx, dy = dy })
  end
end

function finger(m, ev, ctx, out)
  local slot = ev.slot == nil and 0 or ev.slot
  local t, x, y = ev.t, ev.x, ev.y
  local T = m.T
  local ph = ev.phase
  if ph == "down" then
    if m.finger and m.finger.slot == slot then
      -- A second down on the same slot: the first contact was lost.
      finger(m, { src = "finger", phase = "cancel", slot = slot, x = x, y = y, t = t }, ctx, out)
    end
    m.palms[slot], m.extra[slot] = nil, nil
    if near(m, t, ctx) then
      m.palms[slot] = true
      return
    end
    if m.finger then
      m.extra[slot] = true
      return
    end
    local id, part = call(ctx, "hit", x, y)
    m.finger = { slot = slot, state = "pending", x0 = x, y0 = y, t0 = t, x = x, y = y, id = id, part = part }
    if part == "turn" and id ~= nil and id == m.selected then
      m.finger.state = "turning"
      emit(out, { kind = "turn", phase = "start", id = id, x = x, y = y })
      return
    end
    m.timers.finger = t + T.FINGER_HOLD
    if m.tap then m.tap, m.timers.tap = nil, nil end
    return
  end
  if m.palms[slot] or m.extra[slot] then
    if ph == "up" or ph == "cancel" then m.palms[slot], m.extra[slot] = nil, nil end
    return
  end
  local f = m.finger
  if not f or f.slot ~= slot then return end
  if ph == "cancel" then
    if f.state == "panning" then emit(out, { kind = "pan_cancel" }) end
    if f.state == "turning" then emit(out, { kind = "turn", phase = "cancel", id = f.id }) end
    if f.state == "dragging" and m.lifted then drag(m, f.bx, f.by, 0, 0, out) end
    m.finger, m.timers.finger = nil, nil
    return
  end
  if near(m, t, ctx) then
    palm_finger(m, out)
    if ph == "up" then m.palms[slot] = nil end
    return
  end
  local dx, dy = x - f.x0, y - f.y0
  f.x, f.y = x, y
  if ph == "hold" then
    if f.state == "pending" and abs(dx) < T.PAN_THRESHOLD and abs(dy) < T.PAN_THRESHOLD then
      m.timers.finger = nil
      if m.lifted then
        f.state = "held" -- carrying: a hold picks up nothing more
      elseif f.id ~= nil and f.part ~= "delete" then
        lift(m, f.id, "finger", ctx, out)
        f.state, f.bx, f.by, f.part = "dragging", 0, 0, "carried"
      else
        f.state = "held"
      end
    end
    return
  end
  if ph == "move" then
    if f.state == "pending" then
      if abs(dx) >= T.PAN_THRESHOLD or abs(dy) >= T.PAN_THRESHOLD then
        m.timers.finger = nil
        start_moving(m, f, dx, dy, out)
      end
    elseif f.state == "held" then
      if sqrt(dx * dx + dy * dy) >= T.HOLD_DRAG then start_moving(m, f, dx, dy, out) end
    elseif f.state == "panning" then
      emit(out, { kind = "pan", dx = dx, dy = dy })
    elseif f.state == "turning" then
      emit(out, { kind = "turn", phase = "move", id = f.id, x = x, y = y })
    elseif f.state == "dragging" and m.lifted then
      drag(m, f.bx, f.by, dx, dy, out)
    end
    return
  end
  if ph == "up" then
    m.timers.finger = nil
    if f.state == "pending" then
      if t - f.t0 < T.FINGER_HOLD and abs(dx) < T.PAN_THRESHOLD and abs(dy) < T.PAN_THRESHOLD then
        if f.part == "delete" and f.id ~= nil and f.id == m.selected then
          m.tap = { x = x, y = y, id = f.id, t0 = t, delete = true }
          m.timers.tap = t + T.TAP_DELAY
        elseif m.lifted then
          -- Carrying: a single tap does nothing; the second of a double tap drops.
          if second_tap(m, "finger", f.x0, f.y0, f.t0, t) then
            m.tap = { x = x, y = y, t0 = t, double = true }
            m.timers.tap = t + T.TAP_DELAY
          end
        else
          m.tap = { x = x, y = y, id = f.id, t0 = t }
          m.timers.tap = t + T.TAP_DELAY
        end
      end
    elseif f.state == "panning" then
      emit(out, { kind = "pan", dx = dx, dy = dy })
      emit(out, { kind = "pan_end", dx = dx, dy = dy })
    elseif f.state == "turning" then
      emit(out, { kind = "turn", phase = "end", id = f.id, x = x, y = y })
    elseif f.state == "dragging" and m.lifted then
      drag(m, f.bx, f.by, dx, dy, out) -- the cards stay up (carry mode)
    end
    m.finger = nil
  end
end

local function valid(ev)
  if type(ev) ~= "table" then return false end
  if not (finite(ev.t) and finite(ev.x) and finite(ev.y)) then return false end
  return true
end

--- One input event (see the header). Returns the list of intents.
function Gs.input(m, ev, ctx)
  local out = {}
  if not valid(ev) then return out end
  -- Timers due before this event run first, so the order stays true.
  local due = Gs.next_timer(m)
  if due and due <= ev.t then
    out = Gs.step(m, ev.t, ctx)
    for i = #out, 1, -1 do
      if out[i].kind == "timer" then table.remove(out, i) end
    end
  end
  local src = ev.src
  if src == "tip" then
    tip(m, ev, ctx, out)
  elseif src == "eraser" then
    eraser(m, ev, out)
  elseif src == "button" then
    pen_seen(m, ev.t, out)
    if ev.phase == "down" or ev.phase == "up" then
      emit(out, { kind = "button", phase = ev.phase, x = ev.x, y = ev.y, t = ev.t })
    end
  elseif src == "finger" then
    finger(m, ev, ctx, out)
  end
  timer_intent(m, out)
  return out
end

--- Runs the timers due by time t. Returns the list of intents.
function Gs.step(m, t, ctx)
  local out = {}
  if not finite(t) then return out end
  local T = m.T
  -- Pen tip held still on a card: lift it (D4).
  if m.timers.tip and m.timers.tip <= t then
    m.timers.tip = nil
    local p = m.pen
    if p and p.mode == "ink" and p.id ~= nil and not m.lifted then
      emit(out, { kind = "cancel_ink" })
      lift(m, p.id, "tip", ctx, out)
      p.mode, p.bx, p.by, p.lifting = "carry", 0, 0, true
    end
  end
  -- Finger held still: KOReader's hold.
  if m.timers.finger and m.timers.finger <= t then
    m.timers.finger = nil
    local f = m.finger
    if f and f.state == "pending" then
      local ev = { src = "finger", phase = "hold", slot = f.slot, x = f.x, y = f.y, t = t }
      finger(m, ev, ctx, out)
    end
  end
  -- A finger tap, once no pen came near.
  if m.timers.tap and m.timers.tap <= t then
    m.timers.tap = nil
    local tp = m.tap
    m.tap = nil
    if tp and not (m.pen_t and m.pen_t >= tp.t0) and call(ctx, "pen_near", t) ~= true then
      if tp.delete then
        if m.selected == tp.id then emit(out, { kind = "delete", id = tp.id }) end
      elseif tp.double then
        if m.lifted then drop(m, out) end
      elseif tp.id ~= nil then
        emit(out, { kind = "tap", x = tp.x, y = tp.y, id = tp.id })
      elseif m.selected then
        emit(out, { kind = "deselect", id = m.selected })
        m.selected = nil
      end
    end
  end
  timer_intent(m, out)
  return out
end

--- Drops every contact; a lifted card is put back, a pan is undone.
function Gs.cancel(m)
  local out = {}
  if m.finger then
    if m.finger.state == "panning" then emit(out, { kind = "pan_cancel" }) end
    m.finger = nil
  end
  if m.lifted then
    emit(out, { kind = "cancel_drag", id = m.lifted.id, ids = m.lifted.ids })
    m.lifted = nil
  end
  m.pen, m.tap, m.last_tap = nil, nil, nil
  m.timers = {}
  m.palms, m.extra = {}, {}
  return out
end

--- Cards `ids` are gone (deleted): a carry or selection of them ends with no
--- intent (the host already redrew their place); contacts that dragged them
--- do nothing more.
function Gs.release(m, ids)
  if type(m) ~= "table" or type(ids) ~= "table" then return end
  local L = m.lifted
  local hit = false
  if L then
    for _, id in ipairs(ids) do
      if id == L.id or has(L.ids, id) then hit = true end
    end
  end
  if hit then
    m.lifted, m.last_tap = nil, nil
    if m.finger and m.finger.state == "dragging" then m.finger.state = "gone" end
    if m.pen and (m.pen.mode == "carry" or m.pen.mode == "carry_tap") then m.pen.mode = "ignore" end
  end
  if m.pen and m.pen.mode == "delete" and has(ids, m.pen.id) then m.pen.mode = "ignore" end
  if m.selected ~= nil and has(ids, m.selected) then m.selected = nil end
  if m.tap and m.tap.id ~= nil and has(ids, m.tap.id) then m.tap, m.timers.tap = nil, nil end
end

--- Whether a contact routed to the stylus callback is a palm (plan §4.4
--- point 2): tool 2 or 3 (MT_TOOL_PALM has the value of the eraser) without
--- the eraser or side-button latch, on a slot the pen does not own.
--- c = { tool =, eraser =, button =, owned = }.
function Gs.palm_contact(c)
  if type(c) ~= "table" then return false end
  if c.tool ~= 2 and c.tool ~= 3 then return false end
  if c.eraser or c.button or c.owned then return false end
  return true
end

return Gs
