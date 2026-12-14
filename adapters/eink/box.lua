--[[
OpenUI program tree -> Clay elements -> boxes, and the paint pass that turns
the boxes back into hand-drawn items (plan §3.4, §3.7). adapters/eink/
layout.lua is the entry point; this file is the machinery the components
(adapters/eink/components/*.lua) use.

Each component is a table { declare = fn(c, node, key) -> bool,
paint = fn(p, node, key), intrinsic = fn(c, node) -> px (optional) }:

  declare  emits Clay elements through the declare context `c` (below) and
           returns true when it declared something. It draws nothing.
  paint    draws from the boxes: `p:box(name)` and `p:lines(name)` give the
           element boxes and the wrapped text lines Clay made, in page
           pixels; the drawing itself is the same hand code as before
           (eink.hand, eink.draw), so the look stays.
  intrinsic  the width the component would like (CSS max-content), for the
           wrap pass and content-sized cards.

Element names: a node's own element is named by its node id; parts of it by
strings "<id>:<part>". Names are unique per layout.

Declare context `c` (one per pass):
  c.env, c.sp (spacing tokens at env.scale), c.st (state shared by all
  passes and the paint pass), c.prev (the previous pass's result or nil)
  c:open(name, spec) / c:close() / c:leaf(name, spec)   (eink.clay specs)
  c:text(name, text, role, bold, o)   o = { w =, align =, wrap =, pad = }
  c:node(child, key)                  declares a child (streaming rules,
                                      env.below, unknown types)
  c:list(node, key, prop, o)          the children (and the names still to
                                      come) as a column or row
  c:measured(node, key, fn)           a leaf whose height a v1-style
                                      handler fn(page, node, x, y, w, key)
                                      gives for the width Clay gives it
  c:w() / c:h()                       the sizing a child takes in its parent
  c:prev_box(name)                    the box of the previous pass, or nil

Passes: Clay sizes widths before heights, so a width never depends on a
height. A component that needs its width first (a measured leaf, a table's
columns, the wrap pass) reads it from the previous pass and records what it
assumed (c:assume); the layout runs again until nothing it assumed changed,
at most MAX_PASSES times.

Pure Lua over eink.clay: no host calls, no globals.
]]

local F = require("eink.clay")
local T = require("eink.tokens")
local hand = require("eink.hand")
local D = require("eink.draw")
local bleed = require("eink.bleed")

local floor, max, min = math.floor, math.max, math.min

local B = {}

B.MAX_PASSES = 4

--- OpenUI gap names (Stack and Card `gap`) -> spacing tokens.
B.GAP = { none = false, xs = "xs", s = "s", m = "m", l = "l", xl = "xl", ["2xl"] = "2xl" }

-- Components that stream as text, line by line; all others appear whole.
B.LINE_BY_LINE = { Text = true, TextContent = true, Callout = true, TextCallout = true, MarkDownRenderer = true,
  CodeBlock = true }

-- Components that draw their own items (rather than placing children):
-- while streaming they wait whole, so no item shows half-written.
B.SELF_DRAWN = { Steps = true, RadioGroup = true, CheckBoxGroup = true, SwitchGroup = true, Select = true,
  Table = true, BarChart = true, HorizontalBarChart = true, LineChart = true, AreaChart = true, ScatterChart = true,
  RadarChart = true, PieChart = true, RadialChart = true, SingleStackedBarChart = true, FollowUpBlock = true,
  ListBlock = true, TagBlock = true, ImageGallery = true }

--- Components whose hand frame lies on their box edge, so it reaches out by
--- the frame bleed (eink.bleed, plan §17): neighbours keep at least that
--- far away.
B.FRAMED = { Card = true, TextArea = true, CodeBlock = true, Table = true, Carousel = true, Image = true,
  ImageBlock = true, ImageGallery = true }

local H = {}
B.H = H

function B.register(family)
  for name, handler in pairs(family) do
    assert(H[name] == nil, "two handlers for " .. name)
    H[name] = handler
  end
end

-- Shared state of one build: which nodes are settled while streaming, the
-- status of each node, below pushes. Lives across passes and the paint.

function B.state(env)
  local sp = {}
  for name, v in pairs(T.space) do sp[name] = floor(v * (env.scale or 1) + 0.5) end
  return { env = env, sp = sp, settled = {}, status = {}, push = {}, heights = {}, fonts = {}, skipped = {} }
end

local function settle(st, node)
  st.settled[node.id] = true
  for _, c in ipairs(node.children) do settle(st, c) end
end

--- "placeholder" while a component still being written waits (env.whole),
--- else "draw". Decided once per node, at its first visit, as v1 did.
function B.status(st, node)
  local s = st.status[node.id]
  if s then return s end
  local env = st.env
  local open = env.whole and node.pending and node.parent and not st.settled[node.id]
  if open and #node.children > 0 and not B.SELF_DRAWN[node.type] then
    -- The text streams in order, so every child before the last one is
    -- already complete: draw them; only the last one may still wait.
    for i = 1, #node.children - 1 do settle(st, node.children[i]) end
    open = false
  end
  s = (open and not B.LINE_BY_LINE[node.type]) and "placeholder" or "draw"
  st.status[node.id] = s
  return s
end

--- The children of `node` in order, with the names still to come (when
--- streaming) as { slot = entry } at the places they will take.
function B.slots(env, node, prop)
  local list = {}
  local aw = {}
  if env.whole and node.awaiting then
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

-- Fonts ----------------------------------------------------------------------------------------

-- Clay keys its word cache by font id and size, across layouts, so an id
-- must always mean the same measuring: the role, boldness, hand, and a probe
-- of the host's measure at this scale. Ids are never reused.
local font_ids, font_list = {}, {}

--- The hand (prose font slot) of a card: from its id, so a card keeps its
--- hand and neighbours differ (plan §16, D16). nil: the first hand.
function B.hand_of(card)
  if type(card) ~= "string" or card == "" then return T.hands[1] end
  return T.hands[hand.seed(card) % #T.hands + 1]
end

--- The hand a role is written in on this card (nil for roles in other fonts).
function B.role_hand(st, role)
  if role == "heading" then return T.heading_hand end
  local t = T.type[role] or T.type.prose
  if t.font == "prose" then return st.hand end
  return nil
end

local function font(st, role, bold)
  local key = role .. "|" .. tostring(bold == true)
  local f = st.fonts[key]
  if f then return f end
  local env = st.env
  local h = B.role_hand(st, role)
  local lh = floor(env.line_height(role, h) + 0.5)
  local probe = env.text_width("Mm", role, bold, h)
  local gkey = key .. "|" .. tostring(h) .. "|" .. lh .. "|" .. tostring(probe)
  local id = font_ids[gkey]
  if not id then
    if #font_list >= F.LIMITS.font_ids then
      -- Ids run out after very many scales or hosts: start again.
      font_ids, font_list = {}, {}
      F.reset_cache()
    end
    id = #font_list + 1
    font_ids[gkey] = id
    font_list[id] = true
  end
  f = { id = id, role = role, bold = bold == true, hand = h, lh = lh, size = (T.type[role] or T.type.prose).size }
  st.fonts[key] = f
  st.by_id = st.by_id or {}
  st.by_id[id] = f
  return f
end
B.font = font

--- The measure function Clay calls (per word, and for " ").
local function measurer(st)
  local env = st.env
  local memo = {}
  return function(text, id)
    local f = st.by_id and st.by_id[id]
    if not f then return 0, 0 end
    local m = memo[id]
    if not m then
      m = {}
      memo[id] = m
    end
    local w = m[text]
    if not w then
      w = env.text_width(text, f.role, f.bold, f.hand)
      m[text] = w
    end
    return w, f.lh
  end
end

-- Declare context ----------------------------------------------------------------------------

local Decl = {}
Decl.__index = Decl

function Decl:open(name, spec)
  spec = spec or {}
  spec.tag = name
  return self.D.open(spec)
end

function Decl:close() self.D.close() end

function Decl:leaf(name, spec)
  spec = spec or {}
  spec.tag = name
  return self.D.leaf(spec)
end

--- A spacer: px along the parent's main axis (a FIXED leaf with no name).
function Decl:space(px, row)
  if not px or px <= 0 then return end
  if row then
    self.D.leaf{ w = { "fixed", px }, h = { "fixed", 0 } }
  else
    self.D.leaf{ w = { "fixed", 0 }, h = { "fixed", px } }
  end
end

--- A spring that takes free room along a row (justify between/evenly).
function Decl:spring()
  self.D.leaf{ w = { "grow" }, h = { "fixed", 0 } }
end

--- The sizing a child takes across its parent: set by the parent.
function Decl:w() return self.cw end
function Decl:h() return self.chh end

--- Runs fn with the child sizings for children of a container (`row`:
--- the container is a row).
function Decl:within(cw, chh, avail, fn, row)
  local ow, oh, oa, orow = self.cw, self.chh, self.avail, self.row
  self.cw, self.chh, self.avail, self.row = cw, chh, avail or self.avail, row == true
  fn()
  self.cw, self.chh, self.avail, self.row = ow, oh, oa, orow
end

--- One text. Its lines come back as p:lines(name).
function Decl:text(name, s, role, bold, o)
  o = o or {}
  local f = font(self.st, role, bold)
  if o.wrap ~= "none" and type(s) == "string" then
    local pad = type(o.pad) == "table" and ((o.pad[1] or 0) + (o.pad[3] or 0)) or 2 * (tonumber(o.pad) or 0)
    s = self:break_words(s, role, bold, f, max(B.MIN_LINE, (self.avail or self.env.width) - pad))
  end
  return self.D.text({ tag = name, w = o.w or { "grow" }, h = o.h, pad = o.pad }, s, f.id, f.size, f.lh, o.align,
    o.wrap)
end

--- The narrowest line a long word is broken to fit (px).
B.MIN_LINE = 40
--- Bytes of a long word broken at a time (the facade splits longer words too).
B.BREAK_BYTES = 512

--- `s` with every word wider than `avail` px broken into pieces that fit
--- (CSS overflow-wrap: anywhere). Without this, one long word (a URL, or a
--- model's garbage) makes its whole column as wide as itself, and every
--- other text of the card wraps at that width.
function Decl:break_words(s, role, bold, f, avail)
  local tw = self.env.text_width
  local function width(t) return tw(t, role, bold, f.hand) or 0 end
  return (s:gsub("[^%s]+", function(word)
    if #word < 4 or width(word) <= avail then return nil end
    local chars = {}
    for ch in word:gmatch("[%z\1-\127\194-\244][\128-\191]*") do chars[#chars + 1] = ch end
    local parts, i = {}, 1
    while i <= #chars do
      -- The longest run from i that fits (at least one character), by halving.
      local lo, hi = i, math.min(#chars, i + B.BREAK_BYTES - 1)
      while lo < hi do
        local mid = math.floor((lo + hi + 1) / 2)
        if width(table.concat(chars, "", i, mid)) <= avail then lo = mid else hi = mid - 1 end
      end
      parts[#parts + 1] = table.concat(chars, "", i, lo)
      i = lo + 1
    end
    return table.concat(parts, " ")
  end))
end

--- The line height of a role on this card.
function Decl:lh(role) return font(self.st, role, false).lh end

function Decl:prev_box(name)
  local b = self.prev and self.prev.boxes[name]
  return b
end

--- Records that this pass assumed `value` for `what` of element `name`
--- ("w" its width, "push" a below push): if Clay gives something else, the
--- layout runs again.
function Decl:assume(name, what, value, check)
  self.assumed[#self.assumed + 1] = { name = name, what = what, value = value, check = check }
end

--- A width this pass can use for `name`: the previous pass's, or `guess`.
function Decl:width_of(name, guess)
  local b = self:prev_box(name)
  local w = b and floor(b[3] + 0.5) or floor((guess or self.avail or self.env.width) + 0.5)
  self:assume(name, "w", w)
  return w
end

--- A leaf drawn by a v1-style handler fn(page, node, x, y, w, key) -> h:
--- Clay gives the width, the handler the height for it.
function Decl:measured(node, key, fn, o)
  o = o or {}
  local name = node.id
  local w = self:width_of(name, self.avail)
  local h = self.st.heights[name .. "@" .. w]
  if not h then
    h = B.measure_leaf(self.st, fn, node, key, w)
    self.st.heights[name .. "@" .. w] = h
  end
  if h <= 0 then return false end
  return self:leaf(name, { w = o.w or { "grow", 0, o.max }, h = { "fixed", h } })
end

--- The children list of `node` (prop "children" by default) in a column or
--- row. o: dir, gap (px), cw, chh (child sizings), ax, ay, justify, wrap,
--- name (the element's name; nil: no element, the children go straight into
--- the current one), w, h, pad, avail.
function Decl:list(node, key, prop, o)
  local list = B.slots(self.env, node, prop or "children")
  return self:children(list, key, o)
end

--- The gap between two siblings that draw frames on their box edges.
local function framed_gap(st, dir)
  local fb = bleed.of("frame", { pen = T.pen.medium })
  if dir == "row" then return fb.r + fb.l end
  return fb.b + fb.t
end

local function is_framed(c)
  return not c.slot and B.FRAMED[c.type] and c.parent ~= nil
end

function Decl:children(list, key, o)
  o = o or {}
  local row = o.dir == "row"
  local gap = o.gap or 0
  -- Frames never touch: the gap is at least the bleed of two frames. A
  -- name still to come among framed siblings counts as framed, so the gap
  -- does not change when it arrives.
  local any_framed = false
  for _, ch in ipairs(list) do
    if is_framed(ch) then any_framed = true end
  end
  for i = 2, #list do
    local a, b = list[i - 1], list[i]
    if (is_framed(a) or (a.slot and any_framed)) and (is_framed(b) or (b.slot and any_framed)) then
      gap = max(gap, framed_gap(self.st, o.dir))
      break
    end
  end
  local justify = row and o.justify or nil
  local springs = justify == "between" or justify == "around" or justify == "evenly"
  local ax, ay = o.ax, o.ay
  if row then
    if justify == "center" then ax = "center" elseif justify == "end" then ax = "right" end
  end
  local open = o.name ~= nil or o.always
  if o.wrap and row and o.name and not o.wrap_w then o.wrap_w = self:width_of(o.name, self.avail) end
  if open then
    self:open(o.name, { dir = row and "row" or "col", gap = springs and 0 or gap, pad = o.pad, w = o.w, h = o.h,
      ax = ax, ay = ay })
  end
  local cw = o.cw or (row and { "fit" } or { "grow" })
  local chh = o.chh
  local declared = false
  -- Cards in a row share the room left by the other children equally (CSS
  -- flex: 1 with min-width 0); Clay's GROW would start from their content.
  -- A name still to come takes a card's share too, so the row keeps its
  -- columns while it streams (as the e-ink layout always did).
  local share
  local slots_only = row and #list > 0
  for _, ch in ipairs(list) do
    if not ch.slot then slots_only = false end
  end
  if row and not o.wrap and o.name then
    local cards, others, n = 0, 0, 0
    for _, ch in ipairs(list) do
      n = n + 1
      if ch.slot or ch.type == "Card" then
        cards = cards + 1
      else
        local pb = self:prev_box(ch.id)
        if pb then others = others + pb[3] end
      end
    end
    if cards > 0 then
      local rw = self:width_of(o.name, self.avail)
      share = max(0, floor((rw - max(0, n - 1) * gap - others) / cards))
      local name = o.name
      self:assume(name, "share", share, function(res)
        local rb = res.boxes[name]
        if not rb then return true end
        local rest = 0
        for _, ch in ipairs(list) do
          if not ch.slot and ch.type ~= "Card" then
            local b = res.boxes[ch.id]
            if b then rest = rest + b[3] end
          end
        end
        return max(0, floor((floor(rb[3] + 0.5) - max(0, n - 1) * gap - rest) / cards)) == share
      end)
    end
  end
  local saved_share, saved_tall = self.share, self.slot_tall
  self:within(cw, chh, o.avail, function()
    self.share = share
    -- A row of names that are all still to come: places three lines tall,
    -- since what comes is most likely a card.
    self.slot_tall = slots_only
    if o.wrap and row then
      declared = self:wrapped(list, key, gap, o)
      return
    end
    -- justify between: gap + spring between children; evenly (and around,
    -- which Clay cannot tell apart): a spring before, between and after.
    local n = 0
    if springs and justify ~= "between" and #list > 0 then self:spring() end
    local i = 0
    while i < #list do
      i = i + 1
      local ch = list[i]
      if springs and n > 0 then
        self:space(gap, true)
        self:spring()
      end
      local did
      local run = not row and not ax and B.tag_run(list, i)
      if run then
        -- A run of tags in a column flows like words, `m` apart, rows `xs`
        -- apart (as the e-ink layout always drew them), unless the column
        -- aligns its children (then each tag keeps its own line, as in CSS).
        self:within({ "fit" }, nil, self.avail, function()
          did = self:wrapped(run, key, self.sp.m, { row_gap = self.sp.xs, first = i, wrap_w = self.avail })
        end, true)
        i = i + #run - 1
      elseif ch.slot then
        did = self:slot(ch.slot, key, o)
      else
        did = self:node(ch, key .. "." .. i)
      end
      if did then
        n = n + 1
        declared = true
      end
    end
    if springs and justify ~= "between" and n > 0 then self:spring() end
  end, row)
  self.share, self.slot_tall = saved_share, saved_tall
  if open then self:close() end
  return declared
end

--- A name still to come: a pencil placeholder in its place.
function Decl:slot(slot, key, o)
  local name = "await:" .. slot.name
  local l = self:lh("prose")
  local h = self.slot_tall and 3 * l or l + (o.slot_gap or self.sp.m)
  local push = self:pushed(name)
  local cw = self.cw
  if self.row and self.share then cw = { "fixed", self.share } end
  if push > 0 then self:open(nil, { dir = "col", w = cw }) self:space(push) end
  local hs = { "fixed", h }
  if self.chh then hs = { "grow", h } end
  self:leaf(name, { w = cw[1] == "fit" and { "grow" } or cw, h = hs })
  if push > 0 then self:close() end
  return true
end

--- The push (px) above the element `name` that env.below asks for, from
--- the previous pass's position.
function Decl:pushed(name)
  local below = self.env.below and self.env.below[name]
  if type(below) ~= "number" then return 0 end
  local cur = self.st.push[name] or 0
  local b = self:prev_box(name)
  local want = cur
  if b then
    local y0 = self.env.y + b[2] - cur
    -- The part starts on the whole pixel at or under `below`: boxes are
    -- snapped to pixels, and a part must never start above its line.
    want = max(0, math.ceil(below - 1e-9) - y0)
  end
  self.st.push[name] = want
  self:assume(name, "push", want, function(res)
    local nb = res.boxes[name]
    if not nb then return true end
    local y0 = self.env.y + nb[2] - want
    return math.abs(max(0, math.ceil(below - 1e-9) - y0) - want) < 0.01
  end)
  return want
end

--- Declares node `node` with key `key` (the seed key, v1 rules: the
--- statement name, or the parent's key and the child index).
function Decl:node(node, key)
  if type(node) ~= "table" or not node.type then return false end
  local push = self:pushed(node.id)
  key = node.statement or key
  if push > 0 then
    self:open(nil, { dir = "col", w = self.cw, h = self.chh })
    self:space(push)
  end
  local did
  local status = B.status(self.st, node)
  if status == "placeholder" then
    -- Laid out as it is so far, but drawn as a pencil placeholder at least
    -- one line tall.
    local mh = self:lh("prose") + self.sp.m
    local hs = self.chh and { "grow", mh } or { "fit", mh }
    self:open(node.id, { dir = "col", w = self.cw[1] == "fit" and { "grow" } or self.cw, h = hs })
    self:within({ "grow" }, nil, self.avail, function() self:declare(node, key, "ph:" .. node.id) end)
    self:close()
    did = true
  else
    did = self:declare(node, key)
  end
  if push > 0 then
    self:close()
    did = true
  end
  return did
end

--- The component's declare, or a column of the children for unknown types.
function Decl:declare(node, key, rename)
  local h = H[node.type]
  if rename then
    -- Inside a placeholder: the node's own element gets another name, so
    -- the placeholder keeps the node's.
    local proxy = setmetatable({ id = rename }, { __index = node })
    if h then return h.declare(self, proxy, key) end
    return self:list(node, key, "children", { name = rename, gap = self.sp.m, w = { "grow" } })
  end
  if h then return h.declare(self, node, key) end
  self.st.skipped[node.type] = true
  return self:list(node, key, "children", { name = node.id, gap = self.sp.m, w = self.cw, h = self.chh })
end

-- The wrap pass (Clay has no flex-wrap) --------------------------------------------------------

--- The width `node` would like (CSS max-content), estimated in Lua.
function Decl:intrinsic(node)
  if node.slot then return self.avail or self.env.width end
  local h = H[node.type]
  if h and h.intrinsic then return h.intrinsic(self, node) end
  local m = 0
  for _, ch in ipairs(node.children or {}) do m = max(m, self:intrinsic(ch)) end
  return m
end

--- Max-content width of a text in a role: its longest paragraph.
function Decl:text_width(s, role, bold)
  if type(s) ~= "string" or s == "" then return 0 end
  local f = font(self.st, role, bold)
  local m = 0
  for para in (s .. "\n"):gmatch("(.-)\n") do
    m = max(m, self.env.text_width(para:gsub("%s+", " "), role, bold, f.hand))
  end
  return m
end

--- The run of two or more Tags that starts at list[i], or nil.
function B.tag_run(list, i)
  local function tag(c) return c and not c.slot and c.type == "Tag" end
  if not (tag(list[i]) and tag(list[i + 1])) then return nil end
  local run = {}
  while tag(list[i]) do
    run[#run + 1] = list[i]
    i = i + 1
  end
  return run
end

--- Greedy rows within the width: returns a list of rows of indexes.
function B.wrap_rows(widths, avail, gap)
  local rows, row, x = {}, {}, 0
  for i = 1, #widths do
    local w = widths[i]
    if #row > 0 and x + gap + w > avail then
      rows[#rows + 1] = row
      row, x = {}, 0
    end
    if #row > 0 then x = x + gap end
    row[#row + 1] = i
    x = x + w
  end
  if #row > 0 then rows[#rows + 1] = row end
  return rows
end

--- A wrapping row: the children measured (intrinsic), broken into lines
--- within the row's width, one Clay row per line, the lines `gap` apart
--- (o.row_gap). o.first: the index of list[1] among its siblings (seed keys).
function Decl:wrapped(list, key, gap, o)
  local avail = o.wrap_w or self.avail or self.env.width
  local widths = {}
  for i, ch in ipairs(list) do widths[i] = self:intrinsic(ch) end
  local rows = B.wrap_rows(widths, avail, gap)
  local declared = false
  self:open(nil, { dir = "col", gap = o.row_gap or gap, w = { "grow" } })
  for _, r in ipairs(rows) do
    self:open(nil, { dir = "row", gap = gap, w = { "grow" }, ay = o.ay })
    for _, i in ipairs(r) do
      local ch = list[i]
      local did
      if ch.slot then
        did = self:slot(ch.slot, key, o)
      else
        did = self:node(ch, key .. "." .. (i + (o.first or 1) - 1))
      end
      declared = declared or did
    end
    self:close()
  end
  self:close()
  return declared
end

-- Measured leaves ------------------------------------------------------------------------------

local Scratch = {}
Scratch.__index = Scratch
function Scratch:add(node, x, y, w, h, ops, tap) return { id = node.id, x = x, y = y, w = w, h = h, ops = ops or {} } end
function Scratch:finish() end

--- The height a v1-style handler draws at width w (nothing is kept).
function B.measure_leaf(st, fn, node, key, w)
  local page = setmetatable({ env = st.env, sp = st.sp, items = {}, boxes = {} }, Scratch)
  local ok, h = pcall(fn, page, node, 0, 0, w, key)
  if not ok or type(h) ~= "number" or h ~= h then return 0 end
  return max(0, min(F.LIMITS.size, h))
end

-- Paint context --------------------------------------------------------------------------------

local Paint = {}
Paint.__index = Paint
B.Paint = Paint

local function snap(b, ox, oy)
  local x0 = floor(ox + b[1] + 0.5)
  local y0 = floor(oy + b[2] + 0.5)
  local x1 = floor(ox + b[1] + b[3] + 0.5)
  local y1 = floor(oy + b[2] + b[4] + 0.5)
  return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end

--- The box of element `name` in page pixels, or nil.
function Paint:box(name)
  local b = self.res.boxes[name]
  if not b then return nil end
  return snap(b, self.ox, self.oy)
end

--- The wrapped lines of the text `name`: { text, x, y, w, h } in page pixels.
function Paint:lines(name)
  local list = self.res.lines[name]
  local out = {}
  if not list then return out end
  for i, l in ipairs(list) do
    local b = snap({ l[2], l[3], l[4], l[5] }, self.ox, self.oy)
    out[i] = { text = l[1], x = b.x, y = b.y, w = b.w, h = b.h }
  end
  return out
end

function Paint:lh(role) return font(self.st, role, false).lh end

function Paint:add(node, x, y, w, h, ops, tap)
  local item = { id = node.id, x = x, y = y, w = w, h = h, ops = ops or {}, tap = tap,
    seedkey = self.key_of[node.id] }
  self.items[#self.items + 1] = item
  self.boxes[node.id] = { x = x, y = y, w = w, h = h }
  return item
end

function Paint:finish(item, h)
  item.h = h
  self.boxes[item.id].h = h
end

--- Text ops for the lines of text `name`; returns the lines.
function Paint:text_ops(ops, name, role, bold, color)
  local lines = self:lines(name)
  for _, l in ipairs(lines) do
    ops[#ops + 1] = { op = "text", text = l.text, x = l.x, y = l.y, role = role, bold = bold, color = color }
  end
  return lines
end

--- A pencil underdrawing that holds a place for a part still being written
--- (one to three wavy lines, and around a tall place a loose outline).
function Paint:placeholder(id, x, y, w, h, key)
  local ops = {}
  local rnd = hand.rng(D.seed(key, "slot"))
  local l = self.env.line_height("prose", self.st.hand)
  local tall = h > 3 * l
  local inset = tall and self.sp.s or 0
  if tall then
    local pts = hand.sketch(x, y, w, h, T.radius.s, T.style("frame"), D.seed(key, "slot"))[1]
    ops[#ops + 1] = { op = "stroke", pts = pts, pen = T.pen.fine, color = "grey" }
  end
  local rows = max(1, min(3, floor((h - 2 * inset) / l)))
  for r = 1, rows do
    local len = (w - 2 * inset) * (0.35 + 0.45 * rnd())
    ops[#ops + 1] = { op = "stroke", pts = hand.wave(x + inset, y + inset + (r - 0.5) * l, len, l * 0.1,
      D.seed(key, "wave", r)), pen = T.pen.fine, color = "grey" }
  end
  self:add({ id = id }, x, y, w, h, ops)
  return h
end

--- Paints the children list of `node` as declared by Decl:list.
function Paint:list(node, key, prop)
  local list = B.slots(self.env, node, prop or "children")
  self:children(list, key)
end

function Paint:children(list, key)
  for i, ch in ipairs(list) do
    if ch.slot then
      self:slot(ch.slot, key)
    else
      self:node(ch, key .. "." .. i)
    end
  end
end

function Paint:slot(slot, key)
  local name = "await:" .. slot.name
  local b = self:box(name)
  if b then self:placeholder(name, b.x, b.y, b.w, b.h, key .. "~" .. slot.name) end
end

function Paint:node(node, key)
  if type(node) ~= "table" or not node.type then return end
  key = node.statement or key
  self.key_of[node.id] = key
  if B.status(self.st, node) == "placeholder" then
    local b = self:box(node.id)
    if b then self:placeholder(node.id, b.x, b.y, b.w, b.h, key) end
    return
  end
  local h = H[node.type]
  if h then
    h.paint(self, node, key)
  else
    self.skipped[node.type] = (self.skipped[node.type] or 0) + 1
    self:list(node, key)
  end
end

--- A v1-style handler drawn into the box Clay gave its leaf.
function Paint:measured(node, key, fn)
  local b = self:box(node.id)
  if not b then return end
  fn(self, node, b.x, b.y, b.w, key)
end

-- The layout -----------------------------------------------------------------------------------

--- Lays out `root` with Clay. Returns the Clay result, the state and the
--- paint context's origin, or nil and why.
function B.run(root, env, st, declare_page)
  local ok, why = F.available()
  if not ok then return nil, why end
  st.hand = B.hand_of(env.card)
  local prev
  local res
  for pass = 1, B.MAX_PASSES do
    local c = setmetatable({ env = env, st = st, sp = st.sp, prev = prev, assumed = {}, cw = { "grow" },
      avail = env.width }, Decl)
    local r, err = F.layout({ w = env.width, measure = measurer(st) }, function(Dd)
      c.D = Dd
      declare_page(c, root)
    end)
    if not r then return nil, err end
    res = r
    st.passes = pass
    local stable = true
    for _, a in ipairs(c.assumed) do
      if a.check then
        if not a.check(r) then stable = false end
      elseif a.what == "w" then
        local b = r.boxes[a.name]
        if b and math.abs(floor(b[3] + 0.5) - a.value) > 0 then stable = false end
      end
    end
    if stable then break end
    prev = r
  end
  return res
end

return B
