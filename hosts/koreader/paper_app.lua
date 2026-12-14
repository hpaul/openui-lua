--[[
OpenUI paper: the pages app of the OpenUI plugin (Tools > OpenUI paper).
Pages from an agent or from Claude come through the bridge (tools/bridge/,
protocol in tools/bridge/src/kobo.ts) and are drawn by hand, one page of a
document at a time, as on paper (hosts/koreader/doc.lua):

  - every page from the bridge is added at the end and shown; the header
    says "page k of n",
  - the page buttons (RPgFwd/RPgBack, PageDown/PageUp in the emulator), a
    finger swipe left/right, or the < > in the header turn the pages;
    forward on the last page adds a blank page for your own drawing (the
    header shows + then), unless that page is a blank page still empty,
  - ink that means nothing stays on the page; a scribble over it or the
    eraser rubs it out; a strike through a text, card, callout or chart
    removes that component (and what is inside it) in place, without moving
    anything else (adapters/eink/pen.lua, "Removing"),
  - options, check boxes, fields, ink and removing work on every page;
    buttons and follow-ups answer only on the latest page from Claude, on
    older ones the status line says so,
  - an answer carries a PNG of the whole page as drawn; changes made on the
    tablet (a blank page, kept ink, removed parts) go to the bridge as POST
    /kobo/page with a PNG, REPORT_DELAY s after the last one (remote.lua),
  - the document is saved a few seconds after each change, under KOReader's
    data dir (openui-doc/), and read again when the app opens,
  - auto-answer (asker.lua): once the user wrote free ink on the page on
    show and the pen left the screen for AUTO_ASK_PAUSE s, the page goes to
    Claude (POST /kobo/ask with "auto": true); the reading sign shows where
    the answer will go. The setting "Auto-answer" turns it off,
  - Claude's answer on the asked page (an edit) is drawn while Claude writes
    it, under the user's lowest ink (sheet.lua, beginLive), then merged as
    OpenUI's edit mode says (applyEdit); that is what the page keeps,
  - an answer that does not fit the page is not cut off: the root's
    children from the first one that does not fit move to a new page right
    after it, under a "continued" note (fitPage; koreader.paper, "Overflow"),
  - a page answers whoever wrote it: a button or follow-up on Claude's
    answer page is the next turn of that conversation, sent like an ask; on
    an agent's page it goes to POST /kobo/action,
  - a finger held on the cross for NEW_DOC_HOLD s asks "Start a new
    document?" (Yes / No, pen or finger). Yes archives the document
    (openui-doc/archive/<UTC time>/, nothing is deleted) and starts an empty
    one; the bridge hears of it. An agent's new_document does the same. A
    plain tap on the cross closes the app.

The parts: sheet.lua (the page on screen), remote.lua (the bridge),
asker.lua (asks and the reading sign), chrome.lua (header, status line, the
question), settings.lua (bridge address, auto-answer), doc.lua (the
document), pen.lua (the pen).

    local paper_app = require("koreader.paper_app")
    UIManager:show(paper_app.new{ repo = <folder with examples/library>, settings = s })

With `gallery = { title =, pages = { { id =, text = }, ... }, scale =, space = }`
the app shows
those pages instead (hosts/koreader/gallery.lua): kept in memory only, never
saved, no bridge, no auto-answer; a press turns to the next page.
]]

local openui = require("openui")
local T = require("eink.tokens")
local kpen = require("koreader.pen")
local doc = require("koreader.doc")
local paper = require("koreader.paper")
local chrome = require("koreader.chrome")
local sheet = require("koreader.sheet")
local remote = require("koreader.remote")
local asker = require("koreader.asker")

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local time = require("ui/time")
local Screen = Device.screen

local floor = math.floor

local M = {}

M.TITLE = "remote" -- the header's name for the document (it was the demo's "remote" example)
M.SCALE = 1.0 -- type size of the pages
M.SPACE = 0.85 -- spacing of the pages
M.CHROME = 0.85 -- type size of the header
M.STATUS = 0.75 -- type size of the status line
M.LIBRARY = "examples/library/openui-chat.json" -- the official OpenUI chat library, under opts.repo
M.RESEND = 30 -- seconds: after an answer is sent, further presses wait this long
M.MAX_STATUS_ERROR = 90 -- characters of an error shown in the status line
M.NEW_DOC_HOLD = 1.0 -- seconds: a finger held this long on the cross asks to start a new document

local now = sheet.now

local function log(...) logger.info("openui paper:", ...) end
local function warn(...) logger.warn("openui paper:", ...) end

local function clip(message)
  message = tostring(message)
  if #message > M.MAX_STATUS_ERROR then message = message:sub(1, M.MAX_STATUS_ERROR) .. "..." end
  return message
end

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function geom(r) return Geom:new{ x = floor(r.x), y = floor(r.y), w = math.ceil(r.w), h = math.ceil(r.h) } end

--- KOReader's hold delay in seconds: its "hold" gesture comes this long after the touch.
local function hold_interval()
  local gd = Device.input and Device.input.gesture_detector
  local iv = gd and gd.ges_hold_interval
  local ok, s = pcall(function() return iv and time.to_s(iv) end)
  return (ok and type(s) == "number") and s or 0.5
end

local App = InputContainer:extend{ covers_fullscreen = true }

function App:init()
  self.ges_events = {
    TapPaper = { GestureRange:new{ ges = "tap", range = function() return self.dimen end } },
    SwipePaper = { GestureRange:new{ ges = "swipe", range = function() return self.dimen end } },
    -- KOReader's "hold" comes after its hold delay; onHoldPaper waits the rest of NEW_DOC_HOLD.
    HoldPaper = { GestureRange:new{ ges = "hold", range = function() return self.dimen end } },
    HoldReleasePaper = { GestureRange:new{ ges = "hold_release", range = function() return self.dimen end } },
  }
  -- The page buttons turn the document's pages.
  local group = Device.input and Device.input.group
  if group and group.PgFwd and group.PgBack then
    self.key_events = { DocNext = { { group.PgFwd } }, DocPrev = { { group.PgBack } } }
  end
  self.library = assert(openui.library(read(self.repo .. "/" .. M.LIBRARY) or ""))
  self.chrome = chrome.new{
    scale = M.CHROME,
    status_scale = M.STATUS,
    title = function()
      local d = self.doc
      local title = self.gallery and self.gallery.title or M.TITLE
      return title .. ", page " .. math.max(d and d.current or 0, 0) .. " of " .. (d and #d.pages or 0)
    end,
    pages = function() return self.doc.current, #self.doc.pages end,
    status = function() return self:statusText() end,
    refresh = function(mode, rect) self:refresh(mode, rect) end,
  }
  self.pen = kpen.new{
    widget = self,
    -- While the New document question is up, the pen acts on nothing under it.
    items = function() return (self.sheet and not self.chrome.question) and self.sheet.view.items or {} end,
    boxes = function() return (self.sheet and not self.chrome.question) and self.sheet.view.boxes or {} end,
    node = function(id) return self.sheet and self.sheet.session:node(id) end,
    on_action = function(action, g) self:onPen(action, g) end,
    keep = function(g) return self.sheet ~= nil and self.sheet:keepInk(g) end,
    line_height = function(role) return self.sheet and self.sheet:lineHeight(role) end,
  }
  self.pen:start()
  self:layoutFrame()
  self:start()
end

--- Maps a sheet's or the chrome's refresh to this widget.
function App:refresh(mode, rect)
  if self.closed then return end
  if not rect then
    UIManager:setDirty(self, mode)
    return
  end
  local g = geom(rect)
  UIManager:setDirty(self, function() return mode, g end)
end

function App:dirtyStatus()
  if self.closed then return end
  self.chrome:dirtyStatus()
end

function App:layoutFrame()
  local W, H = Screen:getWidth(), Screen:getHeight()
  self.dimen = Geom:new{ x = 0, y = 0, w = W, h = H }
  self.frame = self.chrome:layout(W, H)
end

--- Shows the document's current page in a new sheet.
function App:start()
  if self.sheet then self.sheet:close() end
  if self.asker then self.asker:close() end
  self:openStore()
  local page = self.store:page(self.doc.pages[self.doc.current])
  self.pen:clear()
  self.event = nil
  self.hint = nil -- a short note about the document in the status line
  self.sent = page and page.sent_at or nil -- when the last answer went to the assistant
  self.cur = page
  local f = self.frame
  self.sheet = sheet.new{
    library = self.library, scale = self.gallery and self.gallery.scale or M.SCALE,
    space = self.gallery and self.gallery.space or M.SPACE,
    x = f.M, top = f.top, width = f.width, bottom = f.bottom,
    pen = self.pen, record = page, surface = self:surface(),
    log = log,
  }
  self.asker = asker.new{ app = self, sheet = self.sheet, auto = not self.gallery and self.settings:autoAsk(), log = log }
  UIManager:setDirty(self, "full")
  if not self.gallery then self:startRemote() end
  self:openDoc(page)
end

--- The sheet's callbacks (hosts/koreader/sheet.lua, S).
function App:surface()
  return {
    refresh = function(mode, rect) self:refresh(mode, rect) end,
    status = function() self:dirtyStatus() end,
    save = function(record) self.store:changed(record) end,
    event = function(kind, data)
      if kind == "action" then
        self:hostEvent(data)
      elseif kind == "changed" then
        self:pageChanged(data)
      elseif kind == "wrote" then
        self.asker:wrote()
      elseif kind == "gesture" then
        if self.remote then self.remote:sendGesture(data.action, data.g, self.cur and self.cur.id) end
      elseif kind == "tap" then
        self:onChrome(data)
      elseif kind == "reading" then
        self:updateReading()
      end
    end,
    may_press = function() return self:mayPress() end,
    modal = function() return self.chrome.question ~= nil end,
  }
end

-- The bridge -------------------------------------------------------------------------------

--- Starts listening to the bridge, once; it keeps listening across pages.
function App:startRemote()
  if self.remote then return end
  self.remote = remote.new{
    url = self.settings:bridgeUrl(),
    have = self.doc and self.doc.have or nil,
    reset = self.doc and self.doc.reset or nil,
    log = log,
    app = {
      deliverPage = function(id, kind, piece, done) self:deliverPage(id, kind, piece, done) end,
      deliverEdit = function(e, piece, done) self:deliverEdit(e, piece, done) end,
      reset = function(token) self:newDocument(token) end,
      status = function() self:dirtyStatus() end,
      reading = function() self:updateReading() end,
      png = function() return self:pagePNG() end,
      opened = function() return self.sheet and self.sheet.record end,
      stash = function() self:stashPage() end,
      info = function()
        return { number = self.doc.current, count = #self.doc.pages, state = self.sheet and self.sheet:formState() }
      end,
      near = function() return self.pen:near() end,
      closed = function() return self.closed == true end,
    },
  }
end

function App:stopRemote()
  if not self.remote then return end
  self.remote:stop()
  self.remote = nil
end

--- A page from the bridge (remote.lua, A.deliverPage).
function App:deliverPage(id, kind, piece, done)
  local d = self.doc
  if piece == nil and not done then
    -- A new page goes at the end of the document; a page that comes again
    -- (after a cut) starts over in its place, keeping the user's ink.
    self:leavePage()
    local i, page = doc.find(d, id)
    if page then
      self.store:page(page)
      page.text, page.done = "", false
    else
      page = doc.add(d, { id = id, kind = "claude", answer = kind == "answer" })
      i = #d.pages
    end
    -- Claude's answer to the user: presses on it go back to Claude.
    if kind == "answer" then page.answer = true elseif kind == "agent" then page.answer = nil end
    d.current = i
    self.store:changed(page)
    self:start()
  elseif piece then
    local _, page = doc.find(d, id)
    if not page or #page.text + #piece > doc.LIMITS.text then return end
    page.text = page.text .. piece
    if self.sheet.record ~= page then return end -- the user turned to another page meanwhile
    self.sheet:push(piece)
  elseif done == true then
    local _, page = doc.find(d, id)
    if page then
      page.done = true
      d.have = id
      self.store:changed(page)
    end
    if not page or self.sheet.record ~= page then
      self:dirtyStatus()
      return
    end
    self.sheet:finish()
    self:fitPage()
    self:updateReading()
  else -- cut: the bridge sends the whole page again on the next connection
    self.sheet.writing = false
  end
end

--- An edit from the bridge (remote.lua, A.deliverEdit).
function App:deliverEdit(e, piece, done)
  local s = self.sheet
  if piece == nil and not done then
    -- On show, the edit is drawn while it streams (a provisional program, sheet:beginLive).
    self:beginLive(e)
  elseif piece then
    if s.live and s.live.e == e and not e.too_long then s:liveChunk() end
  elseif done == true then
    self:applyEdit(e)
    self.doc.have = e.id
    self.store:changed(nil)
  else -- cut: it comes again whole
    if s.live and s.live.e == e then s:endLive(true) end
  end
end

--- An edit of the page on show starts streaming: drawn as it comes.
function App:beginLive(e)
  local s = self.sheet
  if not s or not s.record or s.record ~= self.cur then return end
  s:beginLive(e)
end

--- An edit from the bridge (OpenUI edit mode, spec 7), whole: merged into
--- its page with openui.merge; the page changes in place (doc.apply_edit),
--- redrawn with only the changed parts refreshed when it is on show. The
--- merged text, or why there is none, goes back to the bridge.
function App:applyEdit(e)
  local d, r, s = self.doc, self.remote, self.sheet
  if r then r:edited(e.target) end
  -- The edit was drawn while it streamed: the spec's merge below is what the page keeps.
  local live = s.live and s.live.e == e and s.live or nil
  local i, page = doc.find(d, e.target)
  local function refuse(why)
    if live then s:endLive(true) end
    warn("edit", e.id, "of page", e.target, "not applied:", why)
    self.hint = "an edit could not be applied: " .. clip(why)
    self:dirtyStatus()
    if r then
      r:send("/kobo/page", { page = e.target, kind = page and page.kind or "claude", change = "edit", ink = false,
        removed = openui.js.array({}), edit = e.id, editError = why }, 3)
    end
  end
  if not page then return refuse("the tablet has no such page") end
  self.store:page(page)
  local merged, why = sheet.merge_edit(page, e)
  if not merged then return refuse(why) end
  local on_show = page == s.record and page == self.cur
  if live and not on_show then s:endLive(false) end
  live = on_show and live or nil
  local ok, err = pcall(function()
    if on_show then
      s:applyEdit(e, merged)
    else
      local low = doc.ink_bottom(page)
      local below = low and (low + floor(T.space.l * M.SPACE + 0.5)) or nil
      sheet.apply_offscreen(page, merged, self.library, below)
    end
  end)
  if not ok then return refuse("applying it failed: " .. tostring(err)) end
  if page.kind == "blank" then
    -- A blank page the user wrote on now holds OpenUI: Claude's answer page when Claude wrote it.
    page.kind = "claude"
    page.answer = e.kind == "answer" or nil
    if on_show then UIManager:setDirty(self, "ui") end
  end
  self.store:changed(page)
  log("edit", e.id, "applied to page", page.id, #merged, "bytes")
  self.hint = on_show and "Claude wrote on this page" or ("page " .. i .. " changed")
  self:dirtyStatus()
  local removed = {}
  for k, x in ipairs(page.removed) do removed[k] = { path = x.path, name = x.name, type = x.type } end
  local st = page.state
  if on_show then
    local snap = s:formState()
    if snap ~= nil then st = snap end
  end
  local png
  if on_show then png = self:pagePNG() end
  if r then
    r:send("/kobo/page", { page = page.id, kind = page.kind, change = "edit", number = i, count = #d.pages,
      ink = doc.has_ink(page), removed = openui.js.array(removed), formState = st, png = png, edit = e.id,
      text = merged }, 3)
  end
  if on_show then self:fitPage() end
  self:updateReading()
end

function App:updateReading()
  if self.asker then self.asker:updateReading() end
end

-- What the asker needs (hosts/koreader/asker.lua, A) ------------------------------------

--- The page on show, when it is the document's current page.
function App:onShow()
  local s = self.sheet
  if s and s.record ~= nil and s.record == self.cur then return self.cur end
  return nil
end

function App:pressSent() return self.sent ~= nil and now() - self.sent < M.RESEND end

function App:noteSent(page)
  self.sent = now()
  page.sent_at = self.sent
  self.store:changed(page)
end

function App:noteAsk(ev)
  self.hint, self.event = nil, ev and ("sent: " .. tostring(ev.humanFriendlyMessage)) or nil
end

function App:noteFailed(page, message)
  -- Nothing was answered: the page may be asked again at once.
  page.sent_at = nil
  if self.cur == page then self.sent = nil end
  self.event = nil
  self.hint = "Claude could not answer: " .. clip(message)
end

--- Claude writes page `id` as its answer: presses on it go back to Claude.
function App:answerPage(id)
  local _, answer = doc.find(self.doc, id)
  if answer and not answer.answer then
    answer.answer = true
    self.store:changed(nil)
  end
end

-- Answers ----------------------------------------------------------------------------------

--- True on Claude's answer page: its presses and follow-ups go to Claude.
function App:answersClaude()
  return self.cur ~= nil and self.cur.answer == true
end

--- Answers (buttons, follow-ups) count only on the latest page from Claude.
function App:mayAnswer()
  local latest = doc.latest_claude(self.doc)
  if latest == self.cur then return true end
  -- An answer that continues on later pages answers on each of them.
  local first = self.cur and (self.cur.cont or self.cur.id)
  if latest and first and latest.cont == first then return true end
  log("answer ignored, not the latest page from Claude")
  self.hint = "answers go on the latest page from Claude"
  self:dirtyStatus()
  return false
end

--- Before a press goes out (sheet:press): not twice within RESEND s, only
--- on the latest page from Claude, not while Claude still answers.
function App:mayPress()
  if self.gallery then return true end
  if self:pressSent() then
    log("press ignored, answer already sent")
    return false
  end
  if not self:mayAnswer() then return false end
  if self:answersClaude() and self.remote and self.remote:busy() then
    log("press ignored, Claude is busy")
    self.hint = "Claude is still answering"
    self:dirtyStatus()
    return false
  end
  return true
end

--- An event for the assistant (from the session, or a follow-up tap).
function App:hostEvent(ev)
  if self.gallery then
    -- The gallery sends nothing: a press turns to the next page.
    self.event = "gallery: " .. tostring(ev.humanFriendlyMessage)
    if self.doc.current < #self.doc.pages then self:flip(1) else self:dirtyStatus() end
    return
  end
  -- One answer per page: repeat taps would send it again.
  if self:pressSent() then
    log("event ignored, answer already sent:", ev.humanFriendlyMessage)
    return
  end
  if not self:mayAnswer() then return end
  -- A page answers whoever wrote it: on Claude's answer page the press is
  -- the next turn of that conversation, sent like an ask.
  if self:answersClaude() then
    self.asker:ask(ev)
    return
  end
  self.sent = now()
  if self.cur then self.cur.sent_at = self.sent end
  self.event = "sent: " .. tostring(ev.humanFriendlyMessage)
  log("event", ev.type, ev.humanFriendlyMessage, openui.json.encode(ev.formState))
  if self.remote then
    local s = self.sheet
    self.remote:sendAction(ev, s:fieldInkList(), self.cur and (self.cur.cont or self.cur.id))
  end
  self:dirtyStatus()
end

-- The document (hosts/koreader/doc.lua) -----------------------------------------------------

--- A document store that keeps document `d` in memory only.
local function memory_store(d)
  return { doc = d, changed = function() end, flush = function() end, page = function(_, p) return p end,
    archive = function(st)
      local fresh = doc.new()
      fresh.have, fresh.reset = st.doc.have, st.doc.reset
      local n = #st.doc.pages
      st.doc = fresh
      return { pages = n, moved = 0, archives = 0, name = "(in memory only)" }
    end }
end

--- A document of finished pages { { id =, text = }, ... } (the gallery).
local function gallery_doc(pages)
  local d = doc.new()
  for _, g in ipairs(pages or {}) do
    local page = doc.add(d, { id = g.id, kind = "claude" })
    if page then page.text, page.done = g.text, true end
  end
  d.current = #d.pages > 0 and 1 or 0
  return d
end

--- Opens the saved document, once. If that fails the document lives in
--- memory only, and the app goes on.
function App:openStore()
  if self.store then return end
  if self.gallery then
    self.store = memory_store(gallery_doc(self.gallery.pages))
    self.doc = self.store.doc
    return
  end
  local ok, store = pcall(doc.store, {
    dir = self.settings:docDir(),
    busy = function() return self.pen:near() end,
    before = function() self:stashPage() end,
    log = function(message) warn(message) end,
  })
  if not ok then
    warn("the document cannot be opened, it is kept in memory only:", store)
    store = memory_store(doc.new())
  end
  self.store, self.doc = store, store.doc
  log("document with", #self.doc.pages, "pages, showing", self.doc.current)
end

--- Draws document page `page` into the new sheet start() made.
function App:openDoc(page)
  if not page then return end
  local r, s = self.remote, self.sheet
  local live = r ~= nil and r.page == page.id and not page.done
  s:open(page, live)
  -- An edit of this page still streaming is drawn as it comes; a whole page that does not fit continues on a new one.
  local e = r and r.edit
  if e and e.target == page.id and not e.too_long then
    self:beginLive(e)
    s:liveChunk()
  elseif not live then
    self:fitPage()
  end
  self:updateReading()
end

--- Puts the page on show (its ink and form state) into the document.
function App:stashPage()
  local s = self.sheet
  if not s or not s.record or s.record ~= self.cur then return end
  s:stash()
end

--- Before another page is shown: its pending report goes now, its ink and
--- state into the document.
function App:leavePage()
  local opened = self.sheet and self.sheet.record
  if not opened then return end
  local r = self.remote
  if r and r.report and r.report.page == opened then r:sendReport() end
  self:stashPage()
  self.store:changed(opened)
end

--- Turns `delta` pages; forward on the last page adds a blank page.
function App:flip(delta)
  local d = self.doc
  local to = d.current + delta
  if to < 1 then return true end
  if to > #d.pages then
    self:stashPage()
    local last = d.pages[#d.pages]
    if last and last.kind == "blank" and not doc.has_ink(last) then
      self.hint = "this blank page is still empty"
      self:dirtyStatus()
      return true
    end
    self:leavePage()
    local page = doc.add(d, { kind = "blank" })
    d.current = #d.pages
    self.store:changed(page)
    log("blank page", page.id, "added,", #d.pages, "pages")
    self:start()
    if self.remote then self.remote:reportNow(page, { blank = true }) end
    return true
  end
  self:leavePage()
  d.current = to
  self.store:changed(nil)
  self:start()
  return true
end

--- A change the user made on the document page: saved, and reported.
function App:pageChanged(kind)
  local opened = self.sheet and self.sheet.record
  if not opened then return end
  if self.hint then
    self.hint = nil
    self:dirtyStatus()
  end
  self.store:changed(opened)
  if self.remote then self.remote:reportSoon(kind) end
end

--- An answer that does not fit the page on show continues on a new page
--- right after it (koreader.paper, "Overflow"): the root's children are
--- split at the first one that does not fit; that one and the rest move to
--- the continuation page, under a "continued" note, and this page ends
--- with "continued on next page". What the user did on the moved parts
--- (struck out, handwriting, pressed marks) and the form state go with
--- them; the free ink stays. Both pages go to the bridge (POST /kobo/page).
function App:fitPage()
  local s = self.sheet
  local page = s and s.record
  if not page or page ~= self.cur or page.kind ~= "claude" or not page.done then return end
  if page.text == "" or s.live or s.writing then return end
  local r = self.remote
  if r and (r.page == page.id or (r.edit and r.edit.target == page.id)) then return end
  if (s.view.bottom or 0) <= s.bottom then return end
  local root = s.session:root()
  if not root or #root.children < 1 then return end
  -- Each root child's lowest drawn point.
  local function bottom_of(n)
    local b = s.view.boxes[n.id]
    local low = b and (b.y + b.h) or nil
    for _, c in ipairs(n.children) do
      local cb = bottom_of(c)
      if cb and (not low or cb > low) then low = cb end
    end
    return low
  end
  local bottoms, names, n = {}, {}, #root.children
  for k, c in ipairs(root.children) do
    bottoms[k] = bottom_of(c)
    names[k] = c.statement or false
  end
  -- Room for the note and the root's own frame under it.
  local limit = s.bottom - 2 * s:lineHeight("prose")
  local k = paper.split_index(bottoms, limit, n)
  if not k then return end
  local first, second = paper.split(page.text, k, names)
  if not first then
    warn("the answer does not fit page", page.id, "and cannot be split:", second)
    return
  end
  self:stashPage()
  local d = self.doc
  local i = doc.find(d, page.id)
  if not i then return end
  local kept_removed, moved_removed = paper.move_paths(page.removed, k, "path")
  local kept_pressed, moved_pressed = paper.move_paths(page.pressed, k)
  local kept_below = paper.move_paths(page.below, k, "path")
  local flist = {}
  for path, f in pairs(page.fields) do flist[#flist + 1] = { path = path, f = f } end
  table.sort(flist, function(a, b) return a.path < b.path end)
  local kept_f, moved_f = paper.move_paths(flist, k, "path")
  local function fmap(list)
    local m = {}
    for _, x in ipairs(list) do m[x.path] = x.f end
    return m
  end
  local state
  if page.state ~= nil then
    local ok, copy = pcall(function() return openui.json.decode(openui.json.encode(page.state)) end)
    if ok then state = copy end
  end
  local cp = doc.add(d, { kind = "claude", answer = page.answer, cont = page.cont or page.id, after = i })
  cp.text, cp.done = second, true
  cp.removed, cp.pressed, cp.fields, cp.state = moved_removed, moved_pressed, fmap(moved_f), state
  page.text = first
  page.removed, page.pressed, page.below, page.fields = kept_removed, kept_pressed, kept_below, fmap(kept_f)
  log(string.format("page %s does not fit; children %d..%d continue on page %d (%s)", page.id, k, n, i + 1, cp.id))
  -- This page without the moved parts.
  local ch = s.session:update(first, false)
  s.program, s.pos = first, #first
  s:mapInk()
  s.batch:add(ch)
  s:flush()
  s:restoreMarks()
  self.store:changed(page)
  self.store:changed(cp)
  self.hint = "continued on page " .. (i + 1)
  self:dirtyStatus()
  local function removed_of(list)
    local out = {}
    for j, x in ipairs(list) do out[j] = { path = x.path, name = x.name, type = x.type } end
    return openui.js.array(out)
  end
  if r then
    r:send("/kobo/page", { page = page.id, kind = "claude", change = "split", number = i, count = #d.pages,
      ink = doc.has_ink(page), removed = removed_of(page.removed), formState = s:formState(), png = self:pagePNG(),
      text = first }, 3)
    r:send("/kobo/page", { page = cp.id, kind = "claude", change = "continued", number = i + 1,
      count = #d.pages, ink = false, removed = removed_of(cp.removed), formState = state, continues = page.id,
      text = second }, 3)
  end
end

-- New document: a clean slate, the old document archived ---------------------------------

--- A finger held on the cross: NEW_DOC_HOLD s after the touch, the New
--- document question. KOReader's "hold" comes after its own hold delay; the
--- rest is waited here, and a release before ends it.
function App:onHoldPaper(_, ges)
  if self.closed or self.chrome.question or not (ges and ges.pos) then return false end
  if not self.chrome:on("close", { x = ges.pos.x, y = ges.pos.y }) then return false end
  if self.pen:near() then return true end -- a resting hand
  local token = {}
  self.holding = token
  UIManager:scheduleIn(math.max(0, M.NEW_DOC_HOLD - hold_interval()), function()
    if self.holding ~= token or self.closed then return end
    self.holding = nil
    log("asking whether to start a new document")
    self.chrome:askNewDocument()
  end)
  return true
end

function App:onHoldReleasePaper()
  if not self.holding then return false end
  self.holding = nil -- let go too soon: nothing happens
  return true
end

--- A tap while the question is up: Yes starts a new document, No closes
--- the question; a tap elsewhere does nothing.
function App:onConfirm(p)
  local hit = self.chrome:hit(p)
  if hit ~= "yes" and hit ~= "no" then return end
  self.chrome:closeQuestion()
  if hit == "yes" then self:newDocument(nil) end
end

--- Starts a new document: the current one is saved and archived (its files
--- move to openui-doc/archive/<UTC time>/, doc.archive; nothing is deleted)
--- and an empty document waits for Claude. `token` nil: the user's Yes; the
--- bridge is told (POST /kobo/new-document) and starts afresh too. `token`:
--- the bridge's new_document; the tablet remembers it and only reports its
--- archive. An empty document is not archived.
function App:newDocument(token)
  local r = self.remote
  if self.chrome.question then
    self.chrome.question = nil
    UIManager:setDirty(self, "full")
  end
  local n = #self.doc.pages
  -- Archive, then tell the bridge (koreader.remote new_document, shared with the canvas's Clear).
  local info, err = remote.new_document(r, { pages = n, token = token,
    archive = function() return self.store:archive() end,
    doc = function() return self.store.doc end })
  if not info then
    warn("the document could not be archived, it stays:", err)
    self.hint = "could not archive the document: " .. clip(err)
    self:dirtyStatus()
    return
  end
  if n > 0 then
    log(string.format("new document; %d pages archived to %s (%d files), %d archives kept",
      n, tostring(info.dir or info.name), info.moved or 0, info.archives or 0))
  else
    log("new document; the document was empty, nothing archived")
  end
  self.doc = self.store.doc
  if token then
    self.doc.reset = token
    self.store:changed(nil)
  end
  self.sent = nil
  self.event = nil
  self:start()
  -- After start(), which clears the hint.
  self.hint = n > 0 and string.format("new document, %d pages archived", n) or "new document"
  self:dirtyStatus()
end

-- Input --------------------------------------------------------------------------------------

--- The close cross and the page arrows, for a finger or the pen.
function App:onChrome(p)
  local hit = self.chrome:hit(p)
  -- The New document question takes every tap while it is up.
  if hit == "yes" or hit == "no" or hit == "modal" then
    self:onConfirm(p)
    return true
  end
  if hit == "close" then
    self.closed = true
    UIManager:close(self)
    return true
  end
  if hit == "next" then return self:flip(1) end
  if hit == "prev" then return self:flip(-1) end
  return false
end

function App:onTapPaper(_, ges)
  -- Palm rejection: the pen drops a finger tap while it is near, and holds
  -- the others back a moment in case the pen comes near (a palm often lands
  -- before the pen is detected).
  local p = { x = ges.pos.x, y = ges.pos.y }
  self.pen:fingerTap(function()
    if self.closed then return end
    if self:onChrome(p) then return end
    self.sheet:tap(p)
  end)
  return true
end

--- A finger swipe turns the document's pages (left: forward), not while
--- the pen is near (a resting hand).
function App:onSwipePaper(_, ges)
  if self.pen:near() or self.chrome.question then return true end
  if ges.direction == "west" then
    self:flip(1)
  elseif ges.direction == "east" then
    self:flip(-1)
  end
  return true
end

--- The page buttons (RPgFwd/RPgBack on the Kobo, PageDown/PageUp in the emulator).
function App:onDocNext()
  if not self.chrome.question then self:flip(1) end
  return true
end

function App:onDocPrev()
  if not self.chrome.question then self:flip(-1) end
  return true
end

--- A pen action (adapters/eink/pen.lua): the question takes it while it is
--- up, else the sheet.
function App:onPen(action, g)
  if self.closed then return end
  if self.chrome.question then
    -- Yes or No with the pen; any other ink fades (sheet:keepInk).
    if g and (g.kind == "tap" or g.kind == "hold") and g.x then self:onConfirm({ x = g.x, y = g.y }) end
    return
  end
  self.sheet:onPen(action, g)
end

-- KOReader events -----------------------------------------------------------------------------

function App:onSetDimensions()
  self:layoutFrame()
  local s, f = self.sheet, self.frame
  if s then
    s.x, s.top, s.width, s.bottom = f.M, f.top, f.width, f.bottom
    s.view = s:build()
  end
  UIManager:setDirty("all", "full")
end

--- After a resume or when Wi-Fi is back, reconnect at once.
function App:onResume()
  if self.remote then self.remote:kick() end
end

function App:onNetworkConnected()
  if self.remote then self.remote:kick() end
end

function App:onCloseWidget()
  self.closed = true
  self.chrome.question, self.holding = nil, nil
  if self.remote then self.remote:dropReport() end
  self:stashPage()
  local opened = self.sheet and self.sheet.record
  if opened then self.store:changed(opened) end
  self.store:flush()
  if self.sheet then self.sheet:close() end
  if self.asker then self.asker:close() end
  self:stopRemote()
  self.pen:stop()
  UIManager:setDirty(nil, "full")
end

-- Drawing -----------------------------------------------------------------------------------

function App:statusText()
  if self.gallery then return self.event or "every OpenUI component, drawn by hand; nothing here is saved or sent" end
  local r = self.remote
  if not r then return "remote: starting" end
  local d = self.doc
  return r:statusText{
    live = self.sheet ~= nil and self.sheet.live ~= nil,
    cur = self.cur and self.cur.id,
    number = function(id) return (doc.find(d, id)) end,
    note = self.hint or self.event,
    empty = not (d and #d.pages > 0),
  }
end

function App:paintTo(bb, x, y)
  self.dimen.x, self.dimen.y = x, y
  bb:paintRect(x, y, self.dimen.w, self.dimen.h, Blitbuffer.COLOR_WHITE)
  self.chrome:paintHeader(bb, x, y)
  if self.sheet then self.sheet:paintTo(bb, x, y) end
  self.chrome:paintStatus(bb, x, y)
  self.chrome:paintOver(bb, x, y)
end

--- The whole screen as drawn now, as base64 PNG (kpen.pagePNG scales it).
function App:pagePNG()
  local W, H = self.dimen.w, self.dimen.h
  return kpen.pagePNG(W, H, function(bb)
    local x, y = self.dimen.x, self.dimen.y
    self:paintTo(bb, 0, 0)
    self.dimen.x, self.dimen.y = x, y
  end)
end

--- opts.repo: the folder that holds examples/library/ (the plugin's repo/,
--- or the repository in the emulator); opts.settings: koreader.settings.
function M.new(opts)
  return App:new{ repo = opts.repo, settings = opts.settings, gallery = opts.gallery }
end

M.App = App

return M
