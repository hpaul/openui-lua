--[[
One OpenUI program on screen: a page of the paper app (and later a card
of the canvas). It owns the program's session, its layout, the hand marks
of pressed buttons, the streaming batcher and the pen scribble at the
writing point, and it applies what the pen means to the session.

    local sheet = require("koreader.sheet")
    local s = sheet.new{
      library = lib,          -- openui.library
      scale = 1.2,            -- type size
      space = 0.85,           -- spacing
      x = 48, top = 191,      -- where the program starts, in the widget
      width = 1168,           -- layout width
      bottom = 1520,          -- the lowest y the program may use (the page's end)
      pen = kpen_instance,    -- hosts/koreader/pen.lua: its ink is drawn with the sheet
      record = page,          -- the document page record (hosts/koreader/doc.lua), or nil
      surface = S,            -- the host's callbacks, below
      log = function(...) end,
      writing_sign = false,   -- optional: no pen scribble while Claude writes the
                              -- page (the canvas shows its waiting dots instead)
      place = function(s, root) end, -- optional: sets s.x, s.top, s.width and
                              -- s.fit before each layout (a canvas card: its
                              -- padding depends on the root, its width on the
                              -- content, env.fit = s.fit = { min =, max = })
    }

S, the host's callback table. A sheet never calls UIManager:setDirty
itself, so the paper app and the canvas map its refreshes their own way:
  S.refresh(mode, rect)  a region changed (rect nil: the whole widget)
  S.status()             the status line changed
  S.save(record)         the record changed: save it (no report)
  S.event(kind, data)    "action" ev       an OpenUI action (session or follow-up)
                         "changed" kind    the user changed the page (save and report)
                         "wrote" {strokes} new free ink was kept (auto-answer; the
                                           group's strokes, as kept, for the underline)
                         "gesture" {a, g}  every decided pen gesture
                         "tap" {x =, y =}  a pen tap that hits no item
                         "reading"         the reading sign may need to change
  S.may_press()          false: a press must not go out now
  S.modal()              true while a question covers the sheet (the pen keeps no ink)
  S.relayout(sheet)      optional: the sheet was laid out again (a canvas card may grow)
  S.turned(sheet)        optional: a tab, slide or fold was turned (turnPage) and the
                         sheet laid out again; the host draws it (without: the sheet
                         refreshes its whole area)

Timers: s:after(seconds, fn) runs fn unless the sheet was closed
(s:close()) before then. Coordinates are the widget's.
]]

local openui = require("openui")
local T = require("eink.tokens")
local hand = require("eink.hand")
local draw = require("eink.draw")
local G = require("eink.canvas.geom")
local layout = require("eink.layout")
local batcher = require("eink.batcher")
local paint = require("koreader.paint")
local doc = require("koreader.doc")
local paper = require("koreader.paper")

local UIManager = require("ui/uimanager")
local time = require("ui/time")

local floor, min, max = math.floor, math.min, math.max

local M = {}

--- A field's value once it is written by hand, for now.
M.HANDWRITING = "(handwriting)"

local function now() return time.to_s(time.monotonic()) end
M.now = now


local Sheet = {}
Sheet.__index = Sheet

function M.new(opts)
  local self = setmetatable({}, Sheet)
  self.S = opts.surface or {}
  self.library = opts.library
  self.scale, self.space = opts.scale or 1, opts.space or 1
  self.x, self.top, self.width, self.bottom = opts.x, opts.top, opts.width, opts.bottom
  self.pen = opts.pen
  self.place = opts.place
  self.writing_sign = opts.writing_sign ~= false
  self.log = opts.log or function() end
  self.program = ""
  self.selected = {}
  self.marks = {} -- hand marks on pressed buttons, drawn over the page
  self.record, self.unmapped = nil, {}
  self.session = openui.session{
    library = opts.library,
    on_action = function(ev) self:event("action", ev) end,
    on_error = function(list)
      for _, e in ipairs(list) do self.log("openui error", e.code, e.statementId, e.message) end
    end,
    state = opts.record and opts.record.state or nil,
  }
  self.batch = batcher.new{ interval = T.batch.interval }
  self.view = { items = {}, boxes = {}, skipped = {}, bottom = self.top }
  self.pos = 0
  self.writing = false
  self.pen_step = 0
  self.pen_rect = nil
  self.pen_ticking = false
  self.reading, self.answer_y = false, nil -- the reading sign (setReading)
  self.live = nil -- an edit of this page drawn while it streams (beginLive)
  self.counts = { batches = 0, pen = 0, full = 0 }
  self.t0 = now()
  return self
end

-- Host plumbing ------------------------------------------------------------------------

function Sheet:refresh(mode, rect) if self.S.refresh then self.S.refresh(mode, rect) end end
function Sheet:status() if self.S.status then self.S.status() end end
function Sheet:save(record) if self.S.save then self.S.save(record) end end
function Sheet:event(kind, data) if self.S.event then return self.S.event(kind, data) end end

--- Stops the sheet's timers (the host shows another page, or closes).
function Sheet:close() self.closed = true end

function Sheet:after(seconds, fn)
  UIManager:scheduleIn(seconds, function()
    if self.closed then return end
    fn()
  end)
end

-- Layout -----------------------------------------------------------------------------------

--- Lays out the session's tree at the sheet's size.
function Sheet:build()
  if self.place then self.place(self, self.session:root()) end
  local env = paint.env(self.x, self.top, self.width)
  env.fit = self.fit
  env.scale = self.space
  env.whole = true
  env.selected = self.selected
  local cur = self.record
  -- The page id picks the page's prose hand (eink.layout, plan §16).
  env.card = cur and type(cur.id) == "string" and cur.id or nil
  -- Parts an edit added start under the user's ink (doc.apply_edit, layout "Below").
  if cur and cur.below and #cur.below > 0 then env.below = doc.below_ids(self.session:root(), cur.below) end
  -- An edit drawn while it streams: its new parts, and the names it still owes, start under the user's ink too.
  local L = self.live
  if L and L.y and self.session:root() then
    env.below = env.below or {}
    local stack = { self.session:root() }
    while #stack > 0 do
      local n = table.remove(stack)
      if not L.ids0[n.id] and (n.parent == nil or L.ids0[n.parent.id]) then
        env.below[n.id] = max(env.below[n.id] or 0, L.y)
      end
      for _, a in ipairs(n.awaiting or {}) do env.below["await:" .. a.name] = L.y end
      for _, c in ipairs(n.children) do stack[#stack + 1] = c end
    end
  end
  local page = paint.with_scale(self.scale, layout.build, self.session:root(), env)
  -- A document page hides its removed components in place: no reflow.
  if cur and #cur.removed > 0 then
    local hidden = doc.hidden(self.session:root(), cur.removed)
    if next(hidden) then
      local items = {}
      for _, item in ipairs(page.items) do
        if not hidden[item.id] then items[#items + 1] = item end
      end
      page.items = items
      for id in pairs(hidden) do page.boxes[id] = nil end
    end
  end
  -- A field written by hand shows the ink, not its stand-in value.
  for _, item in ipairs(page.items) do
    if item.tap == "write" and self.pen:hasInk(item.id) then
      local kept = {}
      for _, op in ipairs(item.ops) do
        if not (op.op == "text" and op.text == M.HANDWRITING) then kept[#kept + 1] = op end
      end
      item.ops = kept
    end
  end
  return page
end

--- A text line's height as drawn on this sheet (for eink.pen's ctx).
function Sheet:lineHeight(role)
  local ok, h = pcall(paint.with_scale, self.scale, paint.line_height, role)
  return ok and h or nil
end

--- The gap between the user's lowest ink and an answer under it (the sheet's own spacing).
function Sheet:inkGap() return floor(T.space.l * self.space + 0.5) end

-- The document page ---------------------------------------------------------------------

--- Draws document page `record` into the new sheet: its text, its ink, its
--- removed parts and pressed buttons. `streaming`: its text still comes.
function Sheet:open(record, streaming)
  self.record = record
  if not record then return end
  -- The pages and folds shown are the record's (turnPage keeps them there).
  self.selected = type(record.selected) == "table" and record.selected or {}
  self.program, self.pos = record.text, #record.text
  if record.text ~= "" then self.batch:add(self.session:update(record.text, streaming)) end
  -- Field ink by path; a field not there (yet) keeps its ink for later.
  self:mapInk()
  self.writing = streaming
  if streaming then
    self:startPenTick()
  elseif record.text ~= "" then
    self:flush()
  else
    self.view = self:build()
  end
  self:restoreMarks()
end

--- Gives the pen the record's ink: free strokes, and field ink by node id
--- (paths that have no node now wait in `unmapped`).
function Sheet:mapInk()
  local record = self.record
  local root, fields = self.session:root(), {}
  self.unmapped = {}
  for path, f in pairs(record.fields) do
    local node = doc.node_at(root, path)
    if node then fields[node.id] = f else self.unmapped[path] = f end
  end
  self.pen:setInk(record.ink, fields)
end

--- Puts the sheet's ink and form state into its record.
function Sheet:stash()
  local page = self.record
  if not page then return end
  local free = {}
  for i, st in ipairs(self.pen:freeInk()) do free[i] = st end
  page.ink = free
  local fields = {}
  for path, f in pairs(self.unmapped) do fields[path] = f end
  for id, f in pairs(self.pen:fieldInk()) do
    local node = self.session:node(id)
    local path = node and doc.path_of(node)
    if path and #f.strokes > 0 then fields[path] = { x = f.x, y = f.y, strokes = f.strokes } end
  end
  page.fields = fields
  local ok, st = pcall(self.session.state, self.session)
  if ok then page.state = st end
end

--- The session's form state, or nil.
function Sheet:formState()
  local ok, st = pcall(self.session.state, self.session)
  if ok then return st end
  return nil
end

--- The handwriting of each field, as { id, name, png } (base64 PNG).
function Sheet:fieldInkList()
  local ink, ids = {}, {}
  for id in pairs(self.session and self.session.nodes or {}) do
    if self.pen:hasInk(id) then ids[#ids + 1] = id end
  end
  table.sort(ids)
  for _, id in ipairs(ids) do
    local png, err = self.pen:fieldPNG(id)
    local f = self.session:field(id)
    if png then
      ink[#ink + 1] = { id = id, name = f and f.name or nil, png = png }
    else
      self.log("no PNG for field", id, err)
    end
  end
  return ink
end

-- Streaming ------------------------------------------------------------------------------

--- More text of the page arrived while it streams.
function Sheet:push(text)
  self.program = self.record and self.record.text or (self.program .. text)
  self.pos = #self.program
  self:input(self.session:push(text))
end

--- The page's text is whole.
function Sheet:finish()
  self.batch:add(self.session:finish())
  self.writing = false
  self:flush()
  self:restoreMarks()
end

function Sheet:input(ch)
  self.batch:add(ch)
  if self.batch:due(now()) then self:flush() end
end

--- Lays out the session's tree and refreshes what changed since the last
--- batch. The view is a snapshot: paintTo draws only what was flushed.
function Sheet:flush()
  local t = now()
  local page = self:build()
  local merged, final = self.batch:take(t, #page.items > 0)
  local region = batcher.region(self.view.boxes, page.boxes, merged, 3 * T.rough.max_offset * T.unit)
  self.view = page
  self.counts.batches = self.counts.batches + 1
  local old_pen = self.pen_rect
  self.pen_rect = self:signOn() and self:penRect() or nil
  self.log(string.format("batch %d at %.2fs  +%d ~%d -%d%s", self.counts.batches, t - self.t0,
    #merged.added, #merged.changed, #merged.removed, final and "  final" or ""))
  if self.S.relayout then self.S.relayout(self) end
  if final then
    self.counts.full = self.counts.full + 1
    self:refresh("full", nil)
    return
  end
  region = G.hull(G.hull(region, old_pen), self.pen_rect)
  if region then self:refresh("ui", region) end
  self:status()
end

--- Where the pen mark sits: under the last drawn item, and never above
--- the place an answer to the user's writing starts (answer_y).
function Sheet:penRect()
  local y = self.view.bottom + T.space.s
  if self.answer_y and self.answer_y > y then y = self.answer_y end
  y = min(y, self.bottom - 70)
  return { x = self.x, y = y, w = 170, h = 70 }
end

--- Starts the pen mark's steps, once; `now_too`: the first step at once.
function Sheet:startPenTick(now_too)
  if self.pen_ticking then return end
  self.pen_ticking = true
  if now_too then
    self:penTick()
  else
    self:after(T.batch.pen_tick, function() self:penTick() end)
  end
end

--- Steps the pen scribble on with a fast refresh of its small box only.
function Sheet:penTick()
  if not self:signOn() then
    self.pen_ticking = false
    return
  end
  self.pen_step = self.pen_step % T.batch.pen_steps + 1
  self.counts.pen = self.counts.pen + 1
  self.pen_rect = self.pen_rect or self:penRect()
  self:refresh("fast", self.pen_rect)
  self:after(T.batch.pen_tick, function() self:penTick() end)
end

--- The reading sign: the pen scribble where the answer will go, while the
--- page is about to be asked about or the question is on its way
--- (koreader.asker decides; `top()` is where the answer will start).
function Sheet:setReading(on, top)
  on = on and true or false
  if on == (self.reading or false) then return end
  self.reading = on
  if on then
    self.answer_y = top()
    local old = self.pen_rect
    self.pen_rect = self:penRect()
    if old then self:refresh("ui", old) end
    self:startPenTick(true)
  else
    if not self.writing then self.answer_y = nil end
    local old = self.pen_rect
    if old and not self.writing then
      self.pen_rect, self.pen_step = nil, 0
      self:refresh("ui", old)
    end
  end
end

-- What the pen and fingers do -------------------------------------------------------------

--- A press: the button reacts at once, as on paper (a hand ring round it
--- and a tick beside it, with a fast refresh of that spot only), then the
--- press goes to the session. A press while Claude still answers waits and
--- goes out once Claude is free (koreader.asker, koreader.remote ask); a
--- press is sent once per page within RESEND s (S.may_press) and not taken
--- while another press waits, so a slow reply is never sent twice.
function Sheet:press(id)
  if self.S.may_press and self.S.may_press() == false then return end
  for _, item in ipairs(self.view.items) do
    if item.id == id and item.tap == "press" then
      self:markPressed(item)
      self:notePressed(id)
      break
    end
  end
  self:input(self.session:press(id))
end

--- `quiet`: no refresh (the page is drawn whole next).
function Sheet:markPressed(item, quiet)
  local st, m = T.style("mark"), T.space.xs
  local key = "pressed/" .. tostring(item.id)
  local ops = {}
  draw.strokes(ops, hand.ellipse(item.x + item.w / 2, item.y + item.h / 2, item.w / 2 + m, item.h / 2 + m,
    st, hand.seed(key)), T.pen.medium)
  local size = item.h * 0.8
  local tx = item.x + item.w + 2 * m
  draw.strokes(ops, hand.tick(tx, item.y + item.h * 0.1, size, st, hand.seed(key .. "/tick")), T.pen.bold)
  self.marks[#self.marks + 1] = { x = item.x, y = item.y, ops = ops }
  if quiet then return end
  local pad = 2 * m + 2 * T.pen.bold
  self:refresh("fast", { x = item.x - pad, y = item.y - pad, w = item.w + 2 * pad + 2 * m + size, h = item.h + 2 * pad })
end

--- Remembers a pressed button on the document page (its mark comes back).
function Sheet:notePressed(id)
  local page = self.record
  local node = page and self.session:node(id)
  local path = node and doc.path_of(node)
  if not path or #page.pressed >= doc.LIMITS.pressed then return end
  for _, p in ipairs(page.pressed) do
    if p == path then return end
  end
  page.pressed[#page.pressed + 1] = path
  self:save(page)
end

--- The hand marks of the page's pressed buttons that are on show.
function Sheet:restoreMarks()
  self.marks = {}
  local page = self.record
  local root = self.session and self.session:root()
  if not page or not root then return end
  for _, path in ipairs(page.pressed) do
    local node = doc.node_at(root, path)
    for _, item in ipairs(node and self.view.items or {}) do
      if item.id == node.id and item.tap == "press" then
        self:markPressed(item, true)
        break
      end
    end
  end
end

--- Hides component `id` and what is inside it, in place (a strike).
function Sheet:removeComponent(id)
  local page = self.record
  local node = page and self.session:node(id)
  local path = node and doc.path_of(node)
  if not path or path == "" or #page.removed >= doc.LIMITS.removed then return end
  for _, r in ipairs(page.removed) do
    if r.path == path then return end
  end
  local box = self.view.boxes[id]
  page.removed[#page.removed + 1] = { path = path, name = node.statement, type = node.type }
  self.log("removed", node.type, node.statement or path, "from page", page.id)
  self.view = self:build()
  self:restoreMarks()
  if box then
    local pad = 3 * T.rough.max_offset * T.unit + T.pen.bold
    self:refresh("ui", { x = box.x - pad, y = box.y - pad, w = box.w + 2 * pad, h = box.h + 2 * pad })
  end
  self:event("changed", "remove")
end

--- Flips check box `name` of group `target`, or ticks it when `set`.
function Sheet:toggle(target, name, set)
  local s = self.session
  local group = s:node(target)
  local old = group and group.value
  local v = openui.js.object()
  if openui.js.is_object(old) then
    for _, k in ipairs(old.keys) do openui.js.set(v, k, openui.js.get(old, k)) end
  end
  openui.js.set(v, name, set or not (openui.js.get(v, name) == true))
  self:input(s:write(target, v))
end

--- A tab name, a carousel arrow or a fold's title (eink.layout "page"): a
--- page the host keeps, not OpenUI state. It is saved with the document
--- page (record.selected), so the page shows the same when it opens again.
--- Pressed-button marks follow their buttons to where they are now.
function Sheet:turnPage(key, page)
  self.selected[key] = page
  if self.record then
    self.record.selected = self.selected
    self:save(self.record)
  end
  self.view = self:build()
  if self.record then self:restoreMarks() end
  if self.S.turned then
    self.S.turned(self)
    return
  end
  self:refresh("ui", { x = 0, y = self.top - 8, w = self.width + 2 * self.x, h = self.bottom - self.top + 16 })
end

--- OpenUI's FollowUpItem sends its text to the assistant. Session:press
--- sends a node's label, and a FollowUpItem has only text, so the sheet
--- makes the event itself (and, like press, not while streaming).
function Sheet:follow(text)
  if not self.writing then
    self:event("action", { type = "continue_conversation", humanFriendlyMessage = text,
      params = openui.js.object(), formState = openui.js.object() })
  end
end

--- The first node of `type` at or under the node written as `statement`.
function Sheet:find(statement, type)
  local function walk(n)
    if n.type == type then return n end
    for _, c in ipairs(n.children) do
      local hit = walk(c)
      if hit then return hit end
    end
    return nil
  end
  local top = self:byStatement(statement)
  return top and walk(top) or nil
end

function Sheet:byStatement(name)
  for _, n in pairs(self.session.nodes) do
    if n.statement == name then return n end
  end
  return nil
end

--- Pen ink that means nothing stays on a document page, inside the page area.
function Sheet:keepInk(g)
  if (self.S.modal and self.S.modal()) or not self.record or not g or not g.box then return false end
  local y = g.box.y + g.box.h / 2
  return y >= self.top and y <= self.bottom
end

--- A finger tap at p on an item of the sheet; true when it hit one.
function Sheet:tap(p)
  -- Later items lie on top: test them first.
  for i = #self.view.items, 1, -1 do
    local item = self.view.items[i]
    if item.tap and p.x >= item.x and p.x < item.x + item.w and p.y >= item.y and p.y < item.y + item.h then
      local s = self.session
      if item.tap == "press" then
        self:press(item.id)
      elseif item.tap == "choose" then
        self:input(s:write(item.target, item.value))
      elseif item.tap == "toggle" then
        self:toggle(item.target, item.name)
      elseif item.tap == "slide" then
        -- One step along the scale as the layout drew it; after the end, back to the start.
        local nxt = item.value + item.step
        if nxt > item.max then nxt = item.min end
        self:input(s:write(item.id, openui.js.array({ nxt })))
      elseif item.tap == "page" then
        self:turnPage(item.key, item.page)
      elseif item.tap == "follow" then
        self:follow(item.text)
      end
      if item.tap == "choose" or item.tap == "toggle" or item.tap == "slide" then
        self:event("changed", "form")
      end
      return true
    end
  end
  return false
end

--- A pen action (adapters/eink/pen.lua) on the group `strokes`. A pen tap
--- that hits no item goes to the host (S.event "tap"), which may have
--- buttons of its own there.
function Sheet:onPen(action, g, strokes)
  if self.closed then return end
  self:event("gesture", { action = action, g = g })
  if not action then
    if g and g.kind == "tap" then self:event("tap", { x = g.x, y = g.y }) end
    return
  end
  local s = self.session
  local k = action.kind
  if k == "press" then
    self:press(action.id)
  elseif k == "choose" then
    self:input(s:write(action.target, action.value))
  elseif k == "unchoose" then
    self:input(s:write(action.target, openui.js.null))
  elseif k == "toggle" then
    self:toggle(action.target, action.name, action.set)
  elseif k == "slide" then
    self:input(s:write(action.id, openui.js.array({ action.value })))
  elseif k == "page" then
    self:turnPage(action.key, action.page)
  elseif k == "follow" then
    self:follow(action.text)
  elseif k == "ink" then
    -- For now the field's value only says it was written by hand; the ink
    -- itself goes to the model as a PNG (pen:fieldPNG).
    local node = s:node(action.id)
    if node and node.value ~= M.HANDWRITING then self:input(s:write(action.id, M.HANDWRITING)) end
  elseif k == "clear" then
    self:input(s:write(action.id, ""))
  elseif k == "remove" then
    -- Only a document page removes; elsewhere the strike fades.
    if self.record then self:removeComponent(action.id) end
    return
  end
  -- New writing on the page (not a dot or a tap): asked about once it is underlined, or the pen leaves (koreader.asker).
  if k == "keep" and g and g.kind ~= "tap" and g.kind ~= "hold" then self:event("wrote", { strokes = strokes }) end
  -- keep, scrub, erase (hosts/koreader/pen.lua) and the form changes above.
  if k ~= "press" and k ~= "page" and k ~= "follow" then self:event("changed", k) end
end

-- Edits (OpenUI edit mode, spec 7) ---------------------------------------------------------

--- The merged program of `record` after edit `e` ({ id, target, kind,
--- text, too_long }), or nil and why it cannot be applied.
function M.merge_edit(record, e)
  if e.too_long then return nil, "the patch is too long" end
  if record.kind == "claude" and record.text == "" then return nil, "the tablet does not have this page's text" end
  local merged = openui.merge(record.text, e.text)
  if merged == "" then return nil, "the patch has no statements" end
  if #merged > doc.LIMITS.text then return nil, "the merged page is too large" end
  return merged
end

--- Applies a merged edit to a record that is not on show, in a scratch session.
function M.apply_offscreen(record, merged, library, below)
  local s = openui.session{ library = library, state = record.state }
  s:update(record.text, false)
  doc.apply_edit(record, merged, s, { below = below })
end

--- An edit of the sheet's page starts streaming: it is drawn as it comes,
--- like a page (koreader.paper, "Live edit"): parts whose statements are
--- complete, placeholders for names still to come, text line by line, the
--- pen scribble at the writing point, batched refreshes. Its new parts start
--- under the user's lowest ink. applyEdit merges the whole patch at the end.
function Sheet:beginLive(e)
  local page = self.record
  if not page or page.id ~= e.target then return end
  if page.kind == "claude" and page.text == "" then return end -- applyEdit refuses it
  if self.live and self.live.e == e then return end
  self:stash()
  local low = doc.ink_bottom(page)
  local y = low and (low + self:inkGap()) or nil
  local ids0 = {}
  local stack = { self.session:root() }
  while #stack > 0 do
    local n = table.remove(stack)
    if n then
      ids0[n.id] = true
      for _, c in ipairs(n.children) do stack[#stack + 1] = c end
    end
  end
  self.live = { e = e, paper = paper.live(page.text), y = y, ids0 = ids0, shown = page.text }
  self.log("drawing the edit of page", page.id, "while it streams")
  self.answer_y = y
  self.writing = true
  self:event("reading")
  self.pen_rect = self:penRect()
  self:startPenTick(true)
  self:status()
end

--- The streamed patch grew: the provisional program goes to the session.
function Sheet:liveChunk()
  local L = self.live
  if not L then return end
  local ok, text = pcall(L.paper.text, L.paper, L.e.text)
  if not ok or text == L.shown then return end
  L.shown = text
  self.program, self.pos = text, #text
  self:input(self.session:update(text, true))
end

--- Stops drawing the streaming edit. `revert`: the page shows its own
--- program again (the edit was cut, or refused).
function Sheet:endLive(revert)
  local L = self.live
  if not L then return end
  self.live = nil
  self.writing = false
  self.answer_y = nil
  local page = self.record
  if revert and page and self.session then
    self.program, self.pos = page.text, #page.text
    self.batch:add(self.session:update(page.text, false))
    self:flush()
    self:restoreMarks()
  end
  self:event("reading")
  self:status()
end

--- Merges edit `e` (already checked: `merged`, M.merge_edit) into the page
--- on show: the page changes in place (doc.apply_edit), redrawn with only
--- the changed parts refreshed. Raises on failure (the host catches it).
function Sheet:applyEdit(e, merged)
  local page = self.record
  local live = self.live and self.live.e == e and self.live or nil
  if not live then self:stash() end
  -- Parts the edit adds start under the user's lowest free ink, a line gap below it.
  local low = doc.ink_bottom(page)
  local below = low and (low + self:inkGap()) or nil
  if live then below = live.y end -- where the parts were drawn while they streamed
  local ch
  if live then
    -- The session shows the provisional program; the page's parts follow
    -- the edit from the page's own program, read in a scratch session.
    local free = {}
    for k, st in ipairs(self.pen:freeInk()) do free[k] = st end
    page.ink = free
    M.apply_offscreen(page, merged, self.library, below)
    self.live = nil
    self.writing = false
    self.answer_y = nil
    ch = self.session:update(merged, false)
  else
    ch = doc.apply_edit(page, merged, self.session, { below = below })
  end
  self.program, self.pos = merged, #merged
  -- The pen keeps field ink by node id: map the (followed) paths again.
  self:mapInk()
  self.batch:add(ch)
  self:flush()
  self:restoreMarks()
end

-- Drawing -----------------------------------------------------------------------------------

--- The page, its marks, the pen's ink and the pen scribble.
local function paint_page(self, bb, x, y)
  paint.draw(bb, x, y, self.view.items, self.bottom)
  paint.draw(bb, x, y, self.marks)
end

function Sheet:paintTo(bb, x, y)
  paint.with_scale(self.scale, paint_page, self, bb, x, y)
  self.pen:paintTo(bb, x, y)
  self:paintPen(bb, x, y)
end

--- Whether the pen scribble is on: Claude writes the page (unless the
--- sheet has no writing sign), or the reading sign.
function Sheet:signOn()
  if self.writing then return self.writing_sign end
  return self.reading
end

--- The pen scribble's rect (Claude is writing, or the reading sign) while
--- it shows, else nil.
function Sheet:penShown()
  if self:signOn() and self.pen_rect and self.pen_step > 0 then return self.pen_rect end
  return nil
end

--- The pen scribble at offset (x, y), while it shows.
function Sheet:paintPen(bb, x, y)
  local r = self:penShown()
  if not r then return end
  paint.strokes(bb, x, y, hand.scribble(r.x + 8, r.y + 8, r.w - 16, r.h - 16, self.pen_step, T.batch.pen_steps, 21),
    T.pen.medium)
end

return M
