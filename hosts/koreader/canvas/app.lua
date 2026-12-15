--[[
OpenUI canvas (Tools > OpenUI canvas), phases P3-P5 of the infinite canvas
plan. Cards (doc pages, each drawn by hand at its place on an endless
canvas) are shown in a view under the header; one finger pans the canvas,
a held finger or pen tip selects and drags a card, the pen writes, and
Claude answers in cards beside the writing.

  - one finger pans (D3); a finger that lands while the pen is near is a
    resting palm and does nothing until it lifts (koreader.pen Pen:near);
  - while the finger moves, A2 frames of the view, at most one per
    PAN_FRAME_MS (one frame in flight); after the lift and PAN_SETTLE, one
    settle refresh: "full" (a flash, the default), "partial" (full quality
    without a flash) or "ui", by the setting OpenUI settings > Canvas
    settle refresh (koreader.canvas.viewer);
  - the page buttons pan 0.8 of the view down or up;
  - cards are drawn once into grey bitmaps (koreader.canvas.card, cache) and
    blitted while panning (koreader.canvas.render); cards not drawn yet show
    an outline and are drawn when nothing moves;
  - the canvas and the camera are saved (koreader.canvas.store) in
    openui-canvas/ and come back when the app opens. An empty canvas starts
    with the paper document's pages (copied, the paper stays as it is), or
    with 30 fixture pages in the emulator (OPENUI_CANVAS_SEED=fixtures), or,
    when neither exists (a device with no paper pages), with 30 cards of the
    component gallery's pages (hosts/koreader/gallery), so the canvas and
    its benchmark always have cards;
  - the cross in the header closes the app;
  - select and drag (P4, koreader.canvas.viewer): a finger held still 0.5 s
    on a card selects it, and moving it then drags the card (with the cards
    that answer it, D15); the pen tip held still 0.8 s on a card does the
    same (D4; OpenUI settings > Pen tip long press selects turns it off); a
    tap on empty canvas deselects; a finger tap on a card presses what is
    under it; moved cards are saved;
  - carry mode (user, 14 Dec): a picked-up card stays up when the hand
    lifts; dragging it moves it, dragging empty canvas pans and the card
    travels with the view; a double tap (finger or pen) puts it down (off
    any card it would cover) and the whole view gets one refresh in the
    settle mode ("full": a flash); while a card is carried the pen tip
    writes nothing;
  - tilted cards (P9) take no writing and no erasing of ink, but the eraser
    still takes Claude's marks it passes over (user, 14 Dec);
  - delete (D18): the carried card shows a hand-drawn cross at its top-right
    corner (a tilted card's turned corner); a tap on it asks "Delete this
    card?" in a hand-drawn banner across the top of the view, like Clear's
    (Delete / Keep). Deleting writing deletes its answers (D15), deleting an
    answer keeps the writing; an ask about a deleted card is cancelled and a
    late answer to it dropped. The eraser rubs out the user's own ink at
    once, as before, but asks first when a stroke would remove a whole card:
    over Claude's card where it took no ink, or the last ink of writing that
    has an answer (that ink comes back on Keep);
  - Clear (the header): a hand-drawn banner across the top of the view,
    "Clear the whole canvas?", with Clear and Keep; Clear moves the canvas's
    files to openui-canvas/archive/<UTC time>/ (nothing is deleted), tells
    the bridge (POST /kobo/new-document, as the paper's New document:
    koreader.remote new_document) and starts an empty canvas, with one
    flashing refresh; when the archive fails the canvas stays as it is;
  - Claude's requests (user, 14 Dec; koreader.canvas.tools request):
    Claude may ask to clear the canvas or to delete its own answer cards;
    the same banner asks (askClear, askDelete) and only the user's tap does
    it; the banner goes by itself (nothing changes) after the request's
    wait;
  - writing (P5): the pen writes on the card it lands on, as on a paper
    page (marks on components act, other ink stays: koreader.canvas.live);
    ink that starts on empty canvas but touches a card is that card's
    (regroup: a strike or a circle begun just outside a card acts on it);
    other writing on empty canvas becomes an ink card of its own, under
    any card its paper overlaps, or joins the ink card it is near
    (eink.canvas.inkcard takes: an unanswered one, with Answer when I:
    underline an answered one too);
  - answers (P5, koreader.canvas.answers): once the user underlines their
    new writing (or, with Answer when I: pause, once the pen has been away a
    moment), a card with new writing is asked about (auto-answer, the
    setting), with a PNG of the card; underlined again, writing that already
    has an answer card has that card rewritten in place (rethink); Claude's answer page becomes a card
    in the free region beside the writing, linked to it, drawn as it
    streams; an edit of a card is drawn in the card, under the writing; a
    card that grew pushes the cards below it down (D5). A press on Claude's
    answer card is the next turn, as on paper.

The view starts on a multiple of 16 px and is a multiple of 16 px high: the
Kobo's driver widens every refresh to 16 px (plan §5.3), so an A2 frame of
the view never touches the header or the status line.

Benchmark (koreader.canvas.bench): while the app is open it looks once per
BENCH_POLL s for openui-bench/request in KOReader's data dir;
tools/kobo/bench.sh writes it over SSH and reads openui-bench/result.txt.

    local app = require("koreader.canvas.app")
    UIManager:show(app.new{ repo = <folder with examples/library>, settings = s })
]]

local openui = require("openui")
local T = require("eink.tokens")
local C = require("eink.canvas.camera")
local S = require("eink.canvas.scene")
local bleed = require("eink.bleed")
local kpen = require("koreader.pen")
local doc = require("koreader.doc")
local chrome = require("koreader.chrome")
local sheet = require("koreader.sheet")
local asker = require("koreader.asker")
local card = require("koreader.canvas.card")
local cache = require("koreader.canvas.cache")
local render = require("koreader.canvas.render")
local input = require("koreader.canvas.input")
local store = require("koreader.canvas.store")
local viewer = require("koreader.canvas.viewer")
local live = require("koreader.canvas.live")
local answers = require("koreader.canvas.answers")
local tools = require("koreader.canvas.tools")
local G = require("eink.canvas.geom")
local IC = require("eink.canvas.inkcard")
local epen = require("eink.pen")
local SP = require("eink.canvas.spinner")
local remote = require("koreader.remote")
local paint = require("koreader.paint")
local RM = require("eink.canvas.remove")
local Tl = require("eink.canvas.tilt")
local hand = require("eink.hand")

local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local Device = require("device")
local Geom = require("ui/geometry")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local Screen = Device.screen

local floor, ceil, max = math.floor, math.ceil, math.max

local M = {}

M.TITLE = "OpenUI canvas"
-- The header is smaller than the paper app's (0.85), so the canvas keeps
-- more of the screen; the status line has the paper app's size (0.75).
M.CHROME = 0.65
M.STATUS = T.page.status
M.LIBRARY = "examples/library/openui-chat.json"
M.GRID = G.GRID  -- px: the driver's refresh alignment (plan §5.3)
M.BENCH_POLL = 1.0
M.BENCH_DIR = "openui-bench"
M.HIT_TOL = 8       -- px round a card that still hits it (finger, pen-down target, ink from the canvas: regroup)
M.INK_PAD = IC.T.PAD -- px of paper round an ink card's ink (plan §6.1)
M.ERASE_POINTS = 400 -- eraser points kept per stroke for the delete question (RM.touches)
M.CROSS_RING = 8     -- px from the delete mark's cross to the hand-drawn ring round it

-- The Clear banner (hosts/koreader/chrome.lua ask) and the carry hint.
M.CLEAR_TEXT = "Clear the whole canvas?"
M.CLEAR_NOTE = "It is archived, not deleted."
M.CLEAR_YES = "Clear"
M.CLEAR_NO = "Keep"
M.CARRY_HINT = "card picked up: double tap to put it down"

local now = sheet.now

local function log(...) logger.info("openui canvas:", ...) end
local function warn(...) logger.warn("openui canvas:", ...) end

local read = doc.read_file

local function geom(r) return Geom:new{ x = floor(r.x), y = floor(r.y), w = ceil(r.w), h = ceil(r.h) } end

local App = InputContainer:extend{ covers_fullscreen = true }

function App:init()
  local group = Device.input and Device.input.group
  if group and group.PgFwd and group.PgBack then
    self.key_events = { CanvasDown = { { group.PgFwd } }, CanvasUp = { { group.PgBack } } }
  end
  self.library = assert(openui.library(read(self.repo .. "/" .. M.LIBRARY) or ""))
  self.chrome = chrome.new{
    scale = M.CHROME, status_scale = M.STATUS,
    title = function() return M.TITLE end,
    status = function() return self:statusText() end,
    refresh = function(mode, rect) self:dirty(mode, rect) end,
    clear = true,
  }
  -- The pen writes on the card it lands on (live sheet), or on empty canvas
  -- (an ink card), in that card's coordinates (opts.origin).
  self.target = nil -- "chrome", "canvas", or a card id
  self.answer_of = {} -- answer page id -> the card it answers
  self.spins = {} -- ask key -> the spinner shown while that ask waits (spinStart)
  self.dots = {} -- card id -> the waiting dots shown while that card streams (dotsAt)
  self.pen = kpen.new{
    widget = self,
    items = function() local s = self:targetSheet(); return s and s.view.items or {} end,
    boxes = function() local s = self:targetSheet(); return s and s.view.boxes or {} end,
    node = function(id) local s = self:targetSheet(); return s and s.session:node(id) end,
    on_action = function(action, g, strokes) self:onPen(action, g, strokes) end,
    keep = function(g) return self:keepInk(g) end,
    line_height = function(role)
      local s = self:targetSheet()
      if s then return s:lineHeight(role) end
      local ok, h = pcall(paint.with_scale, card.SCALE, paint.line_height, role)
      return ok and h or nil
    end,
    origin = function() return self:penOrigin() end,
    before_down = function(x, y, mode) return self:penTarget(x, y, mode) end,
    before_decide = function(strokes) self:regroup(strokes) end,
    on_tip = function(phase, x, y, mode) self:onTip(phase, x, y, mode) end,
    paint_kept = false,
  }
  self.sink = function(strokes, g) self:inkOnCanvas(strokes, g) end
  self.pen:start()
  self.tr = input.new()
  self.live = live.new{ host = self }
  self.tools = tools.new{ host = self } -- Claude's canvas tools and marks (phase P6)
  self.tools:hookPen(self.pen)
  self.answers = answers.new{ host = self }
  self:layoutFrame()
  self:openCanvas()
  self.answers:start()
  self:pollBench()
end

function App:log(...) log(...) end
function App:warn(...) warn(...) end

--- The header, the status line and the view's place on the screen.
function App:layoutFrame()
  local W, H = Screen:getWidth(), Screen:getHeight()
  self.dimen = Geom:new{ x = 0, y = 0, w = W, h = H }
  self.chrome:layout(W, H)
  local g = M.GRID
  local top = ceil((self.chrome.header.h + T.space.xs) / g) * g
  local bottom = self.chrome.status.y - T.space.xs
  local h = max(g, floor((bottom - top) / g) * g)
  self.vrect = { x = 0, y = top, w = W, h = h }
end

--- Where the paper app draws a page: its sheet's left, top and width.
local function paper_origin(W, H)
  local c = chrome.new{ scale = T.page.chrome, status_scale = T.page.status }
  local f = c:layout(W, H)
  return { x = f.M, y = f.top, width = f.width }
end

--- measure(card) for Store:add: lays the card out once, for its size and paint margins.
local function measurer(lib)
  return function(c)
    local lay = card.layout(c, lib)
    c.bleed = lay.bleed
    return lay.w, lay.h
  end
end

--- Seeds an empty canvas only for development (OPENUI_CANVAS_SEED=fixtures, the
--- emulator's scenarios): otherwise an empty canvas stays empty. Paper pages come
--- onto the canvas only through OpenUI settings > Copy my paper pages.
function App:seed(st)
  if self.settings:canvasSeed() ~= "fixtures" then return end
  local fs = doc.fs()
  local specs, from = {}, nil
  do
    -- Only fixture pages the chat library reads (hotels.oui and trip.oui use the tests' own library).
    local lib = self.library
    local function readable(text)
      local ok, root = pcall(function()
        local s = openui.session{ library = lib }
        s:update(text, false)
        return s:root()
      end)
      return ok and root ~= nil
    end
    specs, from = store.fixture_pages(self.repo, fs, self.settings:canvasCards() or store.FIXTURE_CARDS, readable),
      "the fixture pages"
    -- The device has no tests/: the component gallery's pages instead.
    if #specs == 0 then
      specs, from = store.fixture_pages(self.repo, fs, store.FIXTURE_CARDS, readable, store.GALLERY), "the gallery pages"
    end
  end
  if #specs == 0 then return end
  local added = st:add(specs, measurer(self.library))
  log("an empty canvas: put", #added, "cards on it from", from)
end

--- Opens the saved canvas (or seeds an empty one) and draws the first frame.
function App:openCanvas()
  local opts = {
    dir = self.settings:canvasDir(),
    busy = function() return self.pen:near() end,
    log = function(message) warn(message) end,
  }
  local ok, st = pcall(store.open, opts)
  if not ok then
    warn("the canvas cannot be opened, it is kept in memory only:", st)
    opts.fs = doc.memory_fs()
    st = store.open(opts)
  end
  self.store = st
  if S.count(st.scene) == 0 then
    local sok, err = pcall(self.seed, self, st)
    if not sok then warn("seeding the canvas failed:", err) end
  end
  self:showCanvas()
end

--- Stops the viewer and frees what showCanvas made (the card cache, the
--- view's bitmaps); the store stays.
function App:closeView()
  if self.viewer then self.viewer:close() end
  if self.cache then self.cache:clear() end
  if self.view then
    if self.view.cross_bb then self.view.cross_bb:free() end
    self.view:free()
  end
end

--- The view of the store's canvas: the camera (saved, else the cards' top
--- left), the card cache, the view and its viewer, and the first frame (a
--- full refresh). Also after Clear, on the new empty canvas.
function App:showCanvas()
  local st = self.store
  local scene = st.scene
  local v = self.vrect
  local b = S.bounds(scene) or { x = 0, y = 0, w = 0, h = 0 }
  local saved = st.cam or {}
  self.cam = C.new{
    x = saved.x or (b.x - bleed.CARD_GAP), y = saved.y or (b.y - bleed.CARD_GAP), scale = 1,
    w = v.w, h = v.h, ox = v.x, oy = v.y,
  }
  local lib = self.library
  self.cache = cache.new{ render = function(c) return card.render(c, lib, scene, self.live:sheetOf(c.id)) end,
    tilt = card.tilt }
  self.view = render.new{ BB = Blitbuffer, type = Screen.bb:getType(), scene = scene, cache = self.cache }
  self.view.overlay = function(bb, cam, r) self:paintSpins(bb, cam, r) end
  self.view.cross_bb = self:crossBitmap()
  self.viewer = viewer.new{
    scene = scene, cam = self.cam, view = self.view, cache = self.cache,
    screen = { x = 0, y = 0, w = self.dimen.w, h = self.dimen.h },
    settle = self.settings:canvasSettle(),
    now = now,
    after = function(s, fn) UIManager:scheduleIn(s, fn) end,
    pen_near = function() return self.pen:near() end,
    hit = function(x, y) return self:cardAt(x, y) end,
    in_field = function(id, x, y) return self:inField(id, x, y) end,
    recent_ink_t = function() return self.last_ink_t end,
    linked = function(id) return S.linked(self.store.scene, id) end,
    pen_tip_hold = self.settings:penTipHold(),
    out = {
      refresh = function(mode, rect, kind) self:send(mode, rect, kind) end,
      settled = function(cam)
        self.store:changed(nil, cam)
        self:dirtyStatus()
      end,
      log = log,
      select = function() self:dirtyStatus() end,
      tap = function(id, x, y) self:fingerTapCard(id, x, y) end,
      cancel_ink = function() self.pen:takeStroke() end,
      lifted = function() self:dirtyStatus() end,
      delete = function(id) self:askDelete({ id }, "mark") end,
      dropped = function(ids, dx, dy)
        if dx ~= 0 or dy ~= 0 then self:cardsMoved(ids) end
        self:dirtyStatus()
      end,
      turned = function(id) self:cardsMoved({ id }) end,
    },
  }
  local t0 = now()
  local st0 = self.viewer:open()
  log(string.format("%d cards, camera %d,%d, settle %s; first frame %.0f ms (%d cards drawn, %d to draw later)",
    S.count(scene), self.cam.x, self.cam.y, self.viewer.settle, (now() - t0) * 1000, self.cache:stats().renders,
    #st0.missing))
  UIManager:setDirty(self, "full")
end

-- Refreshes ------------------------------------------------------------------------------------

function App:dirty(mode, rect)
  if self.closed then return end
  if not rect then
    UIManager:setDirty(self, mode)
    return
  end
  local g = geom(rect)
  UIManager:setDirty(self, function() return mode, g end)
end

function App:dirtyStatus()
  if not self.closed then self.chrome:dirtyStatus() end
end

local DIRECT = { a2 = "refreshA2", partial = "refreshPartial", flashui = "refreshFlashUI" }

--- Copies screen rect r of the view to the screen's buffer.
function App:present(r)
  local v = self.vrect
  local x0, y0 = max(r.x, v.x), max(r.y, v.y)
  local x1, y1 = math.min(r.x + r.w, v.x + v.w), math.min(r.y + r.h, v.y + v.h)
  if x1 <= x0 or y1 <= y0 then return end
  Screen.bb:blitFrom(self.view.bb, x0, y0, x0 - v.x, y0 - v.y, x1 - x0, y1 - y0)
end

--- A refresh from the viewer: A2 frames and the partial settle go straight
--- to the panel (UIManager would merge them or turn a partial into ui or
--- flashui, plan §5.3), with the view copied to the screen's buffer first;
--- the rest goes through UIManager, which repaints the widget.
function App:send(mode, rect, kind)
  if self.closed then return end
  local fn = DIRECT[mode]
  if fn and UIManager:getTopmostVisibleWidget() == self then
    self:present(rect)
    Screen[fn](Screen, rect.x, rect.y, rect.w, rect.h)
    return
  end
  self:dirty(mode, rect)
end

-- The pen ----------------------------------------------------------------------------------

--- Cards ids moved or turned (a drop, a turn, an agent's move_card, a
--- push-down): saved; their answer regions are found again.
function App:cardsMoved(ids)
  self.store:changed(nil, self.cam)
  self.live:moved(ids)
end

--- The live sheet of the card the pen writes on, or nil.
function App:targetSheet()
  local t = self.target
  if t == nil or t == "canvas" or t == "chrome" then return nil end
  return self.live:sheetOf(t)
end

--- Where the pen's (0, 0) is on the screen: the card it writes on, the
--- canvas's origin (empty canvas), or the screen's (the chrome).
function App:penOrigin()
  local t, cam = self.target, self.cam
  if not cam or t == nil or t == "chrome" then return 0, 0 end
  if t == "canvas" then
    local x, y = C.to_screen(cam, 0, 0)
    return x, y
  end
  local c = S.get(self.store.scene, t)
  if not c then return C.to_screen(cam, 0, 0) end
  return C.to_screen(cam, c.x, c.y)
end

--- The card under screen point x, y (a little tolerance), or nil.
function App:cardAt(x, y)
  if not self.cam or not G.contains(self.vrect, x, y) then return nil end
  local cx, cy = C.to_canvas(self.cam, x, y)
  local c = S.hit(self.store.scene, cx, cy, M.HIT_TOL / self.cam.scale)
  return c and c.id or nil
end

--- Whether screen point x, y is in a form field of card id (no pen-tip lift there).
function App:inField(id, x, y)
  local s = self.live:sheetOf(id)
  local c = S.get(self.store.scene, id)
  if not s or not c then return false end
  local lx, ly = G.to_local(c, C.to_canvas(self.cam, x, y))
  for _, item in ipairs(s.view.items or {}) do
    if item.tap == "write" and lx >= item.x and lx < item.x + item.w and ly >= item.y and ly < item.y + item.h then
      return true
    end
  end
  return false
end

--- A pen contact lands at screen x, y: the pen writes on the card there, on
--- empty canvas, or on the chrome. The group in progress is decided first
--- when it belongs elsewhere. Returns "held" (koreader.pen: the contact
--- draws nothing and erases nothing) while a banner question is up, and for
--- every pen mode while a card is carried (the scene does not show where
--- the carried cards are, so the tip, the eraser and the button touch
--- nothing; their taps still reach the gesture machine as what they are,
--- onTip: a double tap puts the card down).
function App:penTarget(x, y, mode)
  if self.closed then return end
  self.held_mode = mode
  if self.chrome.question then return "held" end
  local t
  if not G.contains(self.vrect, x, y) then
    t = "chrome"
  else
    t = self:cardAt(x, y) or "canvas"
  end
  if t ~= self.target then
    self.pen:decide()
    self:setTarget(t)
  end
  -- The ink before this contact, so an eraser stroke that empties writing
  -- with an answer can be taken back (cardChanged).
  -- (Sheet:stash puts new lists into the record each time, so these stay as they are.)
  local s = self:targetSheet()
  if s and s.record then
    s:stash()
    self.ink_before = { id = t, ink = s.record.ink, fields = s.record.fields }
  else
    self.ink_before = nil
  end
  if self.viewer and self.viewer:carrying() then return "held" end
  -- A tilted card takes no writing or erasing (plan §19, P9: set it upright to write).
  local c = t ~= "canvas" and t ~= "chrome" and S.get(self.store.scene, t)
  if c and Tl.locked(c) then return "held" end
end

--- The pen writes on t ("chrome", "canvas" or a card id): that card's sheet
--- takes the pen, and only empty canvas sends kept ink to the sink.
function App:setTarget(t)
  self.target = t
  self.live:activate((t ~= "canvas" and t ~= "chrome") and t or nil)
  self.pen.opts.sink = t == "canvas" and self.sink or nil
end

--- A group about to be decided on empty canvas (koreader.pen before_decide,
--- strokes in canvas units) whose ink touches a card, within HIT_TOL as a
--- pen-down, is that card's ink: the pen decides it there, on the card it
--- overlaps most (eink.canvas.inkcard onto), so a strike, scribble, circle
--- or underline that starts just outside a card acts on it. A tilted card
--- takes no writing (plan §19), so it takes none of this either.
function App:regroup(strokes)
  if self.closed or self.target ~= "canvas" then return end
  local box = IC.bounds(strokes)
  if not box then return end
  local tol = M.HIT_TOL / self.cam.scale
  local cands = {}
  for _, c in ipairs(S.query(self.store.scene, G.inflate(box, tol, tol, tol, tol))) do
    if not Tl.locked(c) then cands[#cands + 1] = { id = c.id, box = { x = c.x, y = c.y, w = c.w, h = c.h } } end
  end
  local id = IC.onto(cands, box, tol)
  if id then
    log("ink from the canvas touches card", id, ": decided there")
    self:setTarget(id)
  end
end

--- Every pen frame goes to the gesture machine too (pen-tip hold, palm
--- latch, deselect by a pen tap on empty canvas).
function App:onTip(phase, x, y, mode)
  if self.closed or not self.viewer then return end
  if self.chrome.question then
    -- The Clear banner takes the pen's taps (where the tip landed).
    if phase == "down" then
      self.q_down = { x = x, y = y }
    elseif phase == "up" and self.q_down then
      local p = self.q_down
      self.q_down = nil
      self:onQuestionTap(p)
    end
    return
  end
  if mode == "erase" then self:eraserFrame(phase, x, y) end
  if mode == "held" and self.held_mode == "erase" then self:eraseMarksTilted(x, y) end
  -- A held contact (penTarget) is still what it is for the gesture machine.
  local kind = mode == "held" and self.held_mode or mode
  local src = kind == "erase" and "eraser" or (kind == "select" and "button" or "tip")
  local t = now()
  if src == "tip" and phase == "up" and mode == "ink" then self.last_ink_t = t end
  if phase ~= "down" and phase ~= "move" and phase ~= "up" then return end
  self.viewer:input({ src = src, phase = phase, x = x, y = y, t = t })
end

--- The eraser on a tilted card: held (penTarget: no ink is rubbed out
--- there), but Claude's marks under screen point x, y still go (D18; user,
--- 14 Dec), found in the card's own upright frame.
function App:eraseMarksTilted(x, y)
  local t = self.target
  local c = t ~= nil and t ~= "canvas" and t ~= "chrome" and S.get(self.store.scene, t)
  if not c or not Tl.locked(c) or not self.tools or (self.viewer and self.viewer:carrying()) then return end
  self.tools:eraseAt(t, G.to_local(c, C.to_canvas(self.cam, x, y)))
end

--- The eraser's path over a card (screen points), and at its lift whether
--- the stroke means the card itself: over Claude's card (its text or
--- components) where it took no ink (RM.erase) the card is asked about.
--- The ink it took is gone at once, as before (koreader.pen eraseAt).
function App:eraserFrame(phase, x, y)
  if phase == "down" then
    local t = self.target
    self.erasing = (t ~= nil and t ~= "canvas" and t ~= "chrome") and { id = t, pts = { { x = x, y = y } } } or nil
    return
  end
  local e = self.erasing
  if not e then return end
  if phase == "move" then
    if #e.pts < M.ERASE_POINTS then e.pts[#e.pts + 1] = { x = x, y = y } end
    return
  end
  if phase ~= "up" then return end
  self.erasing = nil
  local c = S.get(self.store.scene, e.id)
  local s = self.live:sheetOf(e.id)
  if not c or not s then return end
  -- What it took: free ink (the pen counts it until its lift) and field handwriting.
  local function strokes(fields)
    local n = 0
    for _, f in pairs(fields or {}) do n = n + #(f.strokes or {}) end
    return n
  end
  local took = self.pen.erased or 0
  local b = self.ink_before
  if b and b.id == e.id then took = took + max(0, strokes(b.fields) - strokes(s.pen:fieldInk())) end
  local pts = {}
  for i, p in ipairs(e.pts) do
    local lx, ly = G.to_local(c, C.to_canvas(self.cam, p.x, p.y))
    pts[i] = { x = lx, y = ly }
  end
  -- A stroke that took Claude's marks (koreader.canvas.tools) meant them, not the card.
  if self.tools and self.tools:tookMarks() then return end
  local touched = RM.touches(pts, s.view.items or {}, M.HIT_TOL / self.cam.scale)
  if RM.erase{ content = c.page.text ~= "", erased = took, touched = touched } == "ask" then
    self:askDelete({ e.id }, "eraser")
  end
end

--- What the pen means (koreader.pen on_action, on the group `strokes`), for the target it wrote on.
function App:onPen(action, g, strokes)
  if self.closed then return end
  local t = self.target
  if t == "chrome" then
    if g and (g.kind == "tap" or g.kind == "hold") and g.x then
      local ox, oy = self:penOrigin()
      self:onChromeHit(self.chrome:hit({ x = g.x + ox, y = g.y + oy }))
    end
    return
  end
  if t == "canvas" or t == nil then return end
  local s = self.live:sheetOf(t)
  if s then s:onPen(action, g, strokes) end
end

--- Whether ink that means nothing stays: on a card always (as on paper);
--- on empty canvas only writing, or a dot of the writing just before it (a
--- lone tap there, to deselect, leaves nothing); never on the chrome.
function App:keepInk(g)
  local t = self.target
  if t == nil or t == "chrome" then return false end
  if t ~= "canvas" then return true end
  if not g or g.kind == "tap" or g.kind == "hold" then
    return g ~= nil and epen.is_dot(g, self.pen.ctx.recent) == true
  end
  return true
end

--- Writing on empty canvas (the pen's sink, strokes in canvas units): it
--- joins the ink card it is near (eink.canvas.inkcard takes: an unanswered
--- one, or with "Answer when I: underline" an answered one too, so writing
--- on under an answer and underlining it again rethinks that answer), else
--- it starts an ink card. A tilted ink card takes none (its ink is in turned
--- card coordinates, and it takes no writing: plan §19, set it upright to
--- write). Ink that touches a card never comes here (regroup); a new ink
--- card that still overlaps cards (the paper round its ink, its smallest
--- size) goes under the lowest of them (lower), so it covers none of them
--- and they keep their taps.
function App:inkOnCanvas(strokes, g)
  local scene = self.store.scene
  local box = IC.bounds(strokes)
  if not box then return end
  local cands = {}
  local far = IC.T.REACH * 4
  local answered = self.settings:answerWhen() == "underline"
  for _, c in ipairs(S.query(scene, G.inflate(box, far, far, far, far))) do
    local p = c.page
    if p and IC.takes(p, { tilted = G.tilted(c), linked = #S.linked(scene, c.id), answered = answered }) then
      local ink = p.ink or {}
      local s = self.live:sheetOf(c.id)
      if s then ink = s.pen:freeInk() end
      local b = IC.bounds(ink, c.x, c.y)
      if b then cands[#cands + 1] = { id = c.id, box = b, reach = IC.reach(ink) } end
    end
  end
  local id = IC.pick(cands, box)
  local c
  if id then
    c = S.get(scene, id)
    local e = self.live:get(id)
    e.sheet:stash()
    for _, st in ipairs(strokes) do
      for _, p in ipairs(st) do p.x, p.y = p.x - c.x, p.y - c.y end
      c.page.ink[#c.page.ink + 1] = st
    end
    e.sheet:mapInk()
  else
    local pad = M.INK_PAD
    local x, y = floor(box.x) - pad, floor(box.y) - pad
    for _, st in ipairs(strokes) do
      for _, p in ipairs(st) do p.x, p.y = p.x - x, p.y - y end
    end
    local why
    c, why = self.store:addCard{ id = self.store:inkId(), kind = "blank", x = x, y = y, w = S.FIT_MIN, h = card.MIN_H,
      ink = strokes, size = { min_w = S.FIT_MIN, max_w = S.FIT_MAX } }
    if not c then
      warn("the writing cannot become an ink card:", why)
      return
    end
    self:lower(c, box)
    log("new ink card", c.id, "at", c.x, c.y)
    self.live:get(c.id)
  end
  self:cardChanged(c.id, "keep")
  -- A dot is no new writing (as on a card, koreader.sheet): the newest writing stays the word it dots.
  if not g or (g.kind ~= "tap" and g.kind ~= "hold") then self:wrote(c.id, { strokes = strokes }) end
end

--- New ink card c (ink box `box`, canvas units) goes under the lowest card
--- its paper will overlap once fitted to its ink (fitInk: INK_PAD round it,
--- at least FIT_MIN by card.MIN_H).
function App:lower(c, box)
  local scene, pad = self.store.scene, M.INK_PAD
  local r = { x = c.x, y = c.y, w = max(S.FIT_MIN, ceil(box.w) + 2 * pad), h = max(card.MIN_H, ceil(box.h) + 2 * pad) }
  local z
  for _, o in ipairs(S.query(scene, r)) do
    if o.id ~= c.id then
      local oz = S.z(scene, o.id)
      if not z or oz < z then z = oz end
    end
  end
  if not z then return end
  S.remove(scene, c.id)
  S.add(scene, c, z)
  log("new ink card", c.id, "goes under card", scene.cards[z + 1].id)
end

--- An ink card's ink starts INK_PAD inside it, and the card is as wide as
--- its ink (ink written left of or above it moves the card, not the ink).
function App:fitInk(id)
  local scene = self.store.scene
  local c = S.get(scene, id)
  local p = c and c.page
  if not p or p.kind ~= "blank" or p.text ~= "" or next(p.fields or {}) then return end
  local s = self.live:sheetOf(id)
  if s then s:stash() end
  if #p.ink == 0 then return end
  local dx, dy, w = IC.normalize(p.ink, M.INK_PAD)
  if dx ~= 0 or dy ~= 0 then S.move(scene, id, c.x - dx, c.y - dy) end
  local L = S.LIMITS.card_w
  c.size.min_w = math.max(L.min, math.min(L.max, w))
  c.size.max_w = math.max(c.size.max_w or S.FIT_MAX, c.size.min_w)
  if s then s:mapInk() end
end

--- Card id changed (its sheet's "changed" event, or new ink): saved, drawn
--- again, reported to the bridge; an ink card whose ink is all gone leaves.
function App:cardChanged(id, kind)
  local scene = self.store.scene
  local c = S.get(scene, id)
  if not c then return end
  if self.hint then
    self.hint = nil
    self:dirtyStatus()
  end
  self:fitInk(id)
  local p = c.page
  if p.kind == "blank" and p.text == "" and #p.ink == 0 and not next(p.fields or {}) then
    if RM.emptied(#S.linked(scene, id)) == "ask" then
      -- The last ink of writing that has an answer: it comes back, and the
      -- user is asked (the answer would go too).
      self:restoreInk(id)
      self:askDelete({ id }, "eraser")
      return
    end
    log("ink card", id, "is empty: removed")
    self:deleteCards({ id }, "empty", "ui")
    return
  end
  self.store:changed(p)
  self.live:sync(id)
  if self.remote and kind then self.remote:reportSoon(kind, p) end
end

--- Puts back card id's ink as it was when the pen landed (penTarget).
function App:restoreInk(id)
  local b, s = self.ink_before, self.live:sheetOf(id)
  local c = S.get(self.store.scene, id)
  if not (b and b.id == id and s and c) then
    warn("ink of card", id, "cannot be put back: none kept")
    return
  end
  s.record.ink, s.record.fields = b.ink, b.fields
  s:mapInk()
  self.store:changed(c.page)
  self.live:sync(id)
  log("ink of card", id, "put back:", #b.ink, "strokes")
end

-- Deleting cards (D18) ---------------------------------------------------------------------

--- The delete mark's bitmap (koreader.canvas.render cross_bb): a hand-drawn
--- cross in a rough ring, on white, RM.T.HIT px square.
function App:crossBitmap()
  local n, sz = RM.T.HIT, RM.T.CROSS
  local bb = Blitbuffer.new(n, n, Screen.bb:getType())
  bb:fill(Blitbuffer.COLOR_WHITE)
  local ok, err = pcall(paint.with_scale, 1, function()
    local st, r = T.style("mark"), sz / 2 + M.CROSS_RING
    paint.strokes(bb, 0, 0, hand.ellipse(n / 2, n / 2, r, r, st, 61), T.pen.medium)
    local o = (n - sz) / 2
    paint.strokes(bb, 0, 0, hand.cross(o, o, sz, st, 62), T.pen.bold)
  end)
  if not ok then warn("the delete mark could not be drawn:", err) end
  return bb
end

--- Asks whether to delete cards ids (the delete mark and the eraser: one;
--- Claude's remove_cards: its answers) and the cards that answer them
--- (RM.plan), in the banner (askBanner, as Clear; user, 14 Dec): Delete /
--- Keep. `why`: "mark" (the cross), "eraser" or "claude". The pen keeps
--- running: its taps reach the banner like the finger's (onTip, onGesture).
--- o (optional): o.wait s before the banner goes by itself; o.done(choice,
--- gone) once it is answered: "removed" (gone: the ids deleted), "kept" or
--- "timeout". False when nothing was asked (another question is up, or no
--- card is there).
function App:askDelete(ids, why, o)
  o = o or {}
  if self.closed or self.chrome.question then return false end
  local all, asked = RM.plan(self.store.scene, ids)
  if #all == 0 then return false end
  log("delete asked:", table.concat(all, ",", 1, asked), "by", why,
    #all > asked and ("with " .. table.concat(all, ",", asked + 1)) or "")
  return self:askBanner({ text = RM.question(#all - asked, asked), yes = RM.DELETE, no = RM.KEEP, wait = o.wait },
    function(yes)
      if yes then
        local gone = self:deleteCards(RM.plan(self.store.scene, ids), why)
        if o.done then o.done("removed", gone or {}) end
      else
        log(yes == nil and "delete not answered:" or "delete kept:", table.concat(ids, ","))
        if o.done then o.done(yes == nil and "timeout" or "kept") end
      end
    end)
end

--- Cards ids (set: the same as keys) are leaving the canvas: carry mode and
--- the selection end, an ask about one is cancelled and its spinner goes
--- (koreader.canvas.answers forget), their live sheets close and nothing
--- points at them any more. Returns the canvas area they and the delete
--- mark covered (koreader.canvas.viewer release), or nil.
function App:letGo(ids, set)
  local area
  for _, r in ipairs(self.viewer:release(ids)) do area = G.union(area, r) end
  self.answers:forget(ids)
  for _, id in ipairs(ids) do self.live:close(id) end
  if self.tools then self.tools:forget(set) end
  for k, v in pairs(self.answer_of) do
    if set[k] or set[v] then self.answer_of[k] = nil end
  end
  if self.target ~= nil and set[self.target] then self.target = nil end
  if self.asked ~= nil and set[self.asked] then self.asked = nil end
  if self.ink_before and set[self.ink_before.id] then self.ink_before = nil end
  if self.erasing and set[self.erasing.id] then self.erasing = nil end
  return area
end

--- Deletes cards ids: carry mode and the selection end, a pending ask about
--- one is cancelled (koreader.canvas.answers forget), they leave the canvas
--- and the store (saved), and the view gets one refresh in the settle mode
--- (eink.canvas.refresh "flash"; `kind` "ui": only their area, for an ink
--- card the eraser emptied, as before). Nothing below moves up. Returns
--- the ids deleted.
function App:deleteCards(ids, why, kind)
  local scene = self.store.scene
  local gone, set = {}, {}
  for _, id in ipairs(ids or {}) do
    if S.get(scene, id) and not set[id] then
      gone[#gone + 1], set[id] = id, true
    end
  end
  if #gone == 0 then return gone end
  local area = self:letGo(gone, set)
  for _, id in ipairs(gone) do
    local c = S.get(scene, id)
    if c then area = G.union(area, G.copy(c.pb)) end
    self.cache:drop(id)
    self.store:remove(id)
  end
  log("deleted", table.concat(gone, ","), "by", tostring(why))
  if area then self:redraw(area, kind or "flash") end
  self:dirtyStatus()
  return gone
end

-- Clear ----------------------------------------------------------------------------------------

--- A question in a hand-drawn banner across the top of the view
--- (koreader.chrome ask): Clear's and the delete's. answer(yes) runs when
--- the user taps o.yes or o.no (onQuestionTap); with o.wait (s, Claude's
--- requests), answer(nil) when that time passed first, and the banner goes.
--- False when one is up already.
function App:askBanner(o, answer)
  if self.closed or self.chrome.question then return false end
  local v, m = self.vrect, self.chrome.M
  self.chrome:ask{ text = o.text, note = o.note, yes = o.yes, no = o.no,
    banner = { x = v.x + m, y = v.y + T.space.s, w = v.w - 2 * m } }
  self.answer = answer
  if o.wait then
    UIManager:scheduleIn(o.wait, function()
      if self.closed or self.answer ~= answer then return end -- answered (or a newer question)
      self.chrome:closeQuestion()
      self.answer = nil
      answer(nil)
    end)
  end
  return true
end

--- Asks whether to clear the canvas (the header's Clear, or Claude's
--- request: o.by "claude"). o (optional): o.wait s before the banner goes
--- by itself; o.done(choice, why): "cleared", "kept", "timeout", or
--- "failed" with why (the archive failed; the canvas stays). False when
--- another question is up.
function App:askClear(o)
  o = o or {}
  local done = o.done or function() end
  local asked = self:askBanner({ text = M.CLEAR_TEXT, note = M.CLEAR_NOTE, yes = M.CLEAR_YES, no = M.CLEAR_NO,
    wait = o.wait }, function(yes)
    if yes then
      local ok, why = self:clearCanvas()
      done(ok and "cleared" or "failed", why)
    else
      log(yes == nil and "clear not answered" or "clear kept")
      done(yes == nil and "timeout" or "kept")
    end
  end)
  if asked then log("clear asked", o.by and ("by " .. o.by) or "") end
  return asked
end

--- A tap (finger or pen) on the chrome: `hit` is the part it landed on
--- (koreader.chrome hit): the cross closes, Clear asks to clear.
function App:onChromeHit(hit)
  if hit == "close" then self:close() elseif hit == "clear" then self:askClear() end
end

--- A tap (finger or pen) while the banner is up: its yes or no; elsewhere nothing.
function App:onQuestionTap(p)
  local hit = self.chrome:hit(p)
  if hit ~= "yes" and hit ~= "no" then return end
  self.chrome:closeQuestion()
  local answer = self.answer
  self.answer = nil
  if answer then answer(hit == "yes") end
end

--- Clear: the canvas is saved and its files move to <canvas dir>/archive/<UTC
--- time>/ (koreader.canvas.store archive; nothing is deleted) and the bridge
--- is told (koreader.remote new_document, the paper's New document flow: a
--- report due and an ask under way are dropped, POST /kobo/new-document).
--- Only then do the old cards let go (asks cancelled, spinners gone, live
--- sheets closed) and an empty canvas shows (camera reset, caches emptied)
--- with one flashing refresh. When the archive fails, the canvas stays as it
--- is. Returns true, or nil and why.
function App:clearCanvas()
  local scene = self.store.scene
  local n = S.count(scene)
  -- The live sheets' ink into their pages first, so the archive has it.
  for _, e in pairs(self.live.entries) do pcall(e.sheet.stash, e.sheet) end
  local info, why = remote.new_document(self.remote, {
    pages = n,
    archive = function() return self.store:archive(self.cam) end,
    doc = function() return self.store.store.doc end,
  })
  if not info then
    warn("the canvas could not be archived, it stays:", why)
    self.hint = "Clear failed: " .. tostring(why):sub(1, 60)
    self:dirtyStatus()
    return nil, tostring(why)
  end
  log("canvas cleared,", n, "cards", info.dir and ("archived as " .. info.dir) or "(nothing to archive)")
  local ids, set = {}, {}
  for _, c in ipairs(scene.cards) do ids[#ids + 1], set[c.id] = c.id, true end
  self:letGo(ids, set)
  self:spinStop()
  self.pen.opts.sink = nil
  self.answers:cleared()
  if self.tools then self.tools:cleared() end
  self:closeView()
  self:showCanvas()
  self:dirtyStatus()
  return true
end

--- New writing was kept on card id (`w.strokes`: its group, card-local, for
--- the underline): it is asked about once underlined, or once the pen left
--- (koreader.asker).
function App:wrote(id, w)
  local e = self.live:get(id)
  if e then
    e.region = nil
    if e.asker then e.asker:wrote(w) end
  end
end

--- A finger tap on card id at screen x, y: what is under it reacts, as on paper.
function App:fingerTapCard(id, x, y)
  local c = S.get(self.store.scene, id)
  local e = c and self.live:get(id)
  if not e then return end
  local lx, ly = G.to_local(c, C.to_canvas(self.cam, x, y))
  e.sheet:tap({ x = lx, y = ly })
end

-- Answers and the bridge --------------------------------------------------------------------

--- Canvas rect cr changed: composed and refreshed (koreader.canvas.viewer redraw).
function App:redraw(cr, kind)
  if self.viewer and not self.closed then self.viewer:redraw(cr, kind) end
end

--- Card id as base64 PNG (its bitmap: what the user sees of it), or nil and why.
function App:cardPNG(id)
  local c = id and S.get(self.store.scene, id)
  if not c then return nil, "no such card" end
  local s = self.live:sheetOf(id)
  if s then s:stash() end
  local bmp = self.cache:get(c)
  if not bmp then
    local why
    bmp, why = self.cache:render(c)
    if not bmp then return nil, why end
  end
  local w, h = bmp:getWidth(), bmp:getHeight()
  return kpen.pagePNG(w, h, function(bb) bb:blitFrom(bmp, 0, 0, 0, 0, w, h) end)
end

--- Card id was asked about (koreader.asker, through koreader.canvas.live);
--- `replace`: the answer card the answer replaces in place (rethink), or nil.
function App:noteAsk(id, ev, replace)
  self.asked = id
  self.hint, self.event = nil, ev and ("sent: " .. tostring(ev.humanFriendlyMessage)) or nil
  self.answers:asked(id, replace)
end

--- Claude writes page `answer` as its answer to card `id`.
function App:answerOf(answer, id)
  self.answers:started(answer)
  if answer ~= id then self.answer_of[answer] = id end
  local c = S.get(self.store.scene, answer)
  if c and not c.page.answer then
    c.page.answer = true
    self.store:changed(c.page)
  end
end

--- Before a press on card id goes out (sheet press): not twice within
--- RESEND s. A press while Claude still answers is taken: it waits and goes
--- out once Claude is free (koreader.asker ask, koreader.remote ask).
function App:mayPress(id)
  local c = S.get(self.store.scene, id)
  if not c then return false end
  if asker.sent_recently(c.page.sent_at) then
    log("press ignored, answer already sent")
    return false
  end
  return true
end

--- An OpenUI action on card id (a press, a follow-up): on Claude's answer
--- card it is the next turn of that conversation (an ask), on an agent's
--- card it goes to the agent (POST /kobo/action).
function App:hostEvent(id, ev)
  local c = S.get(self.store.scene, id)
  if not c then return end
  local p = c.page
  if p.answer then
    local e = self.live:get(id)
    if e and e.asker then e.asker:ask(ev) end
    return
  end
  p.sent_at = now()
  self.event = "sent: " .. tostring(ev.humanFriendlyMessage)
  log("event", ev.type, ev.humanFriendlyMessage)
  if self.remote then
    local s = self.live:sheetOf(id)
    self.remote:sendAction(ev, s and s:fieldInkList() or {}, p.cont or p.id)
  end
  self:dirtyStatus()
end

-- The spinner and the waiting dots -----------------------------------------------------------

-- Both are small animations in the view (eink.canvas.spinner), kept apart
-- (self.spins: one per pending ask; self.dots: one per streaming card) but
-- drawn, stepped and removed by the same code: an entry is { key, card,
-- kind = "spinner" or "dots", sp (the spinner's or the dots' state), bb (its
-- bitmap) }. Each is part of the view (paintSpins, the view's overlay), so
-- it moves with the canvas; its first frame gets a "ui" refresh, each next
-- one an A2 refresh ("spin", through the refresh planner: never two A2
-- frames in flight) of only what changes; none while the view moves or the
-- pen writes; none after the app closed.

local function list_of(self, e) return e.kind == "dots" and self.dots or self.spins end

-- The canvas rect of entry e that changes per step, and its whole box.
local function step_rect(e) return e.kind == "dots" and SP.dots_rect(e.sp) or SP.symbol_rect(e.sp) end
local function box_rect(e) return e.kind == "dots" and SP.dots_rect(e.sp) or SP.rect(e.sp) end

--- An ask about card `card` went out: a spinner (eink.canvas.spinner) at
--- canvas point x, y, where its answer will appear, until the answer's
--- first text (koreader.canvas.answers stops it). One per pending ask: an
--- older one goes. Its first frame shows the word and the symbol, each next
--- one changes the symbol only (the word does not change).
function App:spinStart(key, card, x, y)
  if self.closed or not self.view or not self.view.bb then return end
  self:spinStop()
  local sp = SP.new{ key = key, x = x, y = y, env = paint.env(0, 0, 0), cam = self.cam }
  local e = { key = key, card = card, kind = "spinner", sp = sp, bb = Blitbuffer.new(sp.w, sp.h, self.view.bb:getType()) }
  self.spins[key] = e
  self:spinPaint(e, true)
  SP.start(sp, now())
  self:redraw(SP.rect(sp), "ui")
  self.live:updateReading()
  log(string.format("spinner %s (%s) at %d,%d %dx%d", key, sp.word, sp.x, sp.y, sp.w, sp.h))
  self:spinLater(e, sp.sent + SP.FRAME_S)
end

--- Whether a spinner shows for an ask about card id (its reading sign then waits).
function App:spinning(id)
  for _, e in pairs(self.spins) do
    if e.card == id then return true end
  end
  return false
end

--- Removes entry e: its bitmap goes and its place gets a "ui" refresh, so
--- no A2 greys stay.
function App:spinDrop(e)
  local list = list_of(self, e)
  if list[e.key] ~= e then return end
  list[e.key] = nil
  e.bb:free()
  if not self.closed then
    self:redraw(box_rect(e), "ui")
    log(e.kind, e.key, "removed after", e.sp.tick, "frames")
  end
end

--- Removes the spinner of ask `key` (nil: every spinner).
function App:spinStop(key)
  local any = false
  for k, e in pairs(self.spins) do
    if key == nil or k == key then
      self:spinDrop(e)
      any = true
    end
  end
  if any and not self.closed and self.live then self.live:updateReading() end
end

--- The waiting dots of streaming card id (eink.canvas.spinner dots) at
--- canvas box `box`, the place its next text goes, sized to body text of
--- line height lh (koreader.canvas.live dots decides when and where).
--- Dots that move keep their frame and beat (one timer goes on); their old
--- place gets a "ui" refresh.
function App:dotsAt(id, box, lh)
  if self.closed or not self.view or not self.view.bb or type(box) ~= "table" then return end
  local old = self.dots[id]
  if old and SP.dots_same(old.sp, box.x, box.y, lh) then return end
  local d = SP.dots{ key = id, x = box.x, y = box.y, lh = lh, cam = self.cam, from = old and old.sp }
  if old then self:spinDrop(old) end
  local e = { key = id, card = id, kind = "dots", sp = d, bb = Blitbuffer.new(d.w, d.h, self.view.bb:getType()) }
  self.dots[id] = e
  if not d.sent then SP.start(d, now()) end
  self:spinPaint(e)
  self:redraw(SP.dots_rect(d), "ui")
  log(string.format("dots of card %s at %d,%d %dx%d%s", id, d.x, d.y, d.w, d.h, old and " (moved)" or ""))
  self:spinLater(e, d.sent + SP.FRAME_S)
end

--- Removes the waiting dots of card id (nil: of every card).
function App:dotsStop(id)
  for k, e in pairs(self.dots) do
    if id == nil or k == id then self:spinDrop(e) end
  end
end

--- Draws entry e's bitmap: a spinner's word and symbol (`whole`) or its
--- symbol only; the dots at their tick.
function App:spinPaint(e, whole)
  local bb, sp = e.bb, e.sp
  local ok, err = pcall(paint.with_scale, 1, function()
    if e.kind == "dots" then
      bb:fill(Blitbuffer.COLOR_WHITE)
      paint.draw(bb, 0, 0, { SP.dots_item(sp) })
      return
    end
    if whole then
      bb:fill(Blitbuffer.COLOR_WHITE)
      paint.draw(bb, 0, 0, { SP.word_item(sp, paint.env(0, 0, 0)) })
    else
      local b = SP.SYMBOL
      bb:paintRect(b.x, b.y, b.w, b.h, Blitbuffer.COLOR_WHITE)
    end
    paint.draw(bb, 0, 0, { SP.symbol_item(sp) })
  end)
  if not ok then warn("the", e.kind, "could not be drawn:", err) end
end

--- The view's overlay (koreader.canvas.render): the spinners and the dots
--- in view rect r; not the dots of a card being dragged (they come back
--- where it lands, at their next step).
function App:paintSpins(bb, cam, r)
  for _, e in pairs(self.spins) do render.blit_at(bb, e.bb, cam, e.sp.x, e.sp.y, r) end
  local lifted = {}
  for _, id in ipairs(self.view and self.view.lifted and self.view.lifted.ids or {}) do lifted[id] = true end
  for id, e in pairs(self.dots) do
    if not lifted[id] then render.blit_at(bb, e.bb, cam, e.sp.x, e.sp.y, r) end
  end
end

function App:spinLater(e, at)
  UIManager:scheduleIn(max(0, at - now()), function() self:spinTick(e) end)
end

--- One look at entry e. A spinner is gone once no ask is pending (an error,
--- a cancel, a timeout: koreader.canvas.answers pending); dots follow
--- their card (koreader.canvas.live dots: gone when its stream ended or was
--- cut, moved when the card moved). Then the next frame when it is due,
--- never while the view moves or the pen writes (eink.canvas.spinner step).
function App:spinTick(e)
  if self.closed or list_of(self, e)[e.key] ~= e then return end
  if e.kind == "dots" then
    self.live:dots(e.key)
    if self.dots[e.key] ~= e then return end -- gone, or moved (the new dots tick on)
  elseif not self.answers:pending() then
    log("spinner", e.key, "stops: no ask is pending")
    return self:spinStop(e.key)
  end
  local sp = e.sp
  local go, at = SP.step(sp, now(), self.viewer:moving() or self.pen.down ~= nil)
  if go == "stop" then
    warn(e.kind, e.key, "gave up after", SP.MAX_S, "s")
    if e.kind == "dots" then return self:dotsStop(e.key) end
    return self:spinStop(e.key)
  end
  if go == true then
    local cr = step_rect(e)
    if C.refresh_rect(self.cam, cr, M.GRID) then
      self:spinPaint(e, false)
      -- Through the refresh planner: never two A2 frames in flight (a pan right after waits).
      self:redraw(cr, "spin")
    end
  end
  if at then self:spinLater(e, at) end
end

-- Input --------------------------------------------------------------------------------------


local ENDS = { tap = true, double_tap = true, pan_release = true, hold_release = true, swipe = true, multiswipe = true }

--- Every gesture comes here (this replaces InputContainer's dispatch by
--- range): a contact that lands in the view is the canvas's until it lifts,
--- even when it moves over the header; one that lands outside is the chrome's.
function App:onGesture(ges)
  if self.closed or not ges or not ges.pos then return true end
  local name = ges.ges
  if name == "touch" then self.contact = G.contains(self.vrect, ges.pos.x, ges.pos.y) and "canvas" or "chrome" end
  local contact = self.contact or (G.contains(self.vrect, ges.pos.x, ges.pos.y) and "canvas" or "chrome")
  if ENDS[name] then self.contact = nil end
  if self.chrome.question then
    -- The Clear banner takes every tap while it is up.
    if (name == "tap" or name == "double_tap") and not self.pen:near() then self:onQuestionTap(ges.pos) end
    return true
  end
  if contact == "chrome" then
    if (name == "tap" or name == "double_tap") and not self.pen:near() then
      self:onChromeHit(self.chrome:hit(ges.pos))
    end
    return true
  end
  -- The gesture's own time (KOReader's monotonic event time), so a move that
  -- waited behind a long render still comes before a hold it preceded.
  local t = now()
  local ok, gt = pcall(function() return ges.time and require("ui/time").to_s(ges.time) end)
  if ok and type(gt) == "number" and gt <= t and gt > t - 5 then t = gt end
  for _, ev in ipairs(self.tr:events(ges, t)) do self.viewer:input(ev) end
  return true
end

--- The page buttons pan 0.8 of the view (plan §4.3).
function App:onCanvasDown()
  if self.viewer then self.viewer:panBy(0, -floor(self.vrect.h * C.PAGE_STEP)) end
  return true
end

function App:onCanvasUp()
  if self.viewer then self.viewer:panBy(0, floor(self.vrect.h * C.PAGE_STEP)) end
  return true
end

function App:close()
  if self.closed then return end
  UIManager:close(self)
end

-- KOReader events ------------------------------------------------------------------------------

function App:onSetDimensions()
  self:layoutFrame()
  local v, cam = self.vrect, self.cam
  cam.w, cam.h, cam.ox, cam.oy = v.w, v.h, v.x, v.y
  self.viewer.gs.view = C.screen_view(cam)
  self.viewer.screen = { x = 0, y = 0, w = self.dimen.w, h = self.dimen.h }
  self.viewer:recompose()
  UIManager:setDirty("all", "full")
end

function App:onResume()
  if self.remote then self.remote:kick() end
end

function App:onNetworkConnected()
  if self.remote then self.remote:kick() end
end

function App:onCloseWidget()
  self.closed = true
  self:spinStop()
  self:dotsStop()
  if self.remote then self.remote:dropReport() end
  if self.live then self.live:closeAll() end
  if self.answers then self.answers:stop() end
  if self.store then
    local ok, err = pcall(self.store.flush, self.store, self.cam)
    if not ok then warn("saving the canvas failed:", err) end
  end
  if self.cache then
    local s = self.cache:stats()
    log(string.format("closed: %d cards drawn, %d cache hits, %d misses, %d evicted, %.1f MB cached",
      s.renders, s.hits, s.misses, s.evicted, s.bytes / 1048576))
  end
  self:closeView()
  self.pen:stop()
  UIManager:setDirty(nil, "full")
end

-- Drawing ------------------------------------------------------------------------------------

function App:statusText()
  local n = self.store and S.count(self.store.scene) or 0
  local r = self.remote
  local note = self.hint or self.event
  local sel = self.viewer and self.viewer.selected
  if self.viewer and self.viewer:carrying() then
    note = (note and (note .. "; ") or "") .. M.CARRY_HINT
  elseif sel then
    note = (note and (note .. "; ") or "") .. "card selected"
  end
  if r then
    local text = r:statusText{
      live = false, cur = self.asked,
      number = function(id) return S.z(self.store.scene, id) end,
      note = note, empty = n == 0,
    }
    return text .. string.format("  (%d cards)", n)
  end
  local cam = self.cam
  local text = string.format("canvas: %d cards, at %d, %d, settle %s", n, cam and cam.x or 0, cam and cam.y or 0,
    self.viewer and self.viewer.settle or "?")
  if note then text = text .. "  " .. note end
  return text
end

function App:paintTo(bb, x, y)
  self.dimen.x, self.dimen.y = x, y
  bb:paintRect(x, y, self.dimen.w, self.dimen.h, Blitbuffer.COLOR_WHITE)
  self.chrome:paintHeader(bb, x, y)
  local v = self.vrect
  if self.view and self.view.bb then bb:blitFrom(self.view.bb, x + v.x, y + v.y, 0, 0, v.w, v.h) end
  if self.live then self.live:paintOverlay(bb, x, y) end
  self.chrome:paintStatus(bb, x, y)
  local ox, oy = self:penOrigin()
  self.pen:paintTo(bb, x + ox, y + oy)
  self.chrome:paintOver(bb, x, y)
end

-- Benchmark and checks -----------------------------------------------------------------------

function App:benchDir() return DataStorage:getDataDir() .. "/" .. M.BENCH_DIR end

--- Looks for a benchmark request (tools/kobo/bench.sh) while the app is open.
function App:pollBench()
  if self.closed then return end
  local req = self:benchDir() .. "/request"
  local text = read(req)
  if text and not self.benching then
    os.remove(req)
    self.benching = true
    log("benchmark requested:", (text:gsub("%s+$", "")))
    local ok, err = pcall(function()
      require("koreader.canvas.bench").run{ app = self, request = text, dir = self:benchDir(),
        done = function() self.benching = false end }
    end)
    if not ok then
      self.benching = false
      warn("the benchmark failed to start:", err)
    end
  end
  UIManager:scheduleIn(M.BENCH_POLL, function() self:pollBench() end)
end

--- For emulator scenarios: whether the screen shows the view the viewer
--- composed, and whether that view equals a fresh compose of the same
--- camera (no seams, no leftovers). Returns a report line and the counts.
function App:check()
  local v = self.vrect
  local fresh = render.new{ BB = Blitbuffer, type = self.view.bb:getType(), scene = self.store.scene, cache = self.cache }
  fresh.selected, fresh.lifted, fresh.knob = self.view.selected, self.view.lifted, self.view.knob
  fresh.cross, fresh.cross_bb = self.view.cross, self.view.cross_bb
  fresh:full(self.view.cam)
  local function diff(a, ax, ay, b, bx, by, w, h)
    local n = 0
    for yy = 0, h - 1 do
      for xx = 0, w - 1 do
        local p = a:getPixel(ax + xx, ay + yy):getColorRGB32()
        local q = b:getPixel(bx + xx, by + yy):getColorRGB32()
        if p.r ~= q.r or p.g ~= q.g or p.b ~= q.b then n = n + 1 end
      end
    end
    return n
  end
  local seams = diff(self.view.bb, 0, 0, fresh.bb, 0, 0, v.w, v.h)
  local shown = diff(Screen.bb, v.x, v.y, self.view.bb, 0, 0, v.w, v.h)
  fresh:free()
  local cam = self.view.cam
  local line = string.format("check: camera %d,%d; view vs fresh compose: %d pixels differ; screen vs view: %d pixels differ",
    cam.x, cam.y, seams, shown)
  log(line)
  return line, seams, shown
end

function M.new(opts)
  return App:new{ repo = opts.repo, settings = opts.settings }
end

--- OpenUI settings > Copy my paper pages onto the canvas: the paper
--- document's pages that are not on the canvas yet go on it, in columns right
--- of everything (the paper stays as it is). Returns how many were added.
function M.copyPaper(opts)
  local settings, repo = opts.settings, opts.repo
  local lib = assert(openui.library(read(repo .. "/" .. M.LIBRARY) or ""))
  local st = store.open{ dir = settings:canvasDir(), log = function(message) warn(message) end }
  local specs = store.paper_pages(settings:docDir() or doc.default_dir(), doc.fs(),
    paper_origin(Screen:getWidth(), Screen:getHeight()))
  local added = st:add(specs, measurer(lib))
  st:flush()
  log("copied", #added, "paper pages onto the canvas")
  return #added
end

M.App = App

return M
