--[[
Asks Claude about a sheet: by itself once the user wrote on it and the pen
left (auto-answer, the pure rules in hosts/koreader/paper.lua, paper.auto),
or for a press or follow-up on Claude's answer page (the next turn of that
conversation). It also decides when the reading sign shows: the pen
scribble where the answer will go, while the page is about to be asked
about or the question is on its way.

    local asker = require("koreader.asker")
    local k = asker.new{ app = A, sheet = s, auto = true }   -- one per sheet
    -- canvas = true: the sheet is a canvas card; its asks say so (the bridge
    -- then asks Claude for a new page, placed beside the writing)
    k:wrote()            -- new free ink was kept on the sheet
    k:ask(ev, auto)      -- POST /kobo/ask; true when it went out
    k:updateReading()    -- after anything the reading sign depends on
    k:close()            -- the sheet is no longer on show

A, the app (hosts/koreader/paper_app.lua), gives:
  A:onShow()        the document page record on show when it is the current
                    page of the document, else nil
  A.remote          the bridge session (hosts/koreader/remote.lua), or nil
  A.pen             the pen (hosts/koreader/pen.lua)
  A.chrome          its .question is up while the New document question is
  A:stashPage(), A:pagePNG(), A:dirtyStatus()
  A:updateReading() the reading sign of the sheet on show now
  A.hint            a short note for the status line
  A:pressSent()     true while a press on this page waits RESEND s
  A:noteSent(page)  a press went out now (RESEND starts)
  A:noteAsk(ev)     the status line notes for an ask that went out
  A:askExtra(report) optional, canvas asks only: adds to the ask's body
                    (the card's ink map and set-of-mark image, phase P6)
  A:noteFailed(page, message)  the ask failed: the page may be asked again
  A:answerPage(id)  Claude writes page `id`: it is Claude's answer page
  A.closed          true once the app is gone

One ask at a time for the whole app (the bridge session's r.asking). On the
canvas each live card has its own asker (koreader.canvas.live); a card whose
writing waits while another ask is out keeps looking every AUTO_TICK s and
asks once the bridge is free.
]]

local openui = require("openui")
local T = require("eink.tokens")
local doc = require("koreader.doc")
local paper = require("koreader.paper")

local UIManager = require("ui/uimanager")
local time = require("ui/time")

local floor = math.floor

local M = {}

M.AUTO_ASK_PAUSE = 1.5 -- s without any pen frame (hovering included) after new free ink, then the page is asked about
M.READING_SIGN = 0.3 -- s after the pen left: the pen scribble starts where the answer will go
M.AUTO_TICK = 0.1 -- s between looks at the pen while new writing waits to be asked about

local function now() return time.to_s(time.monotonic()) end

local Asker = {}
Asker.__index = Asker

function M.new(opts)
  local self = setmetatable({}, Asker)
  self.A = opts.app
  self.sheet = opts.sheet
  self.canvas = opts.canvas == true
  self.log = opts.log or function() end
  -- Auto-answer: one state per page on show (koreader.paper).
  self.auto = opts.auto and paper.auto{ pause = M.AUTO_ASK_PAUSE, sign = M.READING_SIGN } or nil
  return self
end

function Asker:close() self.closed = true end

--- New free ink was kept on the page on show. An ask still waiting for its
--- first text is dropped (the bridge stops Claude); the page is asked about
--- again after the next pause.
function Asker:wrote()
  local a = self.auto
  if not a then return end
  if a:wrote() == "cancel" then
    local r = self.A.remote
    if r and r.asking and r.asking.auto then
      r:cancelAsk()
      self.log("auto-answer cancelled, the user writes more")
      self.A:dirtyStatus()
    end
  end
  self:arm()
  self:updateReading()
end

--- Looks at the pen every AUTO_TICK s while new writing waits to be asked about.
function Asker:arm()
  local a = self.auto
  if not a or self.ticking then return end
  self.ticking = true
  local function tick()
    if self.closed or self.A.closed then return end
    self:step()
    if a:active() then
      UIManager:scheduleIn(M.AUTO_TICK, tick)
    else
      self.ticking = nil
    end
  end
  UIManager:scheduleIn(M.AUTO_TICK, tick)
end

--- One look: asks once the pen has been away AUTO_ASK_PAUSE s (koreader.paper).
function Asker:step()
  local a = self.auto
  if not a then return end
  local A, s = self.A, self.sheet
  local r = A.remote
  local page = A:onShow()
  local busy = A.pen.down ~= nil or A.chrome.question ~= nil or s.writing or (r ~= nil and r:busy())
    or (r ~= nil and r.waiting ~= nil) -- an agent took the ask and still answers
    or not r or not page or page ~= s.record
  local act = a:step(now(), A.pen:lastSeen(), busy)
  if act == "ask" then
    self.log("auto-answer, the pen left", M.AUTO_ASK_PAUSE, "s ago: asking about page", page.id)
    if not self:ask(nil, true) then a:failed() end
  end
  self:updateReading()
end

--- Where an answer appended to the page on show starts: under the user's
--- lowest free ink and under the page's content (koreader.paper).
function Asker:answerTop()
  local s = self.sheet
  local low = doc.ink_bottom({ ink = self.A.pen:freeInk() })
  local content = (s.record and s.record.text ~= "") and s.view.bottom or nil
  return paper.answer_top(low, content, floor(T.space.l * s.space + 0.5)) or s.top
end

--- The room left under the user's writing: lines of prose at the page's type size and pixels.
function Asker:spaceLeft()
  local s = self.sheet
  local sp = paper.space_left(self:answerTop(), s.bottom, s:lineHeight("prose"))
  return { lines = sp.lines, px = sp.px, width = floor(s.width) }
end

--- The reading sign: the pen scribble where the answer will go, while the
--- page is about to be asked about or the question is on its way. The
--- answer's own writing takes over from it.
function Asker:updateReading()
  if self.closed then return end
  local A, s, a = self.A, self.sheet, self.auto
  local r, cur = A.remote, A:onShow()
  local on = false
  if cur and s.record == cur and not s.writing and not A.chrome.question then
    on = (a ~= nil and a.sign)
      or (r ~= nil and r.asking ~= nil and r.asking.page == cur.id and not r.asking.action)
      or (r ~= nil and r.waiting ~= nil and r.waiting.page == cur.id)
      or (r ~= nil and r.editing ~= nil and r.editing.page == cur.id)
  end
  s:setReading(on, function() return self:answerTop() end)
end

--- The page on show goes to Claude, as a PNG with its form state (POST
--- /kobo/ask): by itself after the user wrote on it (`auto`, see step), or
--- with `ev`, a press or follow-up on Claude's answer page, the next turn of
--- the conversation (its message, params and form state go with it). The
--- room left under the user's writing goes with it. Claude's answer comes
--- through the listen, as an edit of the page drawn while Claude writes it,
--- or as a new page. One ask at a time; a press is sent once per page
--- within RESEND s. Returns true when the ask went out.
function Asker:ask(ev, auto)
  local A, s = self.A, self.sheet
  local r, page = A.remote, s.record
  if not r or not page or page ~= A:onShow() then return false end
  if r.asking or r.page or r.edit then
    self.log("ask ignored, Claude is busy")
    if ev then
      A.hint = "Claude is still answering"
      A:dirtyStatus()
    end
    return false
  end
  if not auto and A:pressSent() then
    self.log("ask ignored, this page was sent already")
    return false
  end
  -- A report still due for this page goes with the ask instead.
  local kinds = { [ev and "press" or "ask"] = true }
  local due = r:takeReport(page)
  if due then
    for k in pairs(due.kinds) do kinds[k] = true end
  end
  A:stashPage()
  local png, err = A:pagePNG()
  if not png then
    self.log("ask, no page PNG:", err)
    A.hint = "could not take a picture of the page"
    A:dirtyStatus()
    return false
  end
  local report = r:reportBody(page, kinds, png)
  -- An agent that listens gets the handwriting of each field too, as with an action.
  local ink = s:fieldInkList()
  if #ink > 0 then report.fieldInk = openui.js.array(ink) end
  if ev then
    report.action = { type = ev.type, humanFriendlyMessage = ev.humanFriendlyMessage, params = ev.params,
      formName = ev.formName }
    if ev.formState ~= nil then report.formState = ev.formState end
  end
  if auto then report.auto = true end
  if self.canvas then report.canvas = true end
  local space = self:spaceLeft()
  report.space = space
  -- The canvas adds the card's ink map and its set-of-mark image (phase P6).
  if self.canvas and A.askExtra then A:askExtra(report) end
  local ok, body = pcall(openui.json.encode, report)
  if not ok then
    self.log("ask, could not encode:", body)
    return false
  end
  -- A press waits RESEND s before it may be sent again; writing on the page never does.
  if not auto then A:noteSent(page) end
  A:noteAsk(ev)
  -- The answer may come after the user turned to another page: then this
  -- sheet's auto-answer state is gone, and the reading sign is the app's
  -- current sheet's (A:updateReading).
  local function state() return (auto and not self.closed) and self.auto or nil end
  r:ask{
    page = page.id, action = ev ~= nil, auto = auto == true, body = body,
    on_started = function(id, how)
      if state() then state():started() end
      if how ~= "agent" and how ~= "edit" then A:answerPage(id) end
      A:updateReading()
      A:dirtyStatus()
    end,
    on_error = function(message)
      if state() then state():failed() end
      A:noteFailed(page, message)
      A:updateReading()
      A:dirtyStatus()
    end,
  }
  self.log("asked Claude about page", page.id, auto and "(auto)" or "",
    ev and ("(press: " .. tostring(ev.humanFriendlyMessage) .. ")") or "",
    string.format("space %d lines, %d px", space.lines, space.px), #body, "bytes")
  self:updateReading()
  A:dirtyStatus()
  return true
end

return M
