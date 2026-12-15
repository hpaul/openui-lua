--[[
The pen on KOReader: live ink while the pen writes, then the meaning of the
strokes (adapters/eink/pen.lua) handed to the widget as an action.

    local kpen = require("koreader.pen")
    local p = kpen.new{
      widget = self,                                  -- repainted when ink fades
      items = function() return self.page.items end,  -- what is on screen now
      boxes = function() return self.page.boxes end,  -- where each node is now
      node = function(id) return self.session:node(id) end,
      on_action = function(action, gesture, strokes) end,
      keep = function(gesture, strokes) return true end, -- optional, below
      line_height = function(role) return px end,      -- optional, eink.pen ctx
      -- optional, for a widget whose coordinates move (the canvas, below):
      origin = function() return x, y end,             -- screen place of (0, 0)
      before_down = function(x, y, mode) end,          -- a contact lands (screen x, y);
                                                       -- "held": the contact draws nothing
      on_tip = function(phase, x, y, mode) end,        -- every pen frame (screen x, y)
      before_decide = function(strokes) end,           -- a group is about to be decided
      sink = function(strokes, g) end,                 -- kept free ink goes here
      paint_kept = false,                              -- paintTo draws only live ink
    }
    p:start()                    -- while the widget is shown
    p:stop()                     -- on close
    p:paintTo(bb, x, y)          -- at the end of the widget's paintTo
    p:hasInk(id)                 -- field `id` holds handwriting
    p:lastSeen()                 -- when the pen was last near (seconds), or nil
    p:clear()                    -- forget all ink (a new page)
    p:fieldPNG(id)               -- base64 PNG of a field's handwriting
    p:takeStroke()               -- the stroke being drawn becomes a drag (canvas)
    p:freeInk(), p:fieldInk()    -- the kept ink, to save it
    p:setInk(free, fields)       -- and to put it back
    kpen.png(strokes)            -- base64 PNG of any strokes
    kpen.pagePNG(w, h, paint)    -- base64 PNG of a whole page: paint(bb)
                                 -- draws it, scaled to PAGE_PNG_MAX_SIDE

Input. Input:registerStylusCallback (KOReader 2026.07, frontend/device/
input.lua) hands every frame of a stylus slot to the callback before gesture
detection; returning true keeps the pen away from gesture detection, so the
pen draws and fingers still tap, swipe and pan as usual. A slot with id >= 0
is touching; id -1 is hovering or out of range (on the Kobo, KOReader turns a
frame with ABS_MT_PRESSURE 0, which the Elan panel sends while hovering,
into id -1). The slot carries no pressure, so one event adjust hook
(Input:registerEventAdjustHook, registered once per process) keeps the last
ABS_MT_PRESSURE of a pen frame; the ink is PEN_MIN to PEN_MAX pixels wide by
pressure, or PEN wide where there is none (the emulator).

Tools. While the side button is held (KOReader "Highlighter", BTN_STYLUS2)
pen-down selects: the item under the pen gets the action of a tap at once,
and that contact draws no ink. With the eraser (KOReader "Eraser",
BTN_STYLUS) the pen rubs out the strokes it touches, of fields, of free ink
and of ink not decided yet.

Live ink. Each new piece of a stroke is drawn straight into the screen
buffer; its box joins a dirty rectangle, refreshed with REFRESH ("fast")
at most every INTERVAL seconds, so the panel gets about 20 small refreshes
a second while the pen sends about 257 frames. paintTo draws the same ink,
so a repaint of the widget keeps it.

Deciding. At pen-up the host waits eink.pen's wait() for another stroke of
the same group (a tick's second leg, the next letter); a stroke that starts
far from the group decides the group at once. Then the action goes to
on_action; nil when the ink means nothing there (on_action still gets the
gesture, so a tap outside every item can reach the widget's own buttons).
Ink that becomes a field's handwriting stays drawn in that field (and moves
with it when the page is laid out again); any other ink fades with one "ui"
refresh of its box, unless the widget keeps it.

Free ink (a document page, as on paper). With opts.keep, ink that means
nothing (no action) is asked about: when keep(gesture, strokes) is true it
stays on the page as free ink, in widget coordinates, drawn by paintTo
(at most MAX_FREE_STROKES strokes), and on_action gets { kind = "keep" }.
A scribble that means nothing rubs out the free strokes under it
(eink.pen's scrub) and fades with them: { kind = "scrub", count = n }.
The eraser rubs out free ink too; when the eraser lifts after taking
some, on_action gets { kind = "erase", count = n }. These three kinds come
from this module, not from eink.pen's ACTIONS.

Dots. After a group that was writing (kept as free ink, handwriting in a
field, or writing that faded), the pen keeps it as ctx.recent
(eink.pen's recent), so a tap right after it and near it is the
writing's dot, not a press (eink.pen "Dots"). The side button's tap has
no time and is never a dot.

Palm rejection. A hand resting on the panel arrives as finger touches,
which KOReader turns into taps. The same event hook notes the time of every
pen frame, hovering ones included (the Elan panel reports the pen while it
is near, not only while it touches), and near() is true while the pen is
near the panel and for PALM_WINDOW seconds after. A palm often lands before
the pen is near enough to be seen, so widgets pass finger taps through
fingerTap(), which runs them only after TAP_DELAY seconds without the pen
(Windows waits 250 ms on inking surfaces for the same reason). KOReader
routes every contact in its pen slot to the stylus callback, a finger
included; onSlot gives finger contacts back to gesture detection, so a hand
never draws.

Palm as a tool. MT_TOOL_PALM has the eraser's value (2), so KOReader
routes a palm the panel flags to the stylus callback. A contact with tool 2
or 3 but without the eraser or side-button latch, on a slot the pen does
not own, is a palm (eink.canvas.gesture palm_contact): it never erases or
draws, it counts as the pen being near (fingers are rejected), and its
contact is dropped from KOReader's gesture detector, so it does not pair
with the next finger as a two-finger gesture (plan §4.4 point 2). Frames of
another slot while the pen is down are ignored. near() also counts the last
pen frame this pen handled (the emulator's pen sends no tool type).

A moving widget (the canvas, hosts/koreader/canvas/app.lua) passes
opts.origin, so the pen's coordinates are those of the card the pen
writes on; opts.before_down lets it pick that card when a contact lands
(the group in progress is decided first if it belongs elsewhere);
opts.on_tip sees every frame (its gesture machine lifts a card when the
tip is held still: takeStroke() then drops the stroke and stops drawing
until the lift; before_down returning "held" makes a tip contact draw
nothing from the start, while the canvas carries a card); opts.before_decide
sees each group just before it is decided and may give it to another card
(its origin, items and sink change; the group's points move with the
origin: ink that starts on empty canvas but touches a card is decided on
that card); opts.sink takes kept free ink instead of this pen's own
free list (writing on empty canvas becomes an ink card); with
opts.paint_kept == false, paintTo draws only the ink not decided yet,
because the widget draws kept ink itself.

Every decided gesture is logged at info level ("openui pen:"), so a session
on the device can be read back from KOReader's crash.log.

KOReader host code: uses KOReader's widgets, input and Blitbuffer.
]]

local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local Device = require("device")
local Geom = require("ui/geometry")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local time = require("ui/time")
local T = require("eink.tokens")
local pen = require("eink.pen")
local paint = require("koreader.paint")

local Screen = Device.screen
local floor, ceil, max, min, sqrt = math.floor, math.ceil, math.max, math.min, math.sqrt

local K = {}

K.INTERVAL = 0.05            -- s: at most one live-ink refresh per this time
K.REFRESH = "fast"           -- waveform of live ink (CLAUDE.md: pen ink uses "fast")
K.FADE = "ui"                -- waveform that clears ink that meant nothing
K.PEN = T.pen.medium         -- px: ink width when the pen reports no pressure
K.PEN_MIN, K.PEN_MAX = 2, 5  -- px: ink width at light and at full pressure
K.PRESSURE_LOW, K.PRESSURE_HIGH = 300, 3800 -- raw ABS_MT_PRESSURE mapped to PEN_MIN..PEN_MAX
K.PRESSURE_FULL = 4095       -- the Elan panel's largest pressure (measured)
K.MIN_STEP = 1.5             -- px: a new point at least this far from the last one
K.MARGIN = 4                 -- px: added round every refreshed box
K.PNG_PAD = 16               -- px of paper round the ink in a PNG
K.PNG_MAX_SIDE = 4000        -- px: larger ink is not exported
K.PAGE_PNG_MAX_SIDE = 1120   -- px: a whole-page PNG is scaled down to this longer side (2/3 of the panel)
K.MAX_FREE_STROKES = 2000    -- free-ink strokes kept on one page
K.MAX_POINTS = pen.LIMITS.points -- points kept of one stroke
K.MAX_GROUP = pen.LIMITS.strokes -- strokes in one undecided group
K.MAX_FIELD_STROKES = 2000   -- strokes kept in one field
K.PALM_WINDOW = pen.THRESHOLDS.palm.window -- s: finger touches are ignored this long after the pen was near
K.TAP_DELAY = pen.THRESHOLDS.palm.tap_delay -- s: a finger tap waits this long for the pen before it counts

-- Linux input codes (linux/input-event-codes.h) and KOReader's tool types.
local EV_ABS, ABS_MT_TOOL_TYPE, ABS_MT_PRESSURE = 3, 0x37, 0x3a
local TOOL_FINGER, TOOL_ERASER, TOOL_HIGHLIGHTER = 0, 2, 3

--- Whether a contact routed to the stylus callback is a palm (plan §4.4
--- point 2; the same rule as eink.canvas.gesture palm_contact).
function K.palm(tool, eraser, button, owned)
  if tool ~= TOOL_ERASER and tool ~= TOOL_HIGHLIGHTER then return false end
  return not (eraser or button or owned)
end

-- ---------------------------------------------------------------------------
-- Drawing strokes
-- ---------------------------------------------------------------------------

local seg = { 0, 0, 0, 0 }

--- Draws one stroke (points { x, y, w }) with (ox, oy) as origin, its
--- points shifted by (dx, dy) (optional). koreader.canvas.card draws a
--- card's ink with it too.
local function draw_stroke(bb, ox, oy, s, dx, dy)
  dx, dy = dx or 0, dy or 0
  local n = #s
  if n == 0 then return end
  if n == 1 then
    local p = s[1]
    local w = p.w or K.PEN
    bb:paintRect(floor(ox + p.x + dx - w / 2 + 0.5), floor(oy + p.y + dy - w / 2 + 0.5), w, w, paint.INK)
    return
  end
  for i = 2, n do
    local a, b = s[i - 1], s[i]
    seg[1], seg[2], seg[3], seg[4] = a.x + dx, a.y + dy, b.x + dx, b.y + dy
    paint.stroke(bb, ox, oy, seg, b.w or K.PEN, nil, false)
  end
end

K.draw_stroke = draw_stroke

local function grow(r, x, y, w)
  local m = w / 2 + K.MARGIN
  if not r then return { x0 = x - m, y0 = y - m, x1 = x + m, y1 = y + m } end
  r.x0, r.y0, r.x1, r.y1 = min(r.x0, x - m), min(r.y0, y - m), max(r.x1, x + m), max(r.y1, y + m)
  return r
end

local function geom_of(r, ox, oy)
  local x, y = floor(r.x0 + ox), floor(r.y0 + oy)
  return Geom:new{ x = x, y = y, w = ceil(r.x1 + ox) - x, h = ceil(r.y1 + oy) - y }
end

--- The box of some strokes, with room for the nib, or nil.
local function box_of(strokes)
  local x, y, w, h = pen.bounds(strokes)
  if not x then return nil end
  local m = K.PEN_MAX / 2 + K.MARGIN
  return { x0 = x - m, y0 = y - m, x1 = x + w + m, y1 = y + h + m }
end

--- The box of the strokes of `before` that are not in `kept`, or nil.
local function gone_box(before, kept)
  local left = {}
  for _, s in ipairs(kept) do left[s] = true end
  local gone = {}
  for _, s in ipairs(before) do
    if not left[s] then gone[#gone + 1] = s end
  end
  return box_of(gone)
end

local function union(a, b)
  if not a then return b end
  if not b then return a end
  return { x0 = min(a.x0, b.x0), y0 = min(a.y0, b.y0), x1 = max(a.x1, b.x1), y1 = max(a.y1, b.y1) }
end

-- ---------------------------------------------------------------------------
-- PNG export
-- ---------------------------------------------------------------------------

local function base64(data) return require("ffi/sha2").bin_to_base64(data) end

--- `bb` as base64 PNG (bb is freed). Returns nil and a message when it cannot.
local function encode_png(bb)
  local path = DataStorage:getDataDir() .. "/cache/openui-ink.png"
  local ok, err = pcall(bb.writePNG, bb, path)
  bb:free()
  if not ok then return nil, "writing the PNG failed: " .. tostring(err) end
  local f = io.open(path, "rb")
  if not f then return nil, "the PNG was not written" end
  local data = f:read("*a")
  f:close()
  os.remove(path)
  return base64(data)
end

--- The strokes drawn black on white, cropped to the ink with PNG_PAD round
--- it, as base64 PNG. Returns nil and a message when it cannot.
function K.png(strokes)
  local x, y, w, h = pen.bounds(strokes)
  if not x then return nil, "no ink" end
  local pad = K.PNG_PAD
  local bw, bh = ceil(w + 2 * pad), ceil(h + 2 * pad)
  if bw > K.PNG_MAX_SIDE or bh > K.PNG_MAX_SIDE then return nil, "the ink is too large" end
  local bb = Blitbuffer.new(bw, bh, Blitbuffer.TYPE_BB8)
  bb:fill(Blitbuffer.COLOR_WHITE)
  for _, s in ipairs(strokes) do draw_stroke(bb, pad - x, pad - y, s) end
  return encode_png(bb)
end

--- A whole page, w x h pixels, as base64 grey PNG: paint(bb) draws it on
--- white, then it is scaled (smoothly, by MuPDF) so its longer side is at
--- most max_side (PAGE_PNG_MAX_SIDE). Returns nil and a message when it cannot.
function K.pagePNG(w, h, paint_fn, max_side)
  w, h = floor(w), floor(h)
  if w <= 0 or h <= 0 or w > K.PNG_MAX_SIDE or h > K.PNG_MAX_SIDE then return nil, "bad page size" end
  local bb = Blitbuffer.new(w, h, Blitbuffer.TYPE_BB8)
  bb:fill(Blitbuffer.COLOR_WHITE)
  local ok, err = pcall(paint_fn, bb)
  if not ok then
    bb:free()
    return nil, "drawing the page failed: " .. tostring(err)
  end
  local side = max_side or K.PAGE_PNG_MAX_SIDE
  local scale = side / max(w, h)
  if scale < 1 then
    local sw, sh = max(1, floor(w * scale + 0.5)), max(1, floor(h * scale + 0.5))
    local sok, scaled = pcall(function() return require("ui/renderimage"):scaleBlitBuffer(bb, sw, sh, true) end)
    if not sok then
      bb:free()
      return nil, "scaling the page failed: " .. tostring(scaled)
    end
    bb = scaled
  end
  return encode_png(bb)
end

-- ---------------------------------------------------------------------------
-- Pressure
-- ---------------------------------------------------------------------------

--- The last pen pressure of the input device and the time the pen was last
--- seen (hovering or touching), kept by one event adjust hook per process
--- (hooks chain and cannot be removed, so it is stored on the Input object
--- and shared by every pen of this module).
local function pressure_of(input)
  local st = input.openui_pen_pressure
  if st then return st end
  st = { tool = TOOL_FINGER }
  input.openui_pen_pressure = st
  if type(input.registerEventAdjustHook) == "function" then
    input:registerEventAdjustHook(function(_, ev)
      if ev.type == EV_ABS then
        if ev.code == ABS_MT_TOOL_TYPE then
          st.tool = ev.value
          if ev.value ~= TOOL_FINGER then st.seen = time.monotonic() end
        elseif ev.code == ABS_MT_PRESSURE and st.tool ~= TOOL_FINGER then
          st.value = ev.value
        end
      end
    end)
  end
  return st
end

local function width_for(raw)
  if type(raw) ~= "number" then return K.PEN end
  local share = (raw - K.PRESSURE_LOW) / (K.PRESSURE_HIGH - K.PRESSURE_LOW)
  if share < 0 then share = 0 elseif share > 1 then share = 1 end
  return floor(K.PEN_MIN + (K.PEN_MAX - K.PEN_MIN) * share + 0.5)
end

-- ---------------------------------------------------------------------------
-- The pen of one widget
-- ---------------------------------------------------------------------------

local Pen = {}
Pen.__index = Pen

function K.new(opts)
  local self = setmetatable({}, Pen)
  self.opts = opts
  self.widget = opts.widget
  self.fields = {}  -- field id -> { strokes =, x =, y = } (x, y: the field's box when written)
  self.free = {}    -- free ink the widget keeps, widget coordinates
  self.group = {}   -- strokes not decided yet
  self.token = 0    -- the current decision timer
  self.ctx = {
    node = function(id) return opts.node and opts.node(id) end,
    has_ink = function(id) return self:hasInk(id) end,
    line_height = opts.line_height,
  }
  return self
end

function Pen:items() return self.opts.items and self.opts.items() or {} end

function Pen:start()
  local input = Device.input
  if not input or type(input.registerStylusCallback) ~= "function" then
    logger.info("openui pen: this KOReader has no stylus callback; finger only")
    return
  end
  self.input = input
  self.pressure = pressure_of(input)
  self.callback = function(inp, slot) return self:onSlot(inp, slot) end
  input:registerStylusCallback(self.callback)
end

--- True while the pen is near the panel or was within PALM_WINDOW seconds:
--- finger touches then come from the resting hand.
function Pen:near()
  if self.down then return true end
  local now = time.monotonic()
  local seen = self.pressure and self.pressure.seen
  if seen ~= nil and time.to_s(now - seen) < K.PALM_WINDOW then return true end
  local frame = self.frame_at
  return frame ~= nil and time.to_s(now - frame) < K.PALM_WINDOW
end

--- When the pen was last seen, hovering or touching, in seconds of the
--- monotonic clock (time.to_s), or nil: the event hook's `seen`, or the last
--- pen frame this pen handled (the emulator's mouse pen sends no tool type).
--- The paper app asks about the page once this is long enough ago.
function Pen:lastSeen()
  local seen = self.pressure and self.pressure.seen
  local frame = self.frame_at
  if seen and frame then return time.to_s(math.max(seen, frame)) end
  if seen or frame then return time.to_s(seen or frame) end
  return nil
end

--- Runs fn (a finger tap's action) after TAP_DELAY seconds, unless the pen
--- is near now or comes near before then: then the tap was the hand.
function Pen:fingerTap(fn)
  if self:near() then
    logger.info("openui pen: finger tap ignored, pen near")
    return
  end
  local at = time.monotonic()
  UIManager:scheduleIn(K.TAP_DELAY, function()
    local seen = self.pressure and self.pressure.seen
    if self.down or (seen and seen >= at) then
      logger.info("openui pen: finger tap ignored, pen came near")
      return
    end
    fn()
  end)
end

--- Unregisters, unless another pen has registered since.
function Pen:stop()
  self.token = self.token + 1
  self.slot = nil
  if self.input and self.input.stylus_callback == self.callback then self.input:unregisterStylusCallback() end
  self.callback = nil
  self.down, self.stroke = nil, nil
end

function Pen:hasInk(id)
  local f = self.fields[id]
  return f ~= nil and #f.strokes > 0
end

function Pen:clear()
  self.fields, self.free, self.group, self.stroke, self.down = {}, {}, {}, nil, nil
  self.token = self.token + 1
end

--- The free ink and the field handwriting (field id -> { strokes =, x =, y = }),
--- for the widget to save. The lists are the pen's own: do not change them.
function Pen:freeInk() return self.free end

function Pen:fieldInk() return self.fields end

--- Puts saved ink back (after clear()): free strokes, and fields by id.
function Pen:setInk(free, fields)
  self.free = {}
  for i, s in ipairs(type(free) == "table" and free or {}) do
    if i > K.MAX_FREE_STROKES then break end
    self.free[i] = s
  end
  self.fields = {}
  for id, f in pairs(type(fields) == "table" and fields or {}) do
    if type(f) == "table" and type(f.strokes) == "table" then
      self.fields[id] = { strokes = f.strokes, x = f.x or 0, y = f.y or 0 }
    end
  end
end

--- Where a field's ink is drawn now: the shift of its box since it was written.
function Pen:shift(id, f)
  local boxes = self.opts.boxes and self.opts.boxes()
  local b = boxes and boxes[id]
  if not b then return nil end
  return b.x - f.x, b.y - f.y
end

function Pen:paintTo(bb, x, y)
  if self.opts.paint_kept == false then
    for _, s in ipairs(self.group) do draw_stroke(bb, x, y, s) end
    return
  end
  for id, f in pairs(self.fields) do
    local dx, dy = self:shift(id, f)
    if dx then
      for _, s in ipairs(f.strokes) do draw_stroke(bb, x, y, s, dx, dy) end
    end
  end
  for _, s in ipairs(self.free) do draw_stroke(bb, x, y, s) end
  for _, s in ipairs(self.group) do draw_stroke(bb, x, y, s) end
end

--- A field's handwriting as base64 PNG, or nil and a message.
function Pen:fieldPNG(id)
  local f = self.fields[id]
  if not f or #f.strokes == 0 then return nil, "no handwriting in this field" end
  return K.png(f.strokes)
end

-- Input ----------------------------------------------------------------------

--- The slot's position in widget coordinates.
function Pen:position(input, slot)
  local x, y = slot.x, slot.y
  if Screen:getTouchRotation() ~= Screen.DEVICE_ROTATED_UPRIGHT and input.gesture_detector then
    local ges = { ges = "tap", pos = Geom:new{ x = x, y = y, w = 0, h = 0 } }
    input.gesture_detector:adjustGesCoordinate(ges)
    x, y = ges.pos.x, ges.pos.y
  end
  return self:screenToLocal(x, y)
end

--- Screen x, y (rotation applied) in the pen's coordinates.
function Pen:screenToLocal(x, y)
  local ox, oy = self:origin()
  return x - ox, y - oy
end

--- The slot's screen position (rotation applied).
function Pen:screenPos(input, slot)
  local x, y = self:position(input, slot)
  local ox, oy = self:origin()
  return x + ox, y + oy
end

--- Drops KOReader's gesture contact of a palm's slot (plan §4.4 point 2).
local function drop_contact(input, slot)
  local gd = input and input.gesture_detector
  if not gd or type(gd.getContact) ~= "function" or type(gd.dropContact) ~= "function" then return end
  local ok, c = pcall(gd.getContact, gd, slot.slot)
  if ok and c then pcall(gd.dropContact, gd, c) end
end

function Pen:onSlot(input, slot)
  -- A finger in KOReader's pen slot is a hand: back to gesture detection.
  if slot.tool == TOOL_FINGER then return false end
  local eraser = input.stylus_eraser_active == true
  local button = input.stylus_highlighter_active == true
  -- Another slot while the pen is down: never the pen.
  if self.down and self.slot ~= nil and slot.slot ~= nil and slot.slot ~= self.slot then
    if K.palm(slot.tool, eraser, button, false) then drop_contact(input, slot) end
    return true
  end
  -- A palm flagged as tool 2 or 3: no ink, no erasing; the pen counts as near.
  if K.palm(slot.tool, eraser, button, self.down ~= nil) then
    self.frame_at = time.monotonic()
    if not self.palm_logged then
      self.palm_logged = true
      logger.info("openui pen: palm contact (tool", slot.tool, ") ignored")
    end
    drop_contact(input, slot)
    return true
  end
  self.frame_at = time.monotonic()
  if type(slot.x) ~= "number" or type(slot.y) ~= "number" then return true end
  local touching = type(slot.id) == "number" and slot.id >= 0
  local mode
  if touching and not self.down then
    mode = "ink"
    if button or slot.tool == TOOL_HIGHLIGHTER then
      mode = "select"
    elseif eraser or slot.tool == TOOL_ERASER then
      mode = "erase"
    end
    if self.opts.before_down then
      local sx, sy = self:screenPos(input, slot)
      if self.opts.before_down(sx, sy, mode) == "held" then mode = "held" end
    end
  end
  local x, y = self:position(input, slot)
  local t = slot.timev and time.to_s(slot.timev) or time.to_s(time.monotonic())
  if self.opts.on_tip and (touching or self.down) then
    local ox, oy = self:origin()
    local phase = (touching and not self.down) and "down" or (touching and "move" or "up")
    self.opts.on_tip(phase, x + ox, y + oy, mode or self.down)
  end
  if touching and not self.down then
    self.slot = slot.slot
    self.palm_logged = nil
    self:penDown(mode, x, y, t)
  elseif touching then
    self:penMove(x, y, t)
  elseif self.down then
    self:penUp()
  end
  return true
end

--- The canvas lifted a card with the pen tip (held still): the stroke being
--- drawn is dropped (its ink fades) and the pen draws nothing until it lifts.
--- The rest of the group is decided as usual.
function Pen:takeStroke()
  if self.down ~= "ink" then return end
  local s = self.stroke
  self.down, self.stroke = "held", nil
  if s then
    for i = #self.group, 1, -1 do
      if self.group[i] == s then table.remove(self.group, i) end
    end
    self:repaint(box_of({ s }))
  end
  if #self.group > 0 then
    local token = self.token
    UIManager:nextTick(function() if self.token == token then self:decide() end end)
  end
end

function Pen:point(x, y, t)
  local raw = self.pressure and self.pressure.value
  local p = { x = x, y = y, t = t, w = width_for(raw) }
  if type(raw) == "number" then p.p = raw / K.PRESSURE_FULL end
  return p
end

function Pen:penDown(mode, x, y, t)
  self.down = mode
  self.token = self.token + 1 -- a new stroke: the group is not decided yet
  if mode == "held" then return end -- draws nothing until it lifts (before_down)
  if mode == "select" then
    self:decide()
    local g = { kind = "tap", x = x, y = y, box = { x = x, y = y, w = 0, h = 0 } }
    self:hand(pen.action(g, self:items(), self.ctx), g, {})
    return
  end
  if mode == "erase" then
    self.erased = 0
    self:eraseAt(x, y)
    return
  end
  if #self.group > 0 and (not pen.joins(self.group, x, y) or #self.group >= K.MAX_GROUP) then self:decide() end
  local p = self:point(x, y, t)
  self.stroke = { p }
  self.group[#self.group + 1] = self.stroke
  local ox, oy = self:origin()
  draw_stroke(Screen.bb, ox, oy, self.stroke)
  self:dirty(x, y, p.w)
end

function Pen:penMove(x, y, t)
  if self.down == "held" then return end
  if self.down == "erase" then
    self:eraseAt(x, y)
    return
  end
  local s = self.stroke
  if self.down ~= "ink" or not s then return end
  local last = s[#s]
  if sqrt((x - last.x) ^ 2 + (y - last.y) ^ 2) < K.MIN_STEP or #s >= K.MAX_POINTS then return end
  local p = self:point(x, y, t)
  s[#s + 1] = p
  local ox, oy = self:origin()
  seg[1], seg[2], seg[3], seg[4] = last.x, last.y, x, y
  paint.stroke(Screen.bb, ox, oy, seg, p.w, nil, false)
  self:dirty(last.x, last.y, p.w)
  self:dirty(x, y, p.w)
end

function Pen:penUp()
  local was = self.down
  self.down, self.stroke, self.slot = nil, nil, nil
  if was == "erase" and (self.erased or 0) > 0 then
    local n = self.erased
    self.erased = 0
    self:hand({ kind = "erase", count = n }, { kind = "erase" }, {})
  end
  if was ~= "ink" or #self.group == 0 then return end
  local token = self.token
  local wait = pen.wait(self.group, self:items())
  if wait <= 0 then
    UIManager:nextTick(function() if self.token == token then self:decide() end end)
  else
    UIManager:scheduleIn(wait, function() if self.token == token then self:decide() end end)
  end
end

function Pen:origin()
  if self.opts.origin then return self.opts.origin() end
  local d = self.widget.dimen
  return d and d.x or 0, d and d.y or 0
end

--- Adds a point's box to the live-ink refresh, at most one per INTERVAL.
function Pen:dirty(x, y, w)
  self.rect = grow(self.rect, x, y, w)
  if self.flush_due then return end
  local now = time.to_s(time.monotonic())
  local wait = (self.last_flush or 0) + K.INTERVAL - now
  self.flush_due = true
  if wait <= 0 then
    self:flush()
  else
    UIManager:scheduleIn(wait, function() self:flush() end)
  end
end

function Pen:flush()
  self.flush_due = false
  if not self.rect or not self.callback then return end
  local g = geom_of(self.rect, self:origin())
  self.rect = nil
  self.last_flush = time.to_s(time.monotonic())
  UIManager:setDirty(nil, K.REFRESH, g)
end

--- Repaints the widget in `r` (widget coordinates) with a "ui" refresh.
function Pen:repaint(r)
  if not r then return end
  local g = geom_of(r, self:origin())
  UIManager:setDirty(self.widget, function() return K.FADE, g end)
end

-- Deciding -------------------------------------------------------------------

function Pen:hand(action, g, strokes)
  logger.info("openui pen:", g and g.kind, "->", action and (action.tap or action.kind) or "nothing",
    action and (action.id or action.target) or "")
  if self.opts.on_action then self.opts.on_action(action, g, strokes) end
end

--- Asks eink.pen what the group means, keeps or fades its ink, and hands
--- the action to the widget.
function Pen:decide()
  local strokes = self.group
  if #strokes == 0 then return end
  self.group = {}
  self.token = self.token + 1
  if self.opts.before_decide then
    -- The widget may give the group to another target: its points keep their place on the screen.
    local ox, oy = self:origin()
    self.opts.before_decide(strokes)
    local nx, ny = self:origin()
    if nx ~= ox or ny ~= oy then
      for _, s in ipairs(strokes) do
        for _, p in ipairs(s) do p.x, p.y = p.x + ox - nx, p.y + oy - ny end
      end
    end
  end
  local action, g = pen.decide(strokes, self:items(), self.ctx)
  local fade = box_of(strokes)
  if action and action.kind == "ink" then
    local f = self.fields[action.id]
    if not f then
      local b = self.opts.boxes and self.opts.boxes()[action.id]
      f = { strokes = {}, x = b and b.x or 0, y = b and b.y or 0 }
      self.fields[action.id] = f
    end
    local dx, dy = self:shift(action.id, f)
    for _, s in ipairs(strokes) do
      if #f.strokes < K.MAX_FIELD_STROKES then
        -- Kept in the coordinates of the field's box when first written.
        for _, p in ipairs(s) do p.x, p.y = p.x - (dx or 0), p.y - (dy or 0) end
        f.strokes[#f.strokes + 1] = s
      end
    end
    fade = nil
  elseif action and action.kind == "clear" then
    local f = self.fields[action.id]
    if f then
      local dx, dy = self:shift(action.id, f)
      local old = box_of(f.strokes)
      if old and dx then old.x0, old.y0, old.x1, old.y1 = old.x0 + dx, old.y0 + dy, old.x1 + dx, old.y1 + dy end
      fade = union(fade, old)
    end
    self.fields[action.id] = nil
  elseif not action and g.kind == "scribble" and #self.free > 0 then
    -- Scribbled out: the free strokes under it go, with the scribble.
    local kept, taken = pen.scrub(self.free, g.box)
    if taken > 0 then
      fade = union(fade, gone_box(self.free, kept))
      self.free = kept
      action = { kind = "scrub", count = taken }
    end
  end
  if not action and self.opts.keep and #self.free + #strokes <= K.MAX_FREE_STROKES
    and self.opts.keep(g, strokes) then
    if self.opts.sink then
      self.opts.sink(strokes, g)
    else
      for _, s in ipairs(strokes) do self.free[#self.free + 1] = s end
    end
    action = { kind = "keep" }
    fade = nil
  end
  logger.dbg("openui pen:", g.kind, action and action.kind or "nothing")
  -- Writing (and a dot of it) is the "recent" ink a following dot belongs to.
  if g.kind == "writing" or (action and (action.kind == "ink" or action.kind == "keep")) then
    local prev, r = self.ctx.recent, pen.recent(g)
    if r and prev and (g.kind == "tap" or g.kind == "hold") then
      -- A dot joins the word it belongs to, so the next dot may be further along.
      local a, b = prev.box, r.box
      local x0, y0 = math.min(a.x, b.x), math.min(a.y, b.y)
      r.box = { x = x0, y = y0, w = math.max(a.x + a.w, b.x + b.w) - x0, h = math.max(a.y + a.h, b.y + b.h) - y0 }
    end
    self.ctx.recent = r
  end
  self:hand(action, g, strokes)
  self:repaint(fade)
end

--- Rubs out the strokes the eraser touches at (x, y).
function Pen:eraseAt(x, y)
  local gone
  local kept, taken = pen.erase(self.group, x, y)
  if taken > 0 then
    gone = union(gone, box_of(self.group))
    self.group = kept
  end
  kept, taken = pen.erase(self.free, x, y)
  if taken > 0 then
    gone = union(gone, gone_box(self.free, kept))
    self.free = kept
    self.erased = (self.erased or 0) + taken
  end
  for id, f in pairs(self.fields) do
    local dx, dy = self:shift(id, f)
    if dx then
      local left, n = pen.erase(f.strokes, x - dx, y - dy)
      if n > 0 then
        local old = box_of(f.strokes)
        old.x0, old.y0, old.x1, old.y1 = old.x0 + dx, old.y0 + dy, old.x1 + dx, old.y1 + dy
        gone = union(gone, old)
        f.strokes = left
        if #left == 0 then
          self.fields[id] = nil
          self:hand({ kind = "clear", id = id }, { kind = "erase", x = x, y = y }, {})
        end
      end
    end
  end
  self:repaint(gone)
end

return K
