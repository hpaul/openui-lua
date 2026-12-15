--[[
Asks Claude about a sheet: by itself once the user underlined their new
writing, or (the setting Answer when I: pause) once they wrote on it and the
pen left (auto-answer, the pure rules in hosts/koreader/paper.lua,
paper.auto), or for a press or follow-up on Claude's answer page (the next
turn of that conversation). It also decides when the reading sign shows: the pen
scribble where the answer will go, while the page is about to be asked
about or the question is on its way.

    local asker = require("koreader.asker")
    local k = asker.new{ app = A, sheet = s, auto = true, trigger = "underline" }   -- one per sheet
    -- canvas = true: the sheet is a canvas card; its asks say so (the bridge
    -- then asks Claude for a new page, placed beside the writing)
    -- trigger: "underline" or "pause" (koreader.settings answerWhen)
    k:wrote(w)           -- new free ink was kept on the sheet; w (optional):
                         -- { strokes = the group, as kept in the free ink }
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
  A:noteAsk(ev, replace)  the status line notes for an ask that went out
                    (replace: the answer card it replaces, canvas only)
  A:replaceOf()     optional, canvas only: Claude's answer card to this
                    card's writing, which an underlined ask replaces in place
                    (koreader.canvas.answers replaceOf), or nil
  A:askExtra(report) optional, canvas asks only: adds to the ask's body
                    (the card's ink map and set-of-mark image, phase P6)
  A:noteFailed(page, message)  the ask failed: the page may be asked again
  A:answerPage(id)  Claude writes page `id`: it is Claude's answer page
  A.closed          true once the app is gone

Underline (trigger "underline"). Each kept group of free ink is checked
with eink.pen's underline against the newest writing before it: the
strokes of the last group that was writing (eink.pen is_writing: not an
underline, not a flat dash), as far as they are still on the sheet, with
the rest of their line of writing over the underline (the other free
strokes sharing LINE_SHARE of their height and centred over the line: a
word written in several groups, "Yes" then "?"); else all the sheet's
other free ink. An underline makes the sheet pending (paper.auto), and the
next AUTO_TICK asks about it, with "underline": true; on the canvas, when
the writing already has an answer card, also "replace": that card's id
(rethink in place: the bridge has Claude write the whole answer again as
an edit of it). A second underline within DOUBLE_UNDERLINE s of the last
one, with no writing between (a double underline), asks nothing more. The
underline stays as ink.

One ask at a time for the whole app (the bridge session's r.asking). On the
canvas each live card has its own asker (koreader.canvas.live); a card whose
writing waits while another ask is out keeps looking every AUTO_TICK s and
asks once the bridge is free. An ask the bridge refuses because its Claude
still answers (HTTP 409) waits and goes again (koreader.remote, Remote:ask);
a press made while Claude still answers waits the same way and goes out
once Claude is free (one press waits at a time; a second is not taken).
A press sends the page with all its writing, so that writing is not asked
about again by itself (paper.auto covered); handwriting in a form's field
never is (the pen gives it to the field, not as free ink).
]]

local openui = require("openui")
local T = require("eink.tokens")
local doc = require("koreader.doc")
local paper = require("koreader.paper")
local epen = require("eink.pen")

local UIManager = require("ui/uimanager")
local time = require("ui/time")

local floor, min, max = math.floor, math.min, math.max

local M = {}

M.AUTO_ASK_PAUSE = 1.5 -- s without any pen frame (hovering included) after new free ink, then the page is asked about
M.READING_SIGN = 0.3 -- s after the pen left: the pen scribble starts where the answer will go
M.AUTO_TICK = 0.1 -- s between looks at the pen while new writing waits to be asked about
M.RESEND = 30 -- s: after a press is sent, further presses on its page wait this long
M.DOUBLE_UNDERLINE = 3 -- s: an underline this soon after the last one, no writing between, is the same one
M.LINE_SHARE = 0.5 -- a stroke on the newest writing's line shares this much of the shorter one's height

local function now() return time.to_s(time.monotonic()) end

--- Whether a press sent at `sent_at` (s, monotonic; nil: none sent) still
--- waits RESEND s.
function M.sent_recently(sent_at) return sent_at ~= nil and now() - sent_at < M.RESEND end

local Asker = {}
Asker.__index = Asker

function M.new(opts)
  local self = setmetatable({}, Asker)
  self.A = opts.app
  self.sheet = opts.sheet
  self.canvas = opts.canvas == true
  self.log = opts.log or function() end
  -- Auto-answer: one state per page on show (koreader.paper).
  self.auto = opts.auto and paper.auto{ pause = M.AUTO_ASK_PAUSE, sign = M.READING_SIGN, trigger = opts.trigger } or nil
  self.fresh = nil -- the strokes of the newest writing (see "Underline")
  self.underlined = nil -- when the last underline of that writing came (s, monotonic)
  return self
end

function Asker:close() self.closed = true end

--- The box of the newest writing before `strokes` (eink.pen underline's
--- `above`, see "Underline"), or nil when the sheet has no other free ink.
function Asker:writingBefore(strokes)
  local free = self.A.pen:freeInk() or {}
  local new, on, list = {}, {}, {}
  for _, st in ipairs(strokes) do new[st] = true end
  for _, st in ipairs(free) do on[st] = true end
  for _, st in ipairs(self.fresh or {}) do
    if on[st] and not new[st] then list[#list + 1] = st end
  end
  if #list == 0 then
    for _, st in ipairs(free) do
      if not new[st] then list[#list + 1] = st end
    end
  else
    -- The rest of its line of writing over the underline (see "Underline").
    local x, y, w, h = epen.bounds(list)
    local lx, _, lw = epen.bounds({ strokes[#strokes] })
    local n, mine = #list, {}
    for i = 1, n do mine[list[i]] = true end
    for _, st in ipairs(free) do
      if lx and not new[st] and not mine[st] then
        local sx, sy, sw, sh = epen.bounds({ st })
        local mid = sx and sx + sw / 2
        if mid and mid >= lx and mid <= lx + lw then
          local share = min(y + h, sy + sh) - max(y, sy)
          if share > 0 and share >= M.LINE_SHARE * min(h, sh) then list[#list + 1] = st end
        end
      end
    end
  end
  local x, y, w, h = epen.bounds(list)
  return x and { x = x, y = y, w = w, h = h } or nil
end

--- New free ink was kept on the page on show (`w.strokes`: its group, when
--- known). With trigger "underline", an underline of the writing before it
--- makes the page pending (see "Underline"). An ask still waiting for its
--- first text is dropped (the bridge stops Claude) when this ink asks again
--- (koreader.paper auto wrote); the page is then asked about again.
function Asker:wrote(w)
  local a = self.auto
  if not a then return end
  local strokes = type(w) == "table" and type(w.strokes) == "table" and w.strokes or nil
  local under = false
  if a.trigger == "underline" and strokes then
    local line, t = epen.underline(strokes, self:writingBefore(strokes)), now()
    if line and self.underlined and t - self.underlined <= M.DOUBLE_UNDERLINE then
      self.underlined = t
      self.log("a second underline of the same writing: asked once")
    elseif line then
      under, self.underlined = true, t
      self.log("the user underlined their writing: asking")
    elseif epen.is_writing(strokes) then
      self.fresh, self.underlined = strokes, nil
    end
  end
  if a:wrote(under) == "cancel" then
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

--- One look: asks once the writing is underlined, or (trigger "pause") once
--- the pen has been away AUTO_ASK_PAUSE s (koreader.paper).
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
    if a.trigger == "underline" then
      self.log("auto-answer, the writing is underlined: asking about page", page.id)
    else
      self.log("auto-answer, the pen left", M.AUTO_ASK_PAUSE, "s ago: asking about page", page.id)
    end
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
--- or as a new page. One ask at a time: writing waits until Claude is
--- free, a press waits in the bridge session (koreader.remote ask, wait);
--- a press is sent once per page within RESEND s, and not taken while
--- another press waits. Returns true when the ask went out or waits.
function Asker:ask(ev, auto)
  local A, s = self.A, self.sheet
  local r, page = A.remote, s.record
  if not r or not page or page ~= A:onShow() then return false end
  -- Writing waits for Claude to be free (step); a press waits in the
  -- bridge session instead (koreader.remote ask, wait), one at a time.
  if not ev and (r.asking or r.page or r.edit) then
    self.log("ask ignored, Claude is busy")
    return false
  end
  if ev and r:pressWaits() then
    self.log("press ignored, another press waits for Claude")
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
  if auto and self.auto and self.auto.trigger == "underline" then
    report.underline = true
    -- Rethink in place: the answer card this writing already has is replaced (canvas).
    local replace = self.canvas and A.replaceOf and A:replaceOf() or nil
    if replace then report.replace = replace end
  end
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
  -- The press sends the page with all its writing: that writing is not asked about again by itself.
  if not auto then
    A:noteSent(page)
    if self.auto then self.auto:covered() end
  end
  A:noteAsk(ev, report.replace)
  -- The answer may come after the user turned to another page: then this
  -- sheet's auto-answer state is gone, and the reading sign is the app's
  -- current sheet's (A:updateReading).
  local function state() return (auto and not self.closed) and self.auto or nil end
  r:ask{
    page = page.id, action = ev ~= nil, auto = auto == true, body = body, wait = ev ~= nil,
    on_started = function(id, how)
      if state() then state():started() end
      if how == "page" then A:answerPage(id) end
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
    report.replace and ("(replaces " .. tostring(report.replace) .. ")") or "",
    ev and ("(press: " .. tostring(ev.humanFriendlyMessage) .. ")") or "",
    string.format("space %d lines, %d px", space.lines, space.px), #body, "bytes")
  self:updateReading()
  A:dirtyStatus()
  return true
end

return M
