--[[
The canvas and the bridge (phase P5): pages and edits from the bridge
(bridge/, protocol in bridge/src/kobo.ts; the canvas's own part,
phase P6, is koreader.canvas.tools), through the
paper app's bridge session (hosts/koreader/remote.lua), become cards.

  - A page that answers an ask (X-OpenUI-Kind: answer) is a new card in the
    region beside the card that was asked about (koreader.canvas.live
    region: eink.canvas.place regions r1..r6, beside the writing first), as
    wide as the region allows (FIT up to its width, D6), linked to it
    (from = that card, D15: it moves with it). D20: the region's top left is
    on the screen, but its size comes from the free space between cards, so
    the card may reach past the screen's edge (the user pans to read it);
    nothing is made narrower to fit the screen. The place is chosen when the
    ask goes out (the spinner shows there) and kept when the page comes,
    even if the user panned meanwhile; only a card that came onto it since
    moves it (eink.canvas.place keep). Another page (an agent's show) goes
    to a free place in the view (eink.canvas.place place).
  - The page streams into its card as it comes (the card's live sheet,
    koreader.sheet push/finish), drawn again at each batch.
  - An edit of a card (Claude's answer as an edit, or an agent's edit_page)
    is drawn while it streams and merged when whole, as on paper
    (sheet beginLive, liveChunk, applyEdit), then reported (POST /kobo/page
    with "edit" and "text", and the card's PNG).
  - A card that grew (a page or an edit that came) pushes the cards below
    it down, once, when the answer is whole (D5, eink.canvas.place
    push_down).
  - A wide answer: the bridge's Claude may ask for its answer card's width
    (an openui-layout block, bridge/src/ask.ts), which comes as
    X-OpenUI-Layout like an agent's. The card takes that width (S.sizing,
    cut to FULL) in a region beside the writing as wide as it, else at the
    free place nearest the writing (in the view when there is room); a
    spinner's held place (made for FIT_MAX) is not used then.
  - Rethink in place: an underlined ask about writing that already has an
    answer card (replaceOf: the newest of Claude's answer cards linked to it;
    none for Claude's own card, where writing is the next turn) names that
    card ("replace", koreader.asker); the bridge has Claude write the whole
    answer again as an edit of it, so the new answer streams into the same
    card (its root re-declared: the old parts go) and no card is added. Its
    spinner shows in that card. An edit with a width (X-OpenUI-Layout)
    resizes that card first (resize), and the card moves off any card it
    would then cover; without one the card keeps its size.
  - While an ask waits, a spinner (eink.canvas.spinner, drawn by the app's
    spinStart) shows where its answer card will go (placeNew, as for the
    page that comes), from the ask until the first page or edit starts;
    an error, a cancel or a timeout ends it too (pending: the app looks
    at each of its frames).

    local answers = require("koreader.canvas.answers")
    local a = answers.new{ host = app }
    a:start()            -- listen to the bridge (once)
    a:stop()
    a:asked(id, replace) -- an ask about card id went out: its spinner (in
                         -- answer card `replace` when the ask replaces it)
    a:replaceOf(id)      -- Claude's answer card to card id that an underlined
                         -- ask replaces in place (rethink), or nil
    a:started(id)        -- the bridge named the answer page (ask reply)
    a:pending()          -- whether an ask still waits for its answer
    a:forget(ids)        -- cards ids were deleted: an ask about one that still
                         -- waits is cancelled (koreader.remote cancelAsk), its
                         -- spinner and held place go, a report still due for
                         -- one is dropped, and a page that answers one of them
                         -- later is dropped (not placed); returns how many asks
    a:cleared()          -- the canvas was cleared (archived): nothing of the old
                         -- one is waited for or remembered (deleted ids, growth)

`host` is the canvas app (koreader.canvas.app): store, scene, cam, live,
settings, redraw(), dirtyStatus(), cardPNG(), cardsMoved(ids), log(), warn(), spinStart(key,
card id, x, y), spinStop(), hint, asked (the card last asked about),
answer_of (answer page id -> asked card id).
]]

local G = require("eink.canvas.geom")
local C = require("eink.canvas.camera")
local S = require("eink.canvas.scene")
local P = require("eink.canvas.place")
local bleed = require("eink.bleed")
local doc = require("koreader.doc")
local sheet = require("koreader.sheet")
local chrome = require("koreader.chrome")
local remote = require("koreader.remote")
local card = require("koreader.canvas.card")
local tools = require("koreader.canvas.tools")

local floor, max, min = math.floor, math.max, math.min

local M = {}

M.START_WAIT = 10 -- s: once the bridge named the answer page, the spinner waits this long for it to start

local Answers = {}
Answers.__index = Answers

function M.new(opts)
  -- gone: ids of deleted cards; dropped: pages not placed because they answer one.
  return setmetatable({ host = opts.host, grows = {}, gone = {}, dropped = {} }, Answers)
end

local clip = chrome.clip_status

function Answers:scene() return self.host.store.scene end

function Answers:start()
  local host = self.host
  if host.remote then return end
  local d = host.store.store.doc
  host.remote = remote.new{
    url = host.settings:bridgeUrl(),
    have = d.have,
    reset = d.reset,
    can = host.tools and tools.CAN or nil,
    log = function(...) host:log(...) end,
    app = {
      deliverPage = function(id, kind, piece, done, where) self:deliverPage(id, kind, piece, done, where) end,
      deliverOp = host.tools and function(op, piece, done) host.tools:deliverOp(op, piece, done) end or nil,
      reportExtra = host.tools and function(page, body) host.tools:reportExtra(page, body) end or nil,
      deliverEdit = function(e, piece, done) self:deliverEdit(e, piece, done) end,
      reset = function(token) self:reset(token) end,
      status = function() host:dirtyStatus() end,
      reading = function() host.live:updateReading() end,
      png = function(page) return host:cardPNG(type(page) == "table" and page.id or page) end,
      opened = function(page)
        local id = type(page) == "table" and page.id or page
        local c = id and S.get(self:scene(), id)
        return c and c.page or nil
      end,
      stash = function(page)
        local s = page and host.live:sheetOf(page.id)
        if s then s:stash() end
      end,
      info = function(page)
        local id = page and page.id
        local s = id and host.live:sheetOf(id)
        return { number = id and S.z(self:scene(), id) or nil, count = S.count(self:scene()),
          state = s and s:formState() or (page and page.state) }
      end,
      near = function() return host.pen:near() end,
      closed = function() return host.closed == true end,
    },
  }
end

function Answers:stop()
  local r = self.host.remote
  if r then r:stop() end
  self.host.remote = nil
end

--- An agent's new_document: the canvas stays as it is (it is not a paper
--- document); the token is kept so it is not taken again.
function Answers:reset(token)
  local host = self.host
  local d = host.store.store.doc
  d.reset = token
  host.store:changed(nil)
  host:log("the bridge started a new document; the canvas stays as it is")
end

-- The spinner while an ask waits -----------------------------------------------------------------

--- Claude's answer card to card id that an underlined ask replaces (see
--- "Rethink in place"), or nil.
function Answers:replaceOf(id)
  local scene = self:scene()
  local c = S.get(scene, id)
  if not c or c.page.answer then return nil end
  local found
  for _, k in ipairs(S.linked(scene, id)) do
    local a = S.get(scene, k)
    if a and a.page.answer and a.page.kind == "claude" then found = k end
  end
  return found
end

--- An ask about card id went out (host noteAsk): the answer page's place
--- is chosen now and held (self.held) until the page comes, and a spinner
--- shows there, keyed by the ask (card id and a count). An ask that
--- replaces answer card `replace` shows its spinner in that card instead.
function Answers:asked(id, replace)
  local host = self.host
  self.asks = (self.asks or 0) + 1
  self.started_at = nil
  self.held = nil
  local key = tostring(id) .. "#" .. self.asks
  local rc = replace and S.get(self:scene(), replace)
  if rc then
    host:spinStart(key, id, rc.x, rc.y)
    return
  end
  local ok, spot = pcall(self.placeNew, self, nil, "answer")
  if not ok or type(spot) ~= "table" then
    host:warn("no place for the spinner of the ask about card", id, ok and "" or tostring(spot))
    return
  end
  if spot.from then self.held = { key = key, spot = spot } end
  host:spinStart(key, id, spot.x, spot.y)
end

--- The place held for answer page `id` (the spinner's, Answers:asked), when
--- it answers the card that ask was about; checked again against the cards
--- now (a card may have come onto it meanwhile). Taken once.
function Answers:heldPlace(id, kind)
  local h = self.held
  if not h or kind ~= "answer" then return nil end
  local host = self.host
  local scene = self:scene()
  local from = host.answer_of[id] or host.asked
  if from ~= h.spot.from or not S.get(scene, from) then return nil end
  self.held = nil
  local sp = h.spot
  local h0 = 2 * P.LINE_H
  local x, y, w, how = P.keep(scene, sp.x, sp.y, { w = sp.size.max_w, h = h0, bleed = bleed.card(S.FIT_MAX, h0) })
  local size = { min_w = sp.size.min_w, max_w = max(S.FIT_MIN, min(sp.size.max_w, floor(w))) }
  return { x = x, y = y, size = size, from = from, how = "spinner's place, " .. how .. " (" .. sp.how .. ")" }
end

--- The bridge replied: Claude writes page `answer` (it comes through the
--- listen, maybe a moment later).
function Answers:started()
  self.started_at = sheet.now()
end

--- Whether an ask still waits for its answer's first text: on its way,
--- taken by an agent, an edit announced, or a page announced START_WAIT
--- ago at most (koreader.remote asking, waiting, editing).
function Answers:pending()
  local r = self.host.remote
  if not r then return false end
  if r.asking or r.queued or r.waiting or r.editing then return true end
  return self.started_at ~= nil and sheet.now() - self.started_at < M.START_WAIT
end

-- Deleted cards ------------------------------------------------------------------------------

function Answers:forget(ids)
  local host = self.host
  local gone = {}
  for _, id in ipairs(ids or {}) do
    gone[id], self.gone[id], self.grows[id] = true, true, nil
  end
  local n = 0
  local r = host.remote
  if r then
    if r.asking and gone[r.asking.page] then
      host:log("ask about card", r.asking.page, "cancelled: the card was deleted")
      r:cancelAsk()
      n = n + 1
    end
    if r.queued and gone[r.queued.page] then
      r:dropPress()
      n = n + 1
    end
    if r.waiting and gone[r.waiting.page] then r.waiting, n = nil, n + 1 end
    if r.editing and gone[r.editing.page] then r.editing, n = nil, n + 1 end
    local rep = r.report
    if rep and type(rep.page) == "table" and gone[rep.page.id] then r:dropReport() end
  end
  if self.held and gone[self.held.spot.from] then self.held = nil end
  -- Named but not started yet: no longer waited for (its page is dropped when it comes).
  if host.asked ~= nil and gone[host.asked] and self.started_at then self.started_at, n = nil, n + 1 end
  local keys = {}
  for k, e in pairs(host.spins or {}) do
    if gone[e.card] then keys[#keys + 1] = k end
  end
  for _, k in ipairs(keys) do host:spinStop(k) end
  return n
end

function Answers:cleared()
  self.gone, self.dropped, self.grows = {}, {}, {}
  self.held, self.started_at = nil, nil
end

--- Whether page `id` (a new page of `kind`) answers a deleted card, or is one.
function Answers:orphan(id, kind)
  if self.gone[id] then return true end
  if kind ~= "answer" then return false end
  local host = self.host
  local from = host.answer_of[id] or host.asked
  return from ~= nil and self.gone[from] == true
end

-- Growth and push-down (D5) ------------------------------------------------------------------

--- Remembers where card id ended before an answer makes it grow.
function Answers:growing(id)
  local c = S.get(self:scene(), id)
  if c and not self.grows[id] then self.grows[id] = c.pb.y + c.pb.h end
end

--- The answer in card id is whole: the cards below it that it now covers
--- (or comes nearer than CARD_GAP to) move down, once (D5).
function Answers:grown(id)
  local old = self.grows[id]
  self.grows[id] = nil
  local scene = self:scene()
  local c = S.get(scene, id)
  if not old or not c then return end
  local plan = P.push_down(scene, id, old)
  if #plan == 0 then return end
  local _, ids, area = P.apply(scene, plan)
  -- Saved, and their answer regions are found again where they are now.
  self.host:cardsMoved(ids)
  self.host:log(string.format("card %s grew: %d cards below pushed down (first by %d px)", id, #plan, plan[1].dy))
  if area then self.host:redraw(area, "ui") end
end

-- Pages ------------------------------------------------------------------------------------

--- The sizing of an answer page's width hint (`where` from its head:
--- X-OpenUI-Layout, the bridge's Claude's openui-layout block): S.sizing
--- with its fixed width w (cut to FULL), or nil when it gives no width.
function Answers:widthHint(where)
  if type(where) ~= "table" or type(where.layout) ~= "table" then return nil end
  local size = S.sizing(where.layout, C.view(self.host.cam).w)
  return size.w and size or nil
end

--- The region beside card `from` for an answer `w` layout px wide (a width
--- hint): the first of eink.canvas.place regions (in view first, then the
--- largest) that is that wide, or nil.
function Answers:wideRegion(from, w, bl, view)
  local ok, regions = pcall(P.regions, self:scene(), from, view, { max_w = w, bleed = bl })
  if not ok then return nil end
  for _, r in ipairs(regions) do
    if (r.width_px or 0) >= w then return r end
  end
  return nil
end

--- Where a new card for page `id` goes, and its sizing. An answer goes into
--- the region beside the card that was asked about (D20: its top left on
--- the screen, its width the free space between cards up to FIT_MAX, not
--- cut at the screen's edge); another page to a free place in the view.
--- `hint` (optional, Answers:widthHint): an answer of that fixed width goes
--- into a region beside the card as wide as it, else to the free place
--- nearest that card.
function Answers:placeNew(id, kind, hint)
  local host = self.host
  local scene = self:scene()
  local view = C.view(host.cam)
  local from = host.answer_of[id] or (kind == "answer" and host.asked) or nil
  if from and not S.get(scene, from) then from = nil end
  local wide = hint and hint.w
  local size = wide and hint or { min_w = S.FIT_MIN, max_w = S.FIT_MAX }
  local h0 = 2 * P.LINE_H
  local bl = bleed.card(wide or S.FIT_MAX, h0)
  if from then
    local r
    if wide then r = self:wideRegion(from, wide, bl, view) else r = host.live:region(from) end
    if r and r.inview then
      if not wide then size.max_w = max(S.FIT_MIN, min(S.FIT_MAX, floor(r.width_px or S.FIT_MAX))) end
      local x, y, how = P.resolve(scene, r, { w = wide or size.max_w, h = h0, bleed = bl })
      return { x = x, y = y, size = size, from = from, how = how .. " " .. tostring(r.id) .. " " .. tostring(r.side) }
    end
    -- No region beside it starts on the screen (the user panned away from
    -- it): the free place in the view nearest to it, at full width (no
    -- automatic pan on e-ink, plan §6.2; never narrower to fit the view,
    -- D20), else the region out of view, else the free place nearest it.
    local fc = S.get(scene, from)
    local pw, ph = (wide or S.FIT_MAX) + bl.l + bl.r, h0 + bl.t + bl.b
    local fx, fy, fhow = P.free(scene, pw, ph, fc.pb.x + fc.pb.w / 2, fc.pb.y + fc.pb.h / 2, { view = view })
    local inside = G.inside({ x = fx, y = fy, w = pw, h = ph }, view)
    if inside or not r then
      return { x = fx + bl.l, y = fy + bl.t, size = size, from = from,
        how = fhow .. (inside and " in view, near it" or " near it, out of view") }
    end
    if not wide then size.max_w = max(S.FIT_MIN, min(S.FIT_MAX, floor(r.width_px or S.FIT_MAX))) end
    local x, y, how = P.resolve(scene, r, { w = wide or size.max_w, h = h0, bleed = bl })
    return { x = x, y = y, size = size, from = from, how = how .. " " .. tostring(r.id) .. " " .. tostring(r.side) .. " (out of view)" }
  end
  local x, y, how = P.place(scene, nil, { w = wide or size.max_w, h = h0, bleed = bl }, view)
  return { x = x, y = y, size = size, how = how }
end

--- A page from the bridge (remote.lua, A.deliverPage). `where`: the place
--- and layout an agent asked for (koreader.canvas.tools placeOf); for an
--- answer, only its width counts (placeNew with Answers:widthHint).
function Answers:deliverPage(id, kind, piece, done, where)
  local host = self.host
  local scene = self:scene()
  if piece == nil and not done then
    if self:orphan(id, kind) and not S.get(scene, id) then
      -- A late answer to a card the user deleted: not placed (its pieces find no card).
      self.dropped[id] = true
      host:log("page", id, "dropped: it answers a deleted card")
      return
    end
    host:spinStop()
    local c = S.get(scene, id)
    if c then
      -- A page that comes again (after a cut) starts over in its place, keeping the user's ink.
      c.page.text, c.page.done = "", false
      host.live:close(id)
    else
      local hint = kind == "answer" and self:widthHint(where) or nil
      local spot
      if hint then
        -- The spinner's place was held for a card FIT_MAX wide at most.
        self.held = nil
        spot = self:placeNew(id, kind, hint)
      else
        spot = self:heldPlace(id, kind) or (where and host.tools and host.tools:placeOf(where))
          or self:placeNew(id, kind)
      end
      local why
      c, why = host.store:addCard{ id = id, kind = "claude", answer = kind == "answer", x = spot.x, y = spot.y,
        w = spot.size.w or spot.size.max_w, h = 2 * P.LINE_H, size = spot.size, from = spot.from }
      if not c then
        host:warn("page", id, "cannot go on the canvas:", why)
        return
      end
      if host.tools then host.tools:placed(c, spot) end
      host:log(string.format("page %s (%s) placed at %d,%d (%s)%s", id, tostring(kind), c.x, c.y, spot.how,
        spot.from and (", answers " .. spot.from) or ""))
      if spot.from then
        local fe = host.live.entries[spot.from]
        if fe then fe.region = nil end
        local fc = S.get(scene, spot.from)
        if fc and not fc.page.answered then
          fc.page.answered = true
          host.store:changed(fc.page)
        end
      end
    end
    if kind == "answer" then c.page.answer = true elseif kind == "agent" then c.page.answer = nil end
    S.raise(scene, id)
    self:growing(id)
    host.store:changed(c.page)
    host.live:get(id, true)
    host.live:sync(id)
    host.live:updateReading()
    host:dirtyStatus()
  elseif piece then
    local c = S.get(scene, id)
    if not c or #c.page.text + #piece > doc.LIMITS.text then return end
    c.page.text = c.page.text .. piece
    local s = host.live:get(id)
    if s then s.sheet:push(piece) end
  elseif done == true then
    local c = S.get(scene, id)
    local d = host.store.store.doc
    if not c and self.dropped[id] then
      -- Whole: the tablet has it as far as the bridge is concerned (not sent again).
      self.dropped[id] = nil
      d.have = id
      host.store:changed(nil)
      return
    end
    if c then
      c.page.done = true
      d.have = id
      host.store:changed(c.page)
      local e = host.live:get(id)
      if e then e.sheet:finish() end
      self:grown(id)
    end
    host.live:updateReading()
    host:dirtyStatus()
  else -- cut: the bridge sends the whole page again on the next connection
    local e = host.live.entries[id]
    if e then e.sheet.writing = false end
  end
end

-- Edits ------------------------------------------------------------------------------------

--- An edit from the bridge (remote.lua, A.deliverEdit).
function Answers:deliverEdit(e, piece, done)
  local host = self.host
  local c = S.get(self:scene(), e.target)
  local en = c and host.live:get(e.target)
  local s = en and en.sheet
  if piece == nil and not done then
    host:spinStop()
    self.held = nil
    if s then
      if e.layout then self:resize(c, e.layout) end
      self:growing(e.target)
      c.page.answered = true
      s:beginLive(e)
    end
  elseif piece then
    if s and s.live and s.live.e == e and not e.too_long then s:liveChunk() end
  elseif done == true then
    self:applyEdit(e)
    host.store.store.doc.have = e.id
    host.store:changed(nil)
  else -- cut: it comes again whole
    if s and s.live and s.live.e == e then s:endLive(true) end
  end
end

--- Rethink in place with a width (an edit's X-OpenUI-Layout, `layout`):
--- Claude's answer card c takes that width (S.sizing, cut to FULL) before
--- the new answer streams in, then it and its own answers move off any
--- card they now cover (P.put_down, as a drop). Any other card, or a
--- layout without a width, is left as it is.
function Answers:resize(c, layout)
  local host = self.host
  if not (c.page.answer and c.page.kind == "claude") then return end
  local size = S.sizing(layout, C.view(host.cam).w)
  if not size.w then return end
  local scene = self:scene()
  local before = G.copy(c.pb)
  c.size = size
  S.resize(scene, c.id, size.w, c.h)
  local ids = { c.id }
  for _, k in ipairs(S.linked(scene, c.id)) do ids[#ids + 1] = k end
  local _, _, how = P.put_down(scene, ids, 0, 0, { view = C.view(host.cam) })
  host:cardsMoved(ids)
  host:log(string.format("card %s resized to %d px for its rethink (%s), at %d,%d", c.id, size.w, how, c.x, c.y))
  host:redraw(G.union(before, c.pb), "ui")
end

--- An edit, whole: merged into its card (openui.merge, doc.apply_edit
--- through the sheet), drawn again, and reported with the merged text.
function Answers:applyEdit(e)
  local host = self.host
  local r = host.remote
  if r then r:edited(e.target) end
  local scene = self:scene()
  local c = S.get(scene, e.target)
  local en = c and host.live:get(e.target)
  local s = en and en.sheet
  local function refuse(why)
    if s and s.live and s.live.e == e then s:endLive(true) end
    host:warn("edit", e.id, "of card", e.target, "not applied:", why)
    host.hint = "an edit could not be applied: " .. clip(why)
    host:dirtyStatus()
    if r then r:editRefused(e, c and c.page.kind or "claude", why) end
  end
  if not c or not s then return refuse("the tablet has no such card") end
  local page = c.page
  local merged, why = sheet.merge_edit(page, e)
  if not merged then return refuse(why) end
  local ok, err = pcall(s.applyEdit, s, e, merged)
  if not ok then return refuse("applying it failed: " .. tostring(err)) end
  doc.claude_page(page, e.kind)
  host.store:changed(page)
  host.live:sync(e.target)
  self:grown(e.target)
  host:log("edit", e.id, "applied to card", page.id, #merged, "bytes")
  host.hint = "Claude wrote on a card"
  host:dirtyStatus()
  if r then
    -- A page report like every other of the canvas (koreader.remote reportBody: the card's box and marks too).
    local body = r:reportBody(page, { edit = true }, host:cardPNG(page.id))
    body.edit, body.text = e.id, merged
    r:send("/kobo/page", body, 3)
  end
  host.live:updateReading()
end

return M
