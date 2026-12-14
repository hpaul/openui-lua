--[[
Live cards of the canvas (phase P5): a card that is written on, streams an
answer, or waits to be asked about gets what a page has in the paper app:
a sheet (hosts/koreader/sheet.lua: its session, layout, pressed marks,
streaming and live edits, the pen's meanings), an ink store, and an asker
(hosts/koreader/asker.lua: auto-answer and presses on Claude's answers).
The paper's modules are used as they are; this module maps them onto the
canvas:

  - coordinates: a sheet lays its card out in card coordinates (0, 0 at the
    layout box's top left), with the card's padding and content-sized
    width (koreader.canvas.card pad_of, fit_of) through the sheet's place
    hook, so the card's bitmap, the pen's hit tests and the field ink agree;
  - one pen: the app's pen (hosts/koreader/pen.lua) belongs to the card it
    writes on (activate); every other live sheet keeps its card's ink in an
    ink store (a pen that never listens to input);
  - drawing: what a sheet would refresh, the canvas draws again: the card's
    bitmap is rendered from the sheet (card.layout_sheet), the view is
    composed and the refresh planner refreshes the old and new paint box
    ("stream": ui). The sheet's pen scribble (Claude is writing, the reading
    sign) is an overlay the app draws over the view (paintOverlay), stepped
    with "fast" refreshes of its box only;
  - an answer's place: the reading sign shows in the region the answer will
    go to (eink.canvas.place regions and choose, beside the writing first),
    computed once per ask (region);
  - at most MAX live sheets: the least recently used idle one is closed
    (its ink goes into its record first).

    local live = require("koreader.canvas.live")
    local L = live.new{ host = app }
    L:get(id, streaming)   -- the live entry of card id (opened when needed):
                           -- { id, sheet, asker, store, region, ... }
    L:activate(id)         -- the pen writes on card id (nil: empty canvas)
    L:sheetOf(id)          -- its sheet, or nil when it is not live
    L:sync(id)             -- the card drawn again from its sheet, refreshed
    L:region(id)           -- where an answer to card id goes (cached per ask)
    L:moved(ids)           -- cards ids moved or turned: their regions are found again
    L:paintOverlay(bb, x, y)
    L:updateReading()      -- every live sheet's reading sign
    L:close(id), L:closeAll()

`host` is the canvas app (koreader.canvas.app): store, scene, cam, viewer,
cache, library, pen, remote, settings, and the methods redraw(canvas rect,
kind), dirtyStatus(), cardPNG(id), hostEvent(id, ev), mayPress(id),
cardChanged(id, kind), wrote(id), answerOf(answer id, card id), noteAsk(id,
ev), log(...).
]]

local T = require("eink.tokens")
local hand = require("eink.hand")
local G = require("eink.canvas.geom")
local C = require("eink.canvas.camera")
local S = require("eink.canvas.scene")
local P = require("eink.canvas.place")
local kpen = require("koreader.pen")
local paint = require("koreader.paint")
local sheet = require("koreader.sheet")
local asker = require("koreader.asker")
local card = require("koreader.canvas.card")

local floor, max = math.floor, math.max

local M = {}

M.MAX = 8                     -- live sheets kept; idle ones beyond are closed
M.BOTTOM = S.LIMITS.card_h    -- a card's sheet has no page end
M.RESEND = 30                 -- s: a press on a card waits this long before it may go again
M.SIGN = { w = 170, h = 70 }  -- px: the pen scribble's box (koreader.sheet penRect)
M.SIGN_INSET = 16             -- px: the reading sign's place inside an answer's region

local now = sheet.now

local Live = {}
Live.__index = Live

function M.new(opts)
  local self = setmetatable({}, Live)
  self.host = opts.host
  self.entries = {} -- id -> entry
  self.clock = 0
  self.active = nil -- the card the pen writes on
  return self
end

function Live:scene() return self.host.store.scene end

function Live:sheetOf(id)
  local e = id and self.entries[id]
  return e and e.sheet or nil
end

-- The original penRect of every sheet (the module keeps its class private).
local base_pen_rect

-- An asker's view of the app for one card (hosts/koreader/asker.lua, A).
local function adapter(self, e)
  local host = self.host
  local pen = host.pen
  local penproxy = setmetatable({
    lastSeen = function() return pen:lastSeen() end,
    freeInk = function() return e.sheet.pen:freeInk() end,
  }, { __index = function(_, k) if k == "down" then return pen.down end end })
  local A = { pen = penproxy, chrome = {} }
  function A.onShow() return e.sheet.record end
  function A.stashPage() e.sheet:stash() end
  function A.pagePNG() return host:cardPNG(e.id) end
  function A.dirtyStatus() host:dirtyStatus() end
  function A.updateReading() self:updateReading() end
  function A.pressSent()
    local p = e.sheet.record
    return p ~= nil and p.sent_at ~= nil and now() - p.sent_at < M.RESEND
  end
  function A.noteSent(_, page)
    page.sent_at = now()
    host.store:changed(page)
  end
  function A.noteAsk(_, ev) host:noteAsk(e.id, ev) end
  function A.noteFailed(_, page, message)
    page.sent_at = nil
    host.hint = "Claude could not answer: " .. tostring(message):sub(1, 90)
  end
  function A.answerPage(_, id) host:answerOf(id, e.id) end
  function A.askExtra(_, report) if host.tools then host.tools:askExtra(e.id, report) end end
  return setmetatable(A, {
    __index = function(_, k)
      if k == "remote" then return host.remote end
      if k == "closed" then return host.closed end
      if k == "hint" then return host.hint end
    end,
    __newindex = function(t, k, v)
      if k == "hint" then host.hint = v else rawset(t, k, v) end
    end,
  })
end

-- The canvas rect of a card-local rect r of card c.
local function to_canvas(c, r)
  return { x = c.x + r.x, y = c.y + r.y, w = r.w, h = r.h }
end

-- The sheet's callbacks (koreader.sheet S) for entry e.
local function surface(self, e)
  local host = self.host
  return {
    refresh = function(mode, rect)
      local c = S.get(self:scene(), e.id)
      if not c then return end
      local tick = rect ~= nil and rect == e.sheet.pen_rect and mode == "fast"
      if not tick then self:sync(e.id) end
      if rect then host:redraw(to_canvas(c, rect), mode == "fast" and "ink" or "ui") end
    end,
    status = function() host:dirtyStatus() end,
    save = function(record) host.store:changed(record) end,
    event = function(kind, data)
      if kind == "action" then
        host:hostEvent(e.id, data)
      elseif kind == "changed" then
        host:cardChanged(e.id, data)
      elseif kind == "wrote" then
        e.region = nil
        host:wrote(e.id)
      elseif kind == "gesture" then
        if host.remote then host.remote:sendGesture(data.action, data.g, e.id) end
      elseif kind == "reading" then
        if e.asker then e.asker:updateReading() end
      end
    end,
    may_press = function() return host:mayPress(e.id) end,
    modal = function() return false end,
  }
end

--- The live entry of card id, opened when needed (streaming: its text still
--- comes). Nil when the card is not on the canvas.
function Live:get(id, streaming)
  local e = self.entries[id]
  self.clock = self.clock + 1
  if e then
    e.used = self.clock
    return e
  end
  local c = S.get(self:scene(), id)
  if not c or not c.page then return nil end
  local host = self.host
  e = { id = id, used = self.clock }
  e.store = kpen.new{ widget = host, paint_kept = false } -- an ink store: never started
  local s = sheet.new{
    library = host.library, scale = card.SCALE, space = card.SPACE,
    x = 0, top = 0, width = card.width(c), bottom = M.BOTTOM,
    pen = e.store, record = nil, surface = surface(self, e),
    log = function(...) host:log(...) end,
    place = function(sh, root)
      local cc = S.get(self:scene(), id) or c
      local pad = card.pad_of(root)
      local w, fit = card.fit_of(cc, pad)
      sh.x, sh.top, sh.width, sh.fit = pad, pad, w - 2 * pad, fit
    end,
  }
  e.sheet = s
  base_pen_rect = base_pen_rect or s.penRect
  -- The reading sign goes where the answer will: the region (P5).
  s.penRect = function(sh)
    if sh.reading and not sh.writing then
      local r = self:region(id)
      local cc = S.get(self:scene(), id)
      if r and cc then
        local b = r.box
        return { x = b.x - cc.x + M.SIGN_INSET, y = b.y - cc.y + M.SIGN_INSET, w = M.SIGN.w, h = M.SIGN.h }
      end
    end
    return base_pen_rect(sh)
  end
  -- Once the ask is out, the app's spinner shows at the answer's place
  -- instead of the reading sign (host spinning).
  local base_set_reading = s.setReading
  s.setReading = function(sh, on, top)
    return base_set_reading(sh, on and not host:spinning(id), top)
  end
  self.entries[id] = e
  s:open(c.page, streaming == true)
  e.asker = asker.new{ app = adapter(self, e), sheet = s, auto = host.settings:autoAsk(), canvas = true,
    log = function(...) host:log(...) end }
  -- The room an answer has: the region it goes to (the canvas has no page end).
  e.asker.spaceLeft = function() return self:space(id) end
  self:trim()
  return e
end

--- Where an answer to card id goes (eink.canvas.place regions, choose),
--- computed once and kept until the card is written on again or answered.
--- D20: it starts on the screen, and its width (up to FIT_MAX, the widest
--- an answer card is) and height are the free space between cards, past
--- the screen's edge if that is where the space goes.
function Live:region(id)
  local e = self.entries[id]
  if e and e.region then return e.region end
  local host = self.host
  local scene = self:scene()
  if not S.get(scene, id) then return nil end
  local ok, regions = pcall(P.regions, scene, id, C.view(host.cam), { max_w = S.FIT_MAX })
  local r = ok and P.choose(regions) or nil
  if e then e.region = r end
  return r
end

function Live:moved(ids)
  for _, id in ipairs(ids or {}) do
    local e = self.entries[id]
    if e then e.region = nil end
  end
end

--- The room for an answer to card id, for the ask (koreader.asker space).
function Live:space(id)
  local r = self:region(id)
  if not r then return { lines = 0, px = 0, width = S.FIT_MAX } end
  return { lines = max(0, r.lines or 0), px = floor(r.box.h), width = floor(r.width_px or r.box.w) }
end

--- Closes the least recently used idle sheets beyond MAX.
function Live:trim()
  local n = 0
  for _ in pairs(self.entries) do n = n + 1 end
  while n > M.MAX do
    local oldest, at
    for id, e in pairs(self.entries) do
      local s = e.sheet
      local busy = id == self.active or s.writing or s.live or s.reading
        or (e.asker and e.asker.auto and e.asker.auto:active())
      if not busy and (not at or e.used < at) then oldest, at = id, e.used end
    end
    if not oldest then break end
    self:close(oldest)
    n = n - 1
  end
end

--- The pen writes on card id now (nil: on empty canvas, or the chrome).
function Live:activate(id)
  if self.active == id then return end
  local pen = self.host.pen
  local old = self.active and self.entries[self.active]
  if old then
    old.sheet:stash()
    old.sheet.pen = old.store
    old.sheet:mapInk()
  end
  self.active = nil
  pen.ctx.recent = nil
  local e = id and self:get(id)
  if e then
    self.active = id
    e.sheet:stash()
    e.sheet.pen = pen
    e.sheet:mapInk()
  else
    pen:setInk({}, {})
  end
end

--- Card id drawn again from its sheet (when it is live) and refreshed:
--- the old and the new paint box, so a card that grew or shrank leaves
--- nothing behind.
function Live:sync(id)
  local scene = self:scene()
  local c = S.get(scene, id)
  if not c then return end
  local e = self.entries[id]
  if e then e.sheet:stash() end
  local before = G.copy(c.pb)
  c.page.rev = (c.page.rev or 0) + 1
  local host = self.host
  local bb, why = host.cache:render(c)
  if not bb then host:log("card", id, "could not be drawn:", why) end
  host:redraw(G.union(before, c.pb), "stream")
end

--- The pen scribbles of the live sheets (Claude is writing, the reading
--- sign), over the view at the cards' screen places.
function Live:paintOverlay(bb, x, y)
  local host = self.host
  local cam, v = host.cam, host.vrect
  for id, e in pairs(self.entries) do
    local s = e.sheet
    local c = S.get(self:scene(), id)
    if c and (s.writing or s.reading) and s.pen_rect and s.pen_step > 0 then
      local r = s.pen_rect
      local sx, sy = C.to_screen(cam, c.x + r.x, c.y + r.y)
      -- Only when the whole scribble is in the view (it must not touch the header or the status line).
      if sx >= v.x and sx + r.w <= v.x + v.w and sy >= v.y and sy + r.h <= v.y + v.h then
        local ox, oy = x + floor(sx - r.x + 0.5), y + floor(sy - r.y + 0.5)
        for _, pts in ipairs(hand.scribble(r.x + 8, r.y + 8, r.w - 16, r.h - 16, s.pen_step, T.batch.pen_steps, 21)) do
          paint.stroke(bb, ox, oy, pts, T.pen.medium)
        end
      end
    end
  end
end

function Live:updateReading()
  for _, e in pairs(self.entries) do
    if e.asker then e.asker:updateReading() end
  end
end

--- Closes card id's live sheet: its ink goes into its record.
function Live:close(id)
  local e = self.entries[id]
  if not e then return end
  if self.active == id then self:activate(nil) end
  pcall(e.sheet.stash, e.sheet)
  e.sheet:close()
  if e.asker then e.asker:close() end
  self.entries[id] = nil
end

function Live:closeAll()
  for id in pairs(self.entries) do self:close(id) end
end

return M
