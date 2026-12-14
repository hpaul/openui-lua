--[[
FROZEN: the layout before Clay (P7). It lives only for the look-parity test
(tests/eink_look.lua) and the old digest (tests/eink_digest.txt) until the
user's visual review re-blesses the Clay layout; then this file and
adapters/eink/v1/ are deleted (plan D2). Nothing at run time requires it.

Lays out an OpenUI program tree (a session's nodes, core/API.md) as hand-drawn
e-ink items, following docs/eink/handwriting.md section 12.

  local layout = require("eink.layout_v1")
  local page = layout.build(session:root(), {
    x = 48, y = 120, width = 1168,
    text_width = function(text, role, bold) return px end, -- from the host
    line_height = function(role) return px end,            -- from the host
    scale = 1,  -- optional: spacing scale, for example 0.6 for a compact answer
    whole = true, -- optional, while streaming: see "Streaming" below
    selected = {}, -- optional: host-kept page of each Tabs or Carousel, by key
    can_image = function(src) return bool end, -- optional: the host can show it
    below = { [node_id] = y }, -- optional: node starts no higher than y (see "Below")
  })

`page.items` is a list of plain tables, parents before children:

  { id = 4, x =, y =, w =, h =, tap = nil or a kind below,
    ops = { { op = "stroke", pts = { x1, y1, ... }, pen = 3 },
        { op = "text", text = "...", x =, y =, role = "prose", bold = true, color = "paper" },
        { op = "fill", pts = { x1, y1, ... } } } }   -- a closed shape filled with ink

Ink is the default colour; a text may be "grey" or "paper", a stroke "grey"
and a fill "paper". A stroke may also have dash = true or taper = false. An
image op is { op = "image", src =, x =, y =, w =, h = }.

`tap` says what a tap on the item does; the host carries it out:

  "press"   run the node's action: session:press(id) (Button, the action
            word of a ListItem)
  "write"   the reader writes the field's value: session:write(id, value)
            (Input, TextArea, DatePicker)
  "choose"  pick an option: session:write(target, value), where `target` is
            the group's node id and `value` the option's value (RadioItem,
            SelectItem)
  "toggle"  flip check box `name` in the object value of node `target`
            (CheckBoxItem, SwitchItem)
  "slide"   move the knob of Slider `id`; `min`, `max`, `step` and `value`
            are the scale as drawn
  "page"    show page `page` of the Tabs or Carousel drawn under `key`: the
            host keeps it and passes it back in env.selected[key]
  "follow"  send `text` to the assistant (FollowUpItem)

`page.boxes[id]` is the item box of node `id`, `page.bottom` the y below the
last item, `page.skipped[type]` counts nodes this adapter cannot draw yet.
Their children are still laid out, so no content is lost.

The result holds no node references, so a host can keep it as a snapshot of
what is on the screen while the session moves on.

A Stack with direction "row" puts its children side by side in equal widths.
Cards in one row get the height of the tallest, so the row reads as a grid.

Streaming (env.whole): a component is drawn only once its statement is
complete; until then a light dashed outline holds its place, as tall as
what has arrived so far. Text shows whole lines only. Children that are
named but not written yet (node.awaiting, core/API.md) get a dashed outline
in their place too, so a row keeps its columns and nothing jumps when they
arrive.

Below (env.below): a node listed there is placed no higher than its y; the
space above it is left empty and counts in its parent's height, so what
follows moves down with it. A host uses it to start the parts an edit added
under the user's handwriting on a page. A name that is not written yet
(node.awaiting, drawn as a placeholder in a column) is listed as
"await:<name>". Without env.below nothing changes.

Seeds come from the statement name and the child index, never from position
or time, so a shape that moves or grows keeps its own hand.

Each component type has its handler in one module of adapters/eink/
components/ (text, forms, containers, lists, charts, images), and
adapters/eink/draw.lua has the drawing helpers they share. To add a
component, write its handler in the matching module; if it streams as text
or draws its own items, also add its name to LINE_BY_LINE or SELF_DRAWN
below.

Pure Lua: no host calls, no globals.
]]

local T = require("eink.tokens")
local hand = require("eink.hand")
local D = require("eink.draw")

local seed, lh = D.seed, D.lh

local L = {}

-- Builder state for one page.
local Page = {}
Page.__index = Page

local function new_page(env, sp, settled_ids)
  return setmetatable({ env = env, sp = sp, items = {}, boxes = {}, skipped = {}, min_h = {}, settled = settled_ids },
    Page)
end

--- An empty page with the same settings, to measure on.
function Page:scratch() return new_page(self.env, self.sp, self.settled) end

function Page:add(node, x, y, w, h, ops, tap)
  local item = { id = node.id, x = x, y = y, w = w, h = h, ops = ops or {}, tap = tap }
  self.items[#self.items + 1] = item
  self.boxes[node.id] = { x = x, y = y, w = w, h = h }
  return item
end

function Page:finish(item, h)
  item.h = h
  self.boxes[item.id].h = h
end

--- A light dashed outline that holds a place for content still to come.
--- A place kept for a part still being written, drawn as a light pencil
--- underdrawing, the way a person sketches before inking: one to three
--- wavy lines for the text to come, of different lengths, and around a tall
--- place one loose pencil outline. The real part is inked over it.
function Page:placeholder(id, x, y, w, h, key)
  local ops = {}
  local rnd = hand.rng(seed(key, "slot"))
  local l = self.env.line_height("prose")
  local tall = h > 3 * l
  local inset = tall and self.sp.s or 0
  if tall then
    local pts = hand.sketch(x, y, w, h, T.radius.s, T.style("frame"), seed(key, "slot"))[1]
    ops[#ops + 1] = { op = "stroke", pts = pts, pen = T.pen.fine, color = "grey" }
  end
  local rows = math.max(1, math.min(3, math.floor((h - 2 * inset) / l)))
  for r = 1, rows do
    local len = (w - 2 * inset) * (0.35 + 0.45 * rnd())
    ops[#ops + 1] = { op = "stroke", pts = hand.wave(x + inset, y + inset + (r - 0.5) * l, len, l * 0.1,
      seed(key, "wave", r)), pen = T.pen.fine, color = "grey" }
  end
  self:add({ id = id }, x, y, w, h, ops)
  return h
end

--- The children of `node` in order, with the names still to come (when
--- streaming) as { slot = entry } at the places they will take.
function Page.slots(page, node, prop)
  local list = {}
  local aw = {}
  if page.env.whole and node.awaiting then
    for _, a in ipairs(node.awaiting) do
      if a.prop == prop then aw[#aw + 1] = a end
    end
  end
  local ai = 1
  for ci = 1, #node.children + 1 do
    while aw[ai] and aw[ai].at <= ci do
      list[#list + 1] = { slot = aw[ai] }
      ai = ai + 1
    end
    if node.children[ci] then list[#list + 1] = node.children[ci] end
  end
  for i = ai, #aw do list[#list + 1] = { slot = aw[i] } end
  return list
end

--- Children one under another, `gap` apart.
function Page.column(page, node, x, y, w, key, gap)
  local h = 0
  local list = page:slots(node, "children")
  local i = 0
  while i < #list do
    i = i + 1
    local c = list[i]
    local ch
    if not c.slot and c.type == "Tag" and list[i + 1] and list[i + 1].type == "Tag" then
      -- A run of tags flows like words in a row.
      local cx, rowh, rows = x, 0, 0
      while list[i] and not list[i].slot and list[i].type == "Tag" do
        local t = list[i]
        local measure = page:scratch()
        local probe = measure:place(t, x, y, w, key .. "." .. i)
        local b = measure.boxes[t.id]
        local tw = b and b.w or 0
        if cx > x and cx + tw > x + w then cx, rows = x, rows + rowh + page.sp.xs end
        page:place(t, cx, y + h + rows, w - (cx - x), key .. "." .. i)
        cx, rowh = cx + tw + page.sp.m, math.max(rowh, probe)
        i = i + 1
      end
      i = i - 1
      ch = rows + rowh
    elseif c.slot then
      -- A name still to come may be listed in env.below too, as "await:<name>".
      local b = page.env.below and page.env.below["await:" .. c.slot.name]
      local push = (type(b) == "number" and b > y + h) and (b - y - h) or 0
      ch = push + page:placeholder("await:" .. c.slot.name, x, y + h + push, w, lh(page, "prose") + page.sp.m,
        key .. "~" .. c.slot.name)
    else
      ch = page:place(c, x, y + h, w, key .. "." .. i)
    end
    if ch > 0 then h = h + ch + gap end
  end
  return h > 0 and h - gap or 0
end

--- Children side by side in equal widths, `gap` apart. A first pass on a
--- scratch page measures them, so cards in the row share one height.
function Page.row(page, node, x, y, w, key, gap)
  local list = page:slots(node, "children")
  local n = #list
  if n == 0 then return 0 end
  local cw = math.floor((w - gap * (n - 1)) / n)
  local scratch = page:scratch()
  local tallest = 0
  for i, c in ipairs(list) do
    if not c.slot then tallest = math.max(tallest, scratch:place(c, x, y, cw, key .. "." .. i)) end
  end
  if tallest == 0 then tallest = lh(page, "prose") * 3 end
  for i, c in ipairs(list) do
    local cx = x + (i - 1) * (cw + gap)
    if c.slot then
      page:placeholder("await:" .. c.slot.name, cx, y, cw, tallest, key .. "~" .. c.slot.name)
    else
      page.min_h[c.id] = tallest
      page:place(c, cx, y, cw, key .. "." .. i)
    end
  end
  return tallest
end

-- Component handlers by type: function(page, node, x, y, w, key) -> height.
-- They follow the official OpenUI library (examples/library/openui-chat.json)
-- and draw through `hand`, so the whole answer keeps one look.
local H = {}

local function register(family)
  for name, handler in pairs(family) do
    assert(H[name] == nil, "two handlers for " .. name)
    H[name] = handler
  end
end

register(require("eink.v1.text"))
register(require("eink.v1.forms"))
register(require("eink.v1.containers"))
register(require("eink.v1.lists"))
register(require("eink.v1.charts"))
register(require("eink.v1.images"))

-- Components that stream as text, line by line; all others appear whole.
local LINE_BY_LINE = { Text = true, TextContent = true, Callout = true, TextCallout = true, MarkDownRenderer = true,
  CodeBlock = true }

-- Components that draw their own items (rather than placing children):
-- while streaming they wait whole, so no item shows half-written.
local SELF_DRAWN = { Steps = true, RadioGroup = true, CheckBoxGroup = true, SwitchGroup = true, Select = true,
  Table = true, BarChart = true, HorizontalBarChart = true, LineChart = true, AreaChart = true, ScatterChart = true,
  RadarChart = true, PieChart = true, RadialChart = true, SingleStackedBarChart = true, FollowUpBlock = true,
  ListBlock = true, TagBlock = true, ImageGallery = true }

local function settle(page, node)
  page.settled[node.id] = true
  for _, c in ipairs(node.children) do settle(page, c) end
end

function Page:place(node, x, y, w, key)
  if type(node) ~= "table" or not node.type then return 0 end
  local below = self.env.below and self.env.below[node.id]
  if type(below) == "number" and below > y then return below - y + self:place(node, x, below, w, key) end
  key = node.statement or key
  local open = self.env.whole and node.pending and node.parent and not self.settled[node.id]
  if open and #node.children > 0 and not SELF_DRAWN[node.type] then
    -- The text streams in order, so every child before the last one is
    -- already complete: draw them; only the last one may still wait.
    for i = 1, #node.children - 1 do settle(self, node.children[i]) end
    open = false
  end
  if open and not LINE_BY_LINE[node.type] then
    local mh = lh(self, "prose") + self.sp.m
    local h = math.max(mh, self.min_h[node.id] or 0, self:scratch():place_now(node, x, y, w, key))
    return self:placeholder(node.id, x, y, w, h, key)
  end
  return self:place_now(node, x, y, w, key)
end

function Page:place_now(node, x, y, w, key)
  local handler = H[node.type]
  if handler then return handler(self, node, x, y, w, key) end
  self.skipped[node.type] = (self.skipped[node.type] or 0) + 1
  return self:column(node, x, y, w, key, self.sp.m)
end

--- Lays out the tree under `root`. See the top of this file.
function L.build(root, env)
  local sp = {}
  for name, v in pairs(T.space) do sp[name] = math.floor(v * (env.scale or 1) + 0.5) end
  local page = new_page(env, sp, {})
  local h = 0
  if root then h = page:place(root, env.x, env.y, env.width, "root") end
  page.bottom = env.y + h
  return { items = page.items, boxes = page.boxes, skipped = page.skipped, bottom = page.bottom }
end

--- The component types this adapter draws.
function L.supported()
  local list = {}
  for name in pairs(H) do list[#list + 1] = name end
  table.sort(list)
  return list
end

return L
