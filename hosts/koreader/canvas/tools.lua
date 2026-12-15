--[[
Claude's tools on the canvas (phase P6): the canvas ops of the bridge
(bridge/src/kobo.ts "The canvas": marks, move, view, pan, and the
requests clear and remove that the user confirms), the ink map and
set-of-mark image that go with a canvas ask, the place and layout an agent
asks for a new card, and the eraser over Claude's marks (D18). The marks
themselves (parsing, geometry, drawing, ids) are eink.canvas.marks; the card
bitmap draws them (koreader.canvas.card, page.marks).

    local tools = require("koreader.canvas.tools")
    local t = tools.new{ host = app }
    t:deliverOp(op, piece, done)   -- koreader.remote A.deliverOp
    t:sendOp(op, body)             -- an op's outcome when it is about no card (POST /kobo/op)
    t:askExtra(id, report)         -- koreader.asker A:askExtra: inkmap + somPng
    t:reportExtra(page, body)      -- koreader.remote A.reportExtra: card box + marks
    t:placeOf(where)               -- a new card's spot for X-OpenUI-Place/-Layout, or nil
    t:placed(c, spot)              -- turns the new card by the spot's tilt hint (kept
                                   -- on its page too)
    t:eraseAt(id, x, y)            -- the eraser at card-local x, y: true when it took a mark
    t:hookPen(pen)                 -- the app's pen: an eraser stroke that starts on a
                                   -- mark takes marks only; marks whose ink an eraser
                                   -- stroke rubbed out go when it lifts
    t:tookMarks()                  -- whether the eraser stroke under way takes marks
                                   -- (until its lift: the app's eraser frames)
    t:forget(set)                  -- cards (set of ids) were deleted: their maps and ops go
    t:cleared()                    -- the canvas was cleared: every map and op goes

The ink map an ask sent is kept per card (maps), so an id in Claude's reply
means what Claude saw; a new map keeps the ids of words whose strokes stay
(eink.inkmap prev).

Requests (user, 14 Dec): Claude may ask to clear the canvas or to delete
its own answer cards (eink.canvas.remove claude), never the user's writing.
The app asks in the same hand-drawn banner as the header's Clear and the
delete mark (host askClear, askDelete); only the user's tap does it, and
the banner goes by itself after the op's `wait` seconds. The outcome goes to
the bridge as POST /kobo/op: choice "cleared", "removed", "kept", "timeout"
or "refused", with the cards removed and those refused and why.

Pan (pan_view, demo 14 Dec): an agent moves the user's view, never a card:
it centres a card or a canvas point, or moves the view by dx, dy canvas
px, with the camera's clamp of a finger pan; "glide" (the default) takes a
few A2 pan frames (koreader.canvas.viewer panTo), then the usual settle.
Refused while a finger or the pen is down, a card is carried or a
question is up. The outcome goes as POST /kobo/op: "view" (the canvas rect
shown now), or "error"; both when the user stopped the glide.

Rules (plan §15, D18): marks never touch the user's ink (they are a list on
the page, drawn over the ink); a note goes in free space, never on the
writing (eink.canvas.marks place_note); an eraser stroke that starts on a
mark takes marks, not the ink under them; a mark whose ink is all gone is
dropped.

`host` is the canvas app (koreader.canvas.app): store, cam, cache, live,
viewer, remote, pen, target, and cardChanged(id, kind), cardPNG(id),
cardsMoved(ids), redraw(rect, kind), askClear(o), askDelete(ids, why, o),
log(...).
]]

local openui = require("openui")
local G = require("eink.canvas.geom")
local C = require("eink.canvas.camera")
local S = require("eink.canvas.scene")
local P = require("eink.canvas.place")
local RM = require("eink.canvas.remove")
local marks = require("eink.canvas.marks")
local inkmap = require("eink.inkmap")
local paint = require("koreader.paint")
local kpen = require("koreader.pen")
local card = require("koreader.canvas.card")
local render = require("koreader.canvas.render")
local remote = require("koreader.remote")
local doc = require("koreader.doc")
local bleed = require("eink.bleed")

local json, js = openui.json, openui.js
local floor, ceil, max, min = math.floor, math.ceil, math.max, math.min

local M = {}

M.CAN = "marks,move,view,place,clear,remove,pan" -- what the canvas takes beyond pages and edits (kobo.ts listenCan)
M.SOM_SCALE = 0.6        -- the ids' type size on a set-of-mark image (role data: about 23 px)
M.SOM_ROLE = "data"
M.VIEW_MAX = 4000        -- px: the largest canvas rect a view draws, each way
M.VIEW_PAD = 40          -- px round a card a view of one card shows
M.ASK_WAIT = 60          -- s: a request's banner goes by itself (no answer) when its op names no `wait`
M.ASK_WAIT_MAX = 300     -- s: the longest `wait` an op may name
M.BUSY = "the tablet is asking the user something else; try again once they answered"
M.PAN_REFUSED = {
  finger = "the user's finger is on the screen",
  pen = "the user's pen is down",
  carry = "the user has a card picked up (carried)",
  ask = "the tablet is asking the user something; try again once they answered",
  what = "give card, both x and y, or dx and dy",
  number = string.format("x, y, dx and dy must be numbers of canvas px within %g either way", G.MAX_COORD),
}

local Tools = {}
Tools.__index = Tools

function M.new(opts)
  local self = setmetatable({}, Tools)
  self.host = opts.host
  self.maps = {}    -- card id -> the ink map its ids came from (the last ask or view)
  self.applied = {} -- op id -> { card =, n = lines of it done } (an op that comes again after a cut)
  self.stroke = nil -- the eraser stroke under way: nil, "marks" or "ink" (hookPen)
  return self
end

function Tools:forget(set)
  for id in pairs(set) do self.maps[id] = nil end
  for k, a in pairs(self.applied) do
    if set[a.card] then self.applied[k] = nil end
  end
end

function Tools:cleared()
  self.maps, self.applied = {}, {}
end

function Tools:tookMarks() return self.stroke == "marks" end

function Tools:scene() return self.host.store.scene end

-- fn(...) at a paint scale (koreader.paint scales type by paint.scale); nil when it raises.
local function with_scale(scale, fn, ...)
  local ok, a, b = pcall(paint.with_scale, scale, fn, ...)
  if ok then return a, b end
  return nil
end

local function measure_at(scale, role)
  return function(s) return with_scale(scale, paint.text_width, s, role) or #s * 20 end
end

-- Ink maps -----------------------------------------------------------------------------------

--- The free ink of card id as it is now (its live sheet stashed first).
function Tools:ink(id)
  local c = S.get(self:scene(), id)
  if not c then return nil end
  local s = self.host.live:sheetOf(id)
  if s then s:stash() end
  return type(c.page.ink) == "table" and c.page.ink or {}
end

--- A fresh ink map of card id, keeping the ids of the last one (eink.inkmap
--- prev), and kept as the map its ids mean. Nil when the card has no ink.
function Tools:mapNow(id)
  local strokes = self:ink(id)
  if not strokes or #strokes == 0 then return nil end
  local map = inkmap.build(strokes, { prev = self.maps[id] })
  self.maps[id] = map
  return map
end

-- Set-of-mark ids as paint items (grey, small) at card-local label rects, offset by dx, dy.
local function label_items(labels, dx, dy)
  local items = {}
  for _, l in ipairs(labels) do
    items[#items + 1] = { x = l.x + dx, y = l.y + dy, w = l.w, h = l.h,
      ops = { { op = "text", text = l.id, x = l.x + dx, y = l.y + dy, role = M.SOM_ROLE, color = "grey" } } }
  end
  return items
end

local function som_labels(map)
  return marks.som_labels(map, { measure = measure_at(M.SOM_SCALE, M.SOM_ROLE),
    height = with_scale(M.SOM_SCALE, paint.line_height, M.SOM_ROLE) or 24 })
end

local function draw_labels(bb, items) with_scale(M.SOM_SCALE, paint.draw, bb, 0, 0, items) end

--- Card id's bitmap with its word ids (set-of-mark, plan §15) as base64 PNG,
--- or nil and why. The image grows to hold ids that sit outside the card.
function Tools:somPNG(id, map)
  local c = S.get(self:scene(), id)
  if not c then return nil, "no such card" end
  local bmp = self.host.cache:get(c) or self.host.cache:render(c)
  if not bmp then return nil, "the card could not be drawn" end
  local pr = G.paint_rect(c)
  local labels = som_labels(map)
  local all = { x = floor(pr.x), y = floor(pr.y), w = bmp:getWidth(), h = bmp:getHeight() }
  for _, l in ipairs(labels) do all = G.union(all, l) end
  local bx, by = floor(pr.x) - all.x, floor(pr.y) - all.y
  return kpen.pagePNG(ceil(all.w), ceil(all.h), function(bb)
    bb:blitFrom(bmp, bx, by, 0, 0, bmp:getWidth(), bmp:getHeight())
    draw_labels(bb, label_items(labels, -all.x, -all.y))
  end)
end

--- A canvas ask about card id (koreader.asker): the card's ink map and its
--- set-of-mark image go with it, and marks whose ink is gone are dropped.
function Tools:askExtra(id, report)
  local c = S.get(self:scene(), id)
  if c and self:dropOrphans(id) > 0 then
    -- Saved, and drawn again (a new rev) before the images below are made.
    self.host.store:changed(c.page)
    self.host.live:sync(id)
  end
  local map = self:mapNow(id)
  if not map or #map.words == 0 then return end
  report.inkmap = marks.map_list(map)
  local png, why = self:somPNG(id, map)
  if png then report.somPng = png else self.host:log("no set-of-mark image of card", id, why) end
end

--- Page reports from the canvas carry the card's box and Claude's marks.
function Tools:reportExtra(page, body)
  local c = page and S.get(self:scene(), page.id)
  if not c then return end
  body.card = G.copy(c.pb)
  if type(page.marks) == "table" then body.marks = marks.report(page.marks) end
end

-- Marks ----------------------------------------------------------------------------------------

-- The card-local rects a note keeps clear of: the writing and the card's parts.
local function blocked(self, id, map)
  local out = {}
  for _, W in ipairs(map and map.words or {}) do out[#out + 1] = W.box end
  local s = self.host.live:sheetOf(id)
  for _, it in ipairs(s and s.view and s.view.items or {}) do
    if type(it.w) == "number" and type(it.h) == "number" then out[#out + 1] = { x = it.x, y = it.y, w = it.w, h = it.h } end
  end
  return out
end

--- One wire-format line on card id: a mark drawn, or marks removed. Returns
--- true, or nil and why.
function Tools:markLine(id, line)
  local c = S.get(self:scene(), id)
  if not c then return nil, "no such card" end
  local spec, why = marks.parse_line(line)
  if not spec then return nil, why end
  local page = c.page
  page.marks = type(page.marks) == "table" and page.marks or {}
  if spec.remove or spec.clear then
    local n = marks.remove(page.marks, spec.clear and { "*" } or spec.remove)
    self.host:log("marks removed on card", id, n)
    return true
  end
  local map = self.maps[id] or self:mapNow(id)
  local mark, err = marks.resolve(spec, map)
  if not mark then return nil, err end
  if mark.kind == "note" then
    marks.place_note(mark, { measure = measure_at(card.SCALE, marks.NOTE.role),
      line_height = with_scale(card.SCALE, paint.line_height, marks.NOTE.role) or 60,
      scene = self:scene(), card = c, blocked = blocked(self, id, map), view = C.view(self.host.cam) })
  end
  local added, aerr = marks.add(page.marks, mark, id)
  if not added then return nil, aerr end
  self.host:log(string.format("mark %s %s on card %s %s", added.id, added.kind, id, added.target or ""))
  return true
end

--- Removes the marks of card id whose ink is all gone (plan §15). Returns how many went.
function Tools:dropOrphans(id)
  local c = S.get(self:scene(), id)
  local list = c and c.page.marks
  if type(list) ~= "table" or #list == 0 then return 0 end
  local strokes = self:ink(id)
  local gone = marks.orphans(list, inkmap.build(strokes or {}))
  if #gone == 0 then return 0 end
  local n = marks.remove(list, gone)
  self.host:log("marks dropped on card", id, "(their ink is gone):", table.concat(gone, ","))
  return n
end

--- The eraser at card-local x, y of card id (D18): Claude's marks there go
--- first, and the ink under them stays. True when it took a mark.
function Tools:eraseAt(id, x, y)
  local c = id and S.get(self:scene(), id)
  local list = c and c.page.marks
  if type(list) ~= "table" or #list == 0 then return false end
  local ids = marks.hit(list, x, y)
  if #ids == 0 then return false end
  marks.remove(list, ids)
  self.host:log("eraser removed mark", table.concat(ids, ","), "on card", id)
  self.host:cardChanged(id, "mark-removed")
  return true
end

--- The app's pen (koreader.pen): on a card, an eraser stroke that starts
--- on one of Claude's marks takes marks only, the ones it passes over, and
--- leaves the ink (D18: the user removes Claude's marks; plan §15: marks
--- are hit before the ink). Any other eraser stroke rubs out ink as before,
--- and when it lifts, marks whose ink it rubbed out go (their target is gone).
function Tools:hookPen(pen)
  local erase, up = pen.eraseAt, pen.penUp
  local function on_card()
    local t = self.host.target
    if t ~= nil and t ~= "canvas" and t ~= "chrome" then return t end
  end
  -- self.stroke: what this eraser stroke takes, from its first point.
  pen.eraseAt = function(p, x, y)
    local t = on_card()
    if self.stroke == nil then self.stroke = (t and self:eraseAt(t, x, y)) and "marks" or "ink" end
    if self.stroke == "marks" then
      if t then self:eraseAt(t, x, y) end
      return
    end
    return erase(p, x, y)
  end
  pen.penUp = function(p, ...)
    local was, took, t = p.down, self.stroke, on_card()
    self.stroke = nil
    up(p, ...)
    if was == "erase" and took == "ink" and t and self:dropOrphans(t) > 0 then self.host:cardChanged(t, "mark-removed") end
  end
end

-- Ops ----------------------------------------------------------------------------------------

local body_of = remote.object

-- A page report for an op (POST /kobo/page), sent at once.
local function report_op(self, id, change, op, extra)
  local host = self.host
  local r = host.remote
  local c = id and S.get(self:scene(), id)
  if not r then return end
  if not c then
    -- The card is gone: the outcome still goes, so the tool returns.
    r:send("/kobo/page", { page = id or "", change = change, op = op.id, opError = "no such card on the canvas" }, 1)
    return
  end
  local png = host:cardPNG(id)
  local body = r:reportBody(c.page, { [change] = true }, png)
  body.op = op.id
  for k, v in pairs(extra or {}) do body[k] = v end
  r:send("/kobo/page", body, 1)
end

-- The complete lines of op's body not done yet (all of them when `all`).
local function new_lines(self, op, all)
  local text = op.text or ""
  local a = self.applied[op.id]
  local done = a and a.n or 0
  local lines, n = {}, 0
  for line, nl in text:gmatch("([^\n]*)(\n?)") do
    if nl == "" and not all then break end
    if line == "" and nl == "" then break end
    n = n + 1
    if n > done then lines[#lines + 1] = line end
  end
  -- The start of an op that comes again has no text yet.
  self.applied[op.id] = { card = op.card, n = max(n, done) }
  return lines
end

--- A canvas op from the bridge (koreader.remote A.deliverOp).
function Tools:deliverOp(op, piece, done)
  if done == "cut" then return end -- it comes again whole; lines done stay done (applied)
  if op.op == "marks" then
    op.errors = op.errors or {}
    local any = false
    for _, line in ipairs(new_lines(self, op, done == true)) do
      local ok, why = self:markLine(op.card, line)
      if ok then any = true elseif why then op.errors[#op.errors + 1] = why .. ": " .. line:sub(1, 120) end
    end
    if any then self.host:cardChanged(op.card, nil) end
    if done == true then
      self.applied[op.id] = nil
      -- Claude's marks on the asked card are (part of) its answer: no longer "writing an edit".
      if self.host.remote then self.host.remote:edited(op.card) end
      local c = S.get(self:scene(), op.card)
      report_op(self, op.card, "marked", op, { marks = marks.report(c and c.page.marks or {}),
        errors = js.array(op.errors) })
    end
    return
  end
  if done ~= true then return end
  local request = op.op == "clear" or op.op == "remove"
  if op.too_long then
    local why = "the op's body is too long"
    if op.op == "view" then self:sendView(op, { error = why })
    elseif op.op == "move" then report_op(self, op.card, "moved", op, { opError = why })
    else self:sendOp(op, { error = why }) end
  elseif op.op == "move" then
    self:move(op)
  elseif op.op == "view" then
    self:view(op)
  elseif op.op == "pan" then
    self:pan(op)
  elseif request then
    self:request(op)
  else
    self:sendOp(op, { error = "the tablet does not know the op " .. tostring(op.op):sub(1, 40) })
  end
end

--- The outcome of an op that is about no card (a request, an unknown op): POST /kobo/op.
function Tools:sendOp(op, body)
  body.op = op.id
  if self.host.remote then self.host.remote:send("/kobo/op", body, 1) end
end

-- The refused cards as the bridge reads them.
local function refusals(list)
  local out = js.array({})
  for i, r in ipairs(list or {}) do out[i] = { id = r.id, why = r.why } end
  return out
end

--- clear, remove: Claude asks; the user decides in the banner (host askClear,
--- askDelete, as the header's Clear and the delete mark). remove takes only
--- Claude's own answers (RM.claude: never the user's writing, nor a card
--- they wrote on); the rest are refused, with why.
function Tools:request(op)
  local host = self.host
  local b = body_of(op.text) or {}
  local wait = max(1, min(M.ASK_WAIT_MAX, G.num(b.wait) or M.ASK_WAIT))
  if op.op == "clear" then
    local asked = host:askClear{ wait = wait, by = "claude", done = function(choice, why)
      self:sendOp(op, { choice = choice, error = why })
    end }
    if not asked then self:sendOp(op, { error = M.BUSY }) end
    return
  end
  local ids = {}
  for _, id in ipairs(type(b.cards) == "table" and b.cards or {}) do
    if type(id) == "string" then ids[#ids + 1] = id end
  end
  local plan = RM.claude(self:scene(), ids, function(c) return doc.has_ink(c.page) end)
  host:log("Claude asks to delete", table.concat(ids, ","), "; may:", table.concat(plan.asked, ","),
    #plan.refused > 0 and ("; refused " .. #plan.refused) or "")
  local refused = refusals(plan.refused)
  if #plan.asked == 0 then
    return self:sendOp(op, { choice = "refused", refused = refused })
  end
  local asked = host:askDelete(plan.asked, "claude", { wait = wait, done = function(choice, gone)
    self:sendOp(op, { choice = choice, removed = gone and js.array(gone) or nil, refused = refused })
  end })
  if not asked then self:sendOp(op, { error = M.BUSY, refused = refused }) end
end

-- A P.place spec for a place from the bridge ({ beside, side } | { x, y } | { region }).
local function place_spec(p)
  if type(p) ~= "table" then return nil end
  if type(p.beside) == "string" then return { anchor = p.beside, side = p.side } end
  if type(p.region) == "table" then return { region = { box = G.check(p.region) } } end
  if type(p.x) == "number" and type(p.y) == "number" then return { x = p.x, y = p.y } end
  return nil
end

--- move: card op.card, and the cards that answer it (D15), to the place the
--- body names, then off any card they cover and on top (P.put_down, the
--- user's drop too); saved, their answer regions found again (host cardsMoved).
function Tools:move(op)
  local host = self.host
  local scene = self:scene()
  local id = op.card
  local c = id and S.get(scene, id)
  local b = body_of(op.text)
  if not c or not b then
    return report_op(self, id, "moved", op, { opError = not c and "no such card" or "the move is not a JSON object" })
  end
  if host.viewer and host.viewer.drag then
    for _, d in ipairs(host.viewer.drag.ids or {}) do
      if d == id then return report_op(self, id, "moved", op, { opError = "the user is moving that card" }) end
    end
  end
  local ids = { id }
  for _, l in ipairs(S.linked(scene, id)) do ids[#ids + 1] = l end
  local skip = {}
  for _, k in ipairs(ids) do skip[k] = true end
  local spec = place_spec(b)
  if not spec and (type(b.dx) == "number" or type(b.dy) == "number") then
    spec = { x = c.x + (tonumber(b.dx) or 0), y = c.y + (tonumber(b.dy) or 0) }
  end
  if not spec then return report_op(self, id, "moved", op, { opError = "give dx, dy, x, y or beside" }) end
  local before
  for _, k in ipairs(ids) do before = G.union(before, S.get(scene, k).pb) end
  local x, y, how = P.place(scene, spec, c, C.view(host.cam), { skip = skip })
  P.put_down(scene, ids, floor(x - c.x + 0.5), floor(y - c.y + 0.5), { view = C.view(host.cam) })
  local after
  for _, k in ipairs(ids) do after = G.union(after, S.get(scene, k).pb) end
  host:cardsMoved(ids)
  host:log(string.format("moved card %s to %d,%d (%s, %d linked)", id, c.x, c.y, tostring(how), #ids - 1))
  host:redraw(G.union(before, after), "ui")
  report_op(self, id, "moved", op, { card = G.copy(c.pb) })
end

-- Why the user's view may not move now (pan), or nil.
local function pan_busy(host)
  local v = host.viewer
  if host.chrome and host.chrome.question then return M.PAN_REFUSED.ask end
  if v.gs.finger ~= nil then return M.PAN_REFUSED.finger end
  if (host.pen and host.pen.down) or v.gs.pen ~= nil then return M.PAN_REFUSED.pen end
  if v:carrying() then return M.PAN_REFUSED.carry end
  return nil
end

--- pan: the user's view (never a card) to a card, a canvas point or by
--- dx, dy canvas px, clamped as a finger pan; gliding unless glide is false.
function Tools:pan(op)
  local host = self.host
  if not host.viewer then return self:sendOp(op, { error = "the canvas is not open" }) end
  local b = body_of(op.text) or {}
  local why = pan_busy(host)
  if why then return self:sendOp(op, { error = why }) end
  local n = {}
  for _, k in ipairs({ "x", "y", "dx", "dy" }) do
    if b[k] ~= nil then
      n[k] = G.num(b[k])
      if not n[k] then return self:sendOp(op, { error = M.PAN_REFUSED.number }) end
    end
  end
  local cam = C.new(host.cam)
  local what
  if type(b.card) == "string" then
    local c = S.get(self:scene(), b.card)
    if not c then return self:sendOp(op, { error = "no such card on the canvas" }) end
    C.look_at(cam, c.pb)
    what = "card " .. c.id
  elseif n.x and n.y then
    C.look_at(cam, { x = n.x, y = n.y, w = 0, h = 0 })
    what = string.format("point %d,%d", n.x, n.y)
  elseif n.dx or n.dy then
    local dx, dy = n.dx or 0, n.dy or 0
    C.pan(cam, -dx * cam.scale, -dy * cam.scale)
    what = string.format("by %d,%d", dx, dy)
  else
    return self:sendOp(op, { error = M.PAN_REFUSED.what })
  end
  local frames = b.glide == false and 1 or require("koreader.canvas.viewer").GLIDE_FRAMES
  host.viewer:panTo(cam.x, cam.y, frames, function(now, stopped)
    local v = C.view(now)
    local shown = { x = floor(v.x), y = floor(v.y), w = ceil(v.w), h = ceil(v.h) }
    host:log(string.format("panned the view to %d,%d %dx%d (%s, %s)%s", shown.x, shown.y, shown.w, shown.h, what,
      frames > 1 and "glide" or "jump", stopped and ("; stopped: " .. stopped) or ""))
    self:sendOp(op, { view = shown, error = stopped })
  end)
end

--- The canvas rect a view op shows: the user's view, a card with a margin,
--- or a region, at most VIEW_MAX each way.
function Tools:viewRect(b)
  local r
  if type(b) == "table" and type(b.card) == "string" then
    local c = S.get(self:scene(), b.card)
    if c then r = G.inflate(c.pb, M.VIEW_PAD, M.VIEW_PAD, M.VIEW_PAD, M.VIEW_PAD) end
  elseif type(b) == "table" and type(b.region) == "table" then
    r = G.check(b.region)
  end
  r = r or C.view(self.host.cam)
  return { x = floor(r.x), y = floor(r.y), w = max(1, min(M.VIEW_MAX, ceil(r.w))), h = max(1, min(M.VIEW_MAX, ceil(r.h))) }
end

--- view: the canvas rect as drawn (koreader.canvas.render, as the screen),
--- clean and with card and word ids, and its cards (POST /kobo/view).
function Tools:view(op)
  local host = self.host
  local scene = self:scene()
  local rect = self:viewRect(body_of(op.text))
  local cards = S.query(scene, rect)
  for _, c in ipairs(cards) do
    if not host.cache:get(c) then host.cache:render(c) end
  end
  local Blitbuffer = require("ffi/blitbuffer")
  local v = render.new{ BB = Blitbuffer, type = Blitbuffer.TYPE_BB8, scene = scene, cache = host.cache }
  local cam = { x = rect.x, y = rect.y, scale = 1, w = rect.w, h = rect.h, ox = 0, oy = 0 }
  local ok, err = pcall(v.full, v, cam)
  if not ok then
    v:free()
    return self:sendView(op, { error = "the view could not be drawn: " .. tostring(err) })
  end
  local list, labels = js.array({}), {}
  for _, c in ipairs(cards) do
    local entry = { id = c.id, number = S.z(scene, c.id), box = G.copy(c.pb), kind = c.page.kind, from = c.from }
    local map = self:mapNow(c.id)
    if map and #map.words > 0 then
      entry.words = marks.map_list(map)
      for _, it in ipairs(label_items(som_labels(map), c.x - rect.x, c.y - rect.y)) do labels[#labels + 1] = it end
    end
    if type(c.page.marks) == "table" and #c.page.marks > 0 then entry.marks = marks.report(c.page.marks) end
    list[#list + 1] = entry
    -- The card's own id at its top left.
    labels[#labels + 1] = { x = c.pb.x - rect.x, y = c.pb.y - rect.y, ops = { { op = "text", text = c.id,
      x = c.pb.x - rect.x + 4, y = c.pb.y - rect.y + 2, role = M.SOM_ROLE, color = "grey" } } }
  end
  local function blit(bb) bb:blitFrom(v.bb, 0, 0, 0, 0, rect.w, rect.h) end
  local png, perr = kpen.pagePNG(rect.w, rect.h, blit)
  local som, serr = kpen.pagePNG(rect.w, rect.h, function(bb)
    blit(bb)
    draw_labels(bb, labels)
  end)
  v:free()
  local side = max(rect.w, rect.h)
  self:sendView(op, { view = rect, png = png, somPng = som, cards = list,
    scale = side > kpen.PAGE_PNG_MAX_SIDE and side / kpen.PAGE_PNG_MAX_SIDE or 1,
    error = (not png and not som) and tostring(perr or serr) or nil })
  host:log(string.format("view %d,%d %dx%d: %d cards", rect.x, rect.y, rect.w, rect.h, #list))
end

function Tools:sendView(op, body)
  body.op = op.id
  if self.host.remote then self.host.remote:send("/kobo/view", body, 1) end
end

-- New cards ----------------------------------------------------------------------------------

--- The spot of a new card from X-OpenUI-Place and X-OpenUI-Layout (where =
--- { place, layout }, koreader.remote where): { x, y, size, rot_hint, how },
--- or nil when they name nothing usable (the app's own placing then).
function Tools:placeOf(where)
  if type(where) ~= "table" then return nil end
  local host = self.host
  local size, rot = S.sizing(where.layout, C.view(host.cam).w)
  local spec = place_spec(where.place)
  if not spec and not where.layout then return nil end
  local w, h = size.w or size.max_w, 2 * P.LINE_H
  local x, y, how = P.place(self:scene(), spec, { w = w, h = h, bleed = bleed.card(w, h) }, C.view(host.cam))
  return { x = x, y = y, size = size, rot_hint = rot, how = "agent " .. tostring(how) }
end

--- A card placed at spot (placeOf): it turns by the spot's tilt hint (plan
--- §19: Claude sets the angle with X-OpenUI-Layout "rotate", at most
--- LIMITS.rot_hint either way), which its page keeps too.
function Tools:placed(c, spot)
  local rot = c and spot and G.num(spot.rot_hint)
  if not rot then return end
  local L = S.LIMITS.rot_hint
  rot = max(-L, min(L, rot))
  c.page.rot_hint = rot
  S.rotate(self:scene(), c.id, rot)
end

return M
