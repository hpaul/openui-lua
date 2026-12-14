--[[
The bridge session of an OpenUI app on KOReader: pages and edits from the
bridge (tools/bridge/, protocol in tools/bridge/src/kobo.ts), and what the
tablet sends back: pen gestures, OpenUI actions, page reports, asks and
new documents. Network through hosts/koreader/stream.lua (listen, outbox,
ask), used as they are.

    local remote = require("koreader.remote")
    local r = remote.new{
      url = "http://192.168.1.10:8787",
      have = doc.have, reset = doc.reset,   -- what the tablet has drawn whole
      can = "marks,move,view,place",        -- optional (the canvas, phase P6):
                                            -- canvas ops come, A.deliverOp
      app = A,
      log = function(...) end,
    }
    r:stop()
    remote.new_document(r, o) -- the user's new document (the paper's New
                              -- document, the canvas's Clear), see below

A, the app's callback table:
  A.deliverPage(id, kind, piece, done, where)
      a page from the bridge: (id, kind, nil, false, where) when it starts,
      then (id, nil, text, false) for each piece, then (id, nil, nil, true)
      when it is whole, or (id, nil, nil, "cut") when the connection broke
      (it comes again whole); `where` (only with `can`): { place =, layout = }
      decoded from X-OpenUI-Place and X-OpenUI-Layout, or nil
  A.deliverOp(op, piece, done)
      only with `can`: a canvas op (tools/bridge/src/kobo.ts "The canvas"),
      the same way; op = { id, op = "marks"|"move"|"view", card, kind, text,
      too_long } collects the body (op.text already holds `piece`)
  A.deliverEdit(e, piece, done)
      an edit of page e.target, the same way; e = { id, target, kind, text,
      too_long } collects the patch (e.text already holds `piece`)
  A.reset(token)        an agent started a new document (new_document)
  A.status()            redraw the status line
  A.reading()           what Claude does changed: the reading sign may change
  A.png(page)           a PNG of what is on show (base64), or nil and why;
                        `page` (a record, or an id for an action): the page
                        it is about (the canvas shows many; paper ignores it)
  A.opened(page)        the document page record on show (the canvas: `page`
                        itself while it is on the canvas)
  A.stash(page)         puts the page on show into its record
  A.info(page)          { number =, count =, state = } for a page report
  A.near()              true while the pen is near (a report waits)
  A.reportExtra(page, body)  optional: adds to a page report's body (the
                        canvas: the card's box and Claude's marks)
  A.closed()            true once the app is gone

What Claude does now, for the status line and the auto-answer:
  r.page     a page streams (its id)
  r.edit     an edit streams (its record)
  r.asking   an ask is on its way, before Claude's first text
  r.waiting  an agent that listens took the ask (AGENT_WAIT at most)
  r.editing  Claude writes an edit of a page (EDIT_WAIT at most)
]]

local openui = require("openui")
local doc = require("koreader.doc")
local stream = require("koreader.stream")

local UIManager = require("ui/uimanager")
local time = require("ui/time")

local M = {}

M.REPORT_DELAY = 4 -- seconds: a change on a page is reported to the bridge this long after the last one
M.REPORT_MAX_WAIT = 30 -- seconds: while the pen is near, a report waits at most this long
M.NEW_DOC_TRIES = 5 -- tries of POST /kobo/new-document
M.AGENT_WAIT = 300 -- seconds: an ask the agent took shows "Claude is thinking…" at most this long
M.EDIT_WAIT = 600 -- seconds: Claude writing an edit of a page shows in the status line at most this long

M.OP_MAX = 64 * 1024 -- bytes of a canvas op's body (64 marks of at most 2000 bytes fit with room)
M.HEAD_MAX = 2000    -- bytes of an X-OpenUI-Place or X-OpenUI-Layout value

local function now() return time.to_s(time.monotonic()) end

--- A JSON object's text as a plain table, one level of objects deep (a
--- canvas op's body, an X-OpenUI-Place value), or nil when it is not one.
function M.object(text)
  if type(text) ~= "string" or text == "" then return nil end
  local js = openui.js
  local o = openui.json.decode(text)
  if not js.is_object(o) then return nil end
  local t = {}
  for _, k in ipairs(o.keys) do
    local v = js.get(o, k)
    if js.is_object(v) then
      local r = {}
      for _, kk in ipairs(v.keys) do r[kk] = js.get(v, kk) end
      v = r
    end
    t[k] = v
  end
  return t
end

--- The place and layout of a new card from a page's head (X-OpenUI-Place,
--- X-OpenUI-Layout, M.object each), or nil when it has neither.
function M.where(headers)
  if type(headers) ~= "table" then return nil end
  local out
  for key, name in pairs({ place = "x-openui-place", layout = "x-openui-layout" }) do
    local v = headers[name]
    local t = type(v) == "string" and #v <= M.HEAD_MAX and M.object(v) or nil
    if t then
      out = out or {}
      out[key] = t
    end
  end
  return out
end

--- The user starts a new document: one flow for the paper's New document
--- and the canvas's Clear. A page report still due and an ask on its way
--- are dropped; o.archive() moves the old document away (it returns its
--- info, or nil and why; not called when o.pages is 0: an empty document is
--- not archived); then the bridge is told (POST /kobo/new-document), so it
--- drops the old pages and asks too. o.token: the bridge's own
--- new_document (only its archive is reported); o.doc(): the new document,
--- whose epoch makes a retried POST a no-op. `r` may be nil (no bridge).
--- Returns the archive's info ({} when nothing was archived), or nil and
--- why, with the document left as it was.
function M.new_document(r, o)
  if r then
    r:dropReport()
    r:cancelAsk()
  end
  local n = o.pages or 0
  local info = {}
  if n > 0 then
    local why
    info, why = o.archive()
    if not info then return nil, why end
  end
  if r then
    r:send("/kobo/new-document", {
      archived = n,
      archives = info.archives,
      -- A retried POST for the same new document is a no-op on the bridge.
      doc = (n > 0 and not o.token) and o.doc().epoch or nil,
      reset = o.token,
    }, M.NEW_DOC_TRIES)
  end
  return info
end

local Remote = {}
Remote.__index = Remote

function M.new(opts)
  local self = setmetatable({}, Remote)
  self.A = opts.app
  self.log = opts.log or function() end
  self.base = opts.url
  self.state = "connecting"
  self.page, self.have = nil, nil
  local A = self.A
  local function gone() return self.stopped or A.closed() end
  self.box = stream.outbox{
    on_error = function(message, again)
      self.log("remote send failed:", message, again and "(will retry)" or "(dropped)")
    end,
  }
  self.listener = stream.listen{
    base = self.base,
    have = opts.have,
    reset = opts.reset,
    can = opts.can,
    on_reset = function(token)
      if gone() then return end
      -- An agent's new_document: archive here too (the bridge has already started afresh).
      self.log("remote, the bridge started a new document:", token)
      A.reset(token)
    end,
    on_status = function(state, message, wait)
      if self.stopped then return end
      self.state, self.message, self.wait = state, message, wait
      self.log("remote", state, message or "", wait or "")
      A.status()
    end,
    on_page = function(id, kind, edit, headers)
      if gone() then return end
      self.waiting = nil -- the agent (or Claude) answered
      local op = opts.can and A.deliverOp and headers and headers["x-openui-op"]
      if op == "marks" or op == "move" or op == "view" then
        -- A canvas op (phase P6): collected like an edit, done by the app.
        self.log("remote op", op, id, "on card", headers["x-openui-card"] or "-", kind or "")
        self.edit, self.op = nil, { id = id, op = op, card = headers["x-openui-card"], kind = kind, text = "" }
        A.deliverOp(self.op, nil, false)
        return
      end
      self.op = nil
      if edit then
        -- An edit of page `edit`: collected, then merged once whole.
        self.log("remote edit", id, "of page", edit, kind or "")
        self.edit = { id = id, target = edit, kind = kind, text = "" }
        A.deliverEdit(self.edit, nil, false)
        A.status()
        return
      end
      self.edit = nil
      self.log("remote page", id, kind or "")
      self.page = id
      A.deliverPage(id, kind, nil, false, opts.can and M.where(headers) or nil)
    end,
    on_chunk = function(text, id)
      if gone() then return end
      local o = self.op
      if o and o.id == id then
        if #o.text + #text <= M.OP_MAX then o.text = o.text .. text else o.too_long = true end
        A.deliverOp(o, text, false)
        return
      end
      local e = self.edit
      if e and e.id == id then
        if #e.text + #text <= doc.LIMITS.text then e.text = e.text .. text else e.too_long = true end
        A.deliverEdit(e, text, false)
        return
      end
      if self.page ~= id then return end
      A.deliverPage(id, nil, text, false)
    end,
    on_page_done = function(id)
      if gone() then return end
      local o = self.op
      if o and o.id == id then
        self.op = nil
        A.deliverOp(o, nil, true)
        return
      end
      local e = self.edit
      if e and e.id == id then
        self.edit = nil
        A.deliverEdit(e, nil, true)
        return
      end
      if self.page ~= id then return end
      self.page, self.have = nil, id
      A.deliverPage(id, nil, nil, true)
    end,
    on_page_cut = function(id, message)
      if self.stopped then return end
      local o = self.op
      if o and o.id == id then
        self.op = nil -- it comes again whole
        A.deliverOp(o, nil, "cut")
        return
      end
      local e = self.edit
      if e and e.id == id then
        A.deliverEdit(e, nil, "cut")
        self.edit = nil -- it comes again whole
        A.status()
        return
      end
      if self.page ~= id then return end
      -- The bridge sends the whole page again on the next connection.
      self.log("remote page cut:", id, message)
      self.page = nil
      A.deliverPage(id, nil, nil, "cut")
      A.status()
    end,
  }
  self.log("remote, listening to", self.base)
  return self
end

function Remote:stop()
  if self.stopped then return end
  self.stopped = true
  self.listener:stop()
  self.box:stop()
  if self.asking then self.asking.req:cancel() end
end

--- After a resume or when Wi-Fi is back, reconnect at once.
function Remote:kick()
  if not self.stopped then self.listener:kick() end
end

--- True while Claude answers (an ask on its way) or a page or an edit streams.
function Remote:busy()
  return self.asking ~= nil or self.page ~= nil or self.editing ~= nil or self.edit ~= nil
end

--- Drops an ask still on its way (the bridge stops Claude).
function Remote:cancelAsk()
  if self.asking then
    self.asking.req:cancel()
    self.asking = nil
  end
end

-- Sending ---------------------------------------------------------------------------------

--- Posts JSON to the bridge, in order with the rest; `tries` > 1 for actions.
function Remote:send(path, value, tries)
  if self.stopped then return end
  local ok, body = pcall(openui.json.encode, value)
  if not ok then
    self.log("remote, could not encode:", body)
    return
  end
  self.box:push(self.base .. path, body, tries)
end

--- Every decided pen gesture, as the pen logs it ("openui pen: tap -> press 12").
--- `page`: the id of the page on show, or nil.
function Remote:sendGesture(action, g, page)
  local target = action and (action.id or action.target)
  self:send("/kobo/event", {
    page = page or self.page or self.have or "",
    gesture = g and g.kind or "?",
    action = action and (action.tap or action.kind) or "nothing",
    target = target ~= nil and tostring(target) or nil,
  }, 1)
end

--- An OpenUI action for the agent, with the ink of every handwritten field
--- (`ink`, a list of { id, name, png }) and the whole page as drawn.
--- `page`: the id the action answers (a continuation page answers as the
--- page it continues), or nil.
function Remote:sendAction(ev, ink, page)
  local page_png, perr = self.A.png(page)
  if not page_png then self.log("remote, no page PNG:", perr) end
  self:send("/kobo/action", {
    page = page or self.page or self.have or "",
    type = ev.type,
    humanFriendlyMessage = ev.humanFriendlyMessage,
    params = ev.params,
    formName = ev.formName,
    formState = ev.formState,
    ink = openui.js.array(ink),
    pagePng = page_png,
  }, 3)
end

-- Page reports ------------------------------------------------------------------------------

--- A page report (POST /kobo/page, and POST /kobo/ask): `kinds` is a set of change names.
function Remote:reportBody(page, kinds, png)
  local list = {}
  for k in pairs(kinds) do list[#list + 1] = k end
  table.sort(list)
  local removed = {}
  for i, r in ipairs(page.removed) do removed[i] = { path = r.path, name = r.name, type = r.type } end
  local info = self.A.info(page)
  local body = {
    page = page.id,
    kind = page.kind,
    change = table.concat(list, ","),
    number = info.number,
    count = info.count,
    ink = doc.has_ink(page),
    removed = openui.js.array(removed),
    formState = info.state,
    png = png,
  }
  -- The canvas adds the card's box and Claude's marks on it (phase P6).
  if self.A.reportExtra then self.A.reportExtra(page, body) end
  return body
end

--- Reports the page on show (or `page`) to the bridge REPORT_DELAY s after its last change.
function Remote:reportSoon(kind, page)
  page = page or self.A.opened()
  if self.report and self.report.page ~= page then self:sendReport() end
  local t = now()
  self.report = self.report or { page = page, kinds = {}, since = t }
  self.report.kinds[kind] = true
  self.report.last = t
  if self.report.timer then return end
  self.report.timer = true
  local rep = self.report
  local function due()
    if self.A.closed() or self.report ~= rep then return end
    local wait = rep.last + M.REPORT_DELAY - now()
    if wait > 0.05 or (self.A.near() and now() - rep.since < M.REPORT_MAX_WAIT) then
      UIManager:scheduleIn(math.max(wait, 1), due)
      return
    end
    self:sendReport()
  end
  UIManager:scheduleIn(M.REPORT_DELAY, due)
end

--- A report due at once (a new blank page): kinds, now.
function Remote:reportNow(page, kinds)
  self.report = { page = page, kinds = kinds, since = now(), last = now() }
  self:sendReport()
end

--- POST /kobo/page: the page as drawn (PNG), its form state, its removed
--- parts. Fire-and-forget, through the same outbox as the gestures.
function Remote:sendReport()
  local rep = self.report
  self.report = nil
  local page = rep and rep.page
  if not page or page ~= self.A.opened(page) or self.stopped then return end
  self.A.stash(page)
  local png, err = self.A.png(page)
  if not png then self.log("remote, no page PNG:", err) end
  self:send("/kobo/page", self:reportBody(page, rep.kinds, png), 1)
end

--- The report still due for `page`, taken (it goes with an ask instead), or nil.
function Remote:takeReport(page)
  local rep = self.report
  if rep and rep.page == page then
    self.report = nil
    return rep
  end
  return nil
end

--- Forgets a report still due (a new document).
function Remote:dropReport() self.report = nil end

-- Asks --------------------------------------------------------------------------------------

--- POST /kobo/ask. o = { page = id, action = bool, auto = bool, body = json,
--- on_started = fn(id, how), on_error = fn(message) }. One ask at a time:
--- r.asking until Claude's first text (or an error).
function Remote:ask(o)
  local a = { page = o.page, action = o.action, auto = o.auto }
  self.asking = a
  a.req = stream.ask{
    base = self.base,
    body = o.body,
    on_started = function(id, how)
      if self.stopped or self.asking ~= a then return end
      self.asking = nil
      if how == "agent" then
        -- The agent in the user's session answers, with a page or an edit.
        self.log("ask, the agent that listens answers page", o.page)
        local w = { page = o.page }
        self.waiting = w
        UIManager:scheduleIn(M.AGENT_WAIT, function()
          if self.waiting == w then
            self.waiting = nil
            self.A.reading()
            self.A.status()
          end
        end)
      elseif how == "edit" then
        self.log("ask, Claude writes an edit of page", id)
        local w = { page = id }
        self.editing = w
        UIManager:scheduleIn(M.EDIT_WAIT, function()
          if self.editing == w then
            self.editing = nil
            self.A.reading()
            self.A.status()
          end
        end)
      else
        self.log("ask, Claude writes page", id)
      end
      o.on_started(id, how)
    end,
    on_error = function(message)
      if self.stopped or self.asking ~= a then return end
      self.asking = nil
      self.log("ask failed:", message)
      o.on_error(message)
    end,
  }
  return a
end

--- An edit of page `target` arrived whole: Claude no longer writes it.
function Remote:edited(target)
  if self.editing and self.editing.page == target then self.editing = nil end
end

-- The status line -------------------------------------------------------------------------

--- o = { live = an edit is drawn on show, cur = the id of the page on
--- show, number = fn(id) -> its page number, note = a hint, empty = the
--- document has no page yet }.
function Remote:statusText(o)
  if self.state == "retrying" then
    return string.format("remote: bridge unreachable, retrying in %d s (%s)", self.wait or 0, self.base)
  elseif self.state == "connecting" then
    return "remote: connecting to " .. self.base
  elseif self.page or (o.live and self.edit) then
    return "remote: Claude is writing"
  elseif self.asking or self.waiting then
    return "remote: Claude is thinking…"
  elseif self.editing or self.edit then
    local target = self.editing and self.editing.page or self.edit.target
    if o.cur == target then return "remote: Claude is thinking…" end
    local i = o.number(target)
    return "remote: Claude is writing on " .. (i and ("page " .. i) or "a page") .. "…"
  end
  local note = o.note and ("  " .. o.note) or ""
  -- An empty document (a fresh install, or a new document) waits for Claude.
  if o.empty then return "remote: connected, waiting for Claude" .. note end
  return "remote: connected" .. note
end

return M
