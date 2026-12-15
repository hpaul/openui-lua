--[[
Lays out an OpenUI program tree (a session's nodes, core/API.md) as hand-drawn
e-ink items, following docs/eink/handwriting.md section 12. The boxes come
from Clay (adapters/eink/clay.lua, adapters/eink/box.lua); the drawing is
the adapter's own hand code (eink.hand, eink.draw, components/*.lua), so
Clay only says where things go and where lines break (plan §3.7).

  local layout = require("eink.layout")
  local page = layout.build(session:root(), {
    x = 48, y = 120, width = 1168,
    text_width = function(text, role, bold, hand) return px end, -- from the host
    line_height = function(role, hand) return px end,            -- from the host
    scale = 1,  -- optional: spacing scale, for example 0.6 for a compact answer
    whole = true, -- optional, while streaming: see "Streaming" below
    selected = {}, -- optional: host-kept page of each Tabs or Carousel and open
                   -- item of each fold, by key (the "page" taps below)
    can_image = function(src) return bool end, -- optional: the host can show it
    below = { [node_id] = y }, -- optional: node starts no higher than y (see "Below")
    card = "ab-3", -- optional: the card or page id; it picks the prose hand
    fit = { min = 320, max = 800 }, -- optional: a content-sized card (width = max)
    log = function(message) end, -- optional: told once why a page could not be laid out
  })

`page.items` is a list of plain tables, parents before children:

  { id = 4, x =, y =, w =, h =, pb = { x, y, w, h }, seedkey = "trip", tap = nil or a kind below,
    ops = { { op = "stroke", pts = { x1, y1, ... }, pen = 3, phase = 1.2 },
        { op = "text", text = "...", x =, y =, role = "prose", bold = true, color = "paper",
          font = "caveat", words = { { text =, x =, dy =, scale = }, ... } },
        { op = "fill", pts = { x1, y1, ... } } } }   -- a closed shape filled with ink

Ink is the default colour; a text may be "grey" or "paper", a stroke "grey"
and a fill "paper". A stroke may also have dash = true or taper = false;
`phase` fixes its pen-pressure pattern, so a part that moves keeps its line
widths. An image op is { op = "image", src =, x =, y =, w =, h = }.

A text op is one line; `font` is the hand it is written in (prose and
heading roles; nil for the label, data and code fonts), and `words` places
each word: its x, a baseline shift `dy` and a size `scale`, seeded per word,
so handwriting does not look printed (plan §16; tokens T.vary). Headings
have no `words`: they stay as written, so their underline fits. A host that
ignores `words` draws the line at x, y.

`seedkey` is the item's seed key (its statement name, or its parent's key
and its index), from which the per-word variation is seeded.

`pb` is the paint box: the layout box grown by everything the item's ink
reaches outside it (stroke nibs, frame wobble, text overhang; plan §17).
Clear, refresh and snapshot by paint box, never by layout box.

`tap` says what a tap on the item does; the host carries it out:

  "press"   run the node's action: session:press(id) (Button, a ListItem
            with an action or an action label: the whole row)
  "write"   the reader writes the field's value: session:write(id, value)
            (Input, TextArea, DatePicker)
  "choose"  pick an option: session:write(target, value), where `target` is
            the group's node id and `value` the option's value (RadioItem,
            SelectItem)
  "toggle"  flip check box `name` in the object value of node `target`
            (CheckBoxItem, SwitchItem)
  "slide"   move the knob of Slider `id`; `min`, `max`, `step` and `value`
            are the scale as drawn
  "page"    show page `page` of the Tabs or Carousel drawn under `key`, or
            open or close a fold: the title row of an AccordionItem (key:
            the Accordion's; page: the item to open, 0 to close it, as only
            one is open; the first by default) or of a SectionItem of a
            foldable SectionBlock (key: the SectionBlock's key, ".", the
            section's index; page: 1 open, 0 closed; the first section is
            open by default). The host keeps it and passes it back in
            env.selected[key]; a value that is not a whole number in range
            means the default
  "follow"  send `text` to the assistant (FollowUpItem)

`page.boxes[id]` is the item box of node `id`, `page.bottom` the y below the
last item, `page.width` the page's width (with env.fit, the card's width),
`page.pb` the union of the paint boxes, `page.skipped[type]` counts nodes
this adapter cannot draw yet. Their children are still laid out, so no
content is lost.

When Clay is missing or the page breaks a limit (adapters/eink/clay.lua),
the page is a plain hand-written card that says so and shows the start of
the page's text: `page.error` says why. There is no second layout engine
(plan D2).

The result holds no node references, so a host can keep it as a snapshot of
what is on the screen while the session moves on.

Flex: Stack and Card honour direction, gap, align, justify and wrap
(components/containers.lua). Children of a row take their content's width,
Cards in a row share it; across, children stretch unless `align` says
otherwise, so cards in one row get one height and read as a grid.

Streaming (env.whole): a component is drawn only once its statement is
complete; until then a placeholder holds its place, as tall as what has
arrived so far. Text shows whole lines only. Children that are named but
not written yet (node.awaiting, core/API.md) get a placeholder in their
place too, so a row keeps its columns and nothing jumps when they arrive.
A placeholder is an item with `placeholder = true` and no ops: it draws
nothing. Items are in reading order, so the first placeholder is where the
next text goes (a host may show waiting dots there: eink.canvas.spinner
next_spot).

Below (env.below): a node listed there is placed no higher than its y; the
space above it is left empty and counts in its parent's height, so what
follows moves down with it. A host uses it to start the parts an edit added
under the user's handwriting on a page. A name that is not written yet
(node.awaiting, drawn as a placeholder) is listed as "await:<name>".
Without env.below nothing changes.

Seeds come from the statement name and the child index, never from position
or time, so a shape that moves or grows keeps its own hand.

Each component type has its declare and paint in one module of
adapters/eink/components/ (text, forms, containers, lists, charts, images);
adapters/eink/box.lua has the machinery and adapters/eink/draw.lua the
drawing helpers they share. To add a component, write it in the matching
module; if it streams as text or draws its own items, also add its name to
LINE_BY_LINE or SELF_DRAWN in box.lua.

Pure Lua over the Clay facade: no host calls, no globals.
]]

local T = require("eink.tokens")
local hand = require("eink.hand")
local D = require("eink.draw")
local B = require("eink.box")
local bleed = require("eink.bleed")

local floor, max, min = math.floor, math.max, math.min

local L = {}

B.register(require("eink.components.text"))
B.register(require("eink.components.forms"))
B.register(require("eink.components.containers"))
B.register(require("eink.components.lists"))
B.register(require("eink.components.charts"))
B.register(require("eink.components.images"))

--- The env with the card's hand filled in where a caller leaves it out, so
--- every measure of a prose role is made in the font the card draws with.
local function with_hand(env, h)
  local e = {}
  for k, v in pairs(env) do e[k] = v end
  local tw, lh = env.text_width, env.line_height
  local function hand_of(role, given)
    if given ~= nil then return given end
    if role == "heading" then return T.heading_hand end
    local t = T.type[role] or T.type.prose
    if t.font == "prose" then return h end
    return nil
  end
  e.text_width = function(text, role, bold, given) return tw(text, role, bold, hand_of(role, given)) end
  e.line_height = function(role, given) return lh(role, hand_of(role, given)) end
  return e
end

local function has_wide(node)
  if type(node) ~= "table" then return false end
  local h = B.H[node.type]
  if h and h.wide then return true end
  for _, ch in ipairs(node.children or {}) do
    if has_wide(ch) then return true end
  end
  return false
end

local function declare_page(c, root)
  local env = c.env
  local fit = type(env.fit) == "table"
  local w = { "fixed", env.width }
  if fit then
    local lo = D.clamp(D.number(env.fit.min, 320), 1, env.width)
    w = { "fit", lo, env.width }
    -- Leaves that draw themselves (charts, images, tables) have no content
    -- Clay can see: a strut asks for the width they would like.
    if c.st.strut == nil then
      c.st.strut = has_wide(root) and D.clamp(c:intrinsic(root), lo, env.width) or 0
    end
  end
  c:open("page", { dir = "col", w = w })
  if fit and c.st.strut > 0 then c.D.leaf{ w = { "fixed", c.st.strut }, h = { "fixed", 0 } } end
  if root then c:within({ "grow" }, nil, env.width, function() c:node(root, "root") end) end
  c:close()
end

-- After the paint ----------------------------------------------------------------------------

--- Strokes without a seeded phase get one from where they start inside
--- their item, so the item can move without changing its line widths.
local function phases(items)
  for _, item in ipairs(items) do
    for _, op in ipairs(item.ops) do
      if op.op == "stroke" and op.phase == nil and op.pts and #op.pts >= 2 then
        -- Whole numbers until the last division (a float % differs in its
        -- last bits between LuaJIT and Lua 5.x).
        local q = floor((op.pts[1] - item.x) * 37 + (op.pts[2] - item.y) * 71 + 0.5)
        op.phase = (q % 6283) / 1000
      end
    end
  end
end

--- Each word of a handwritten line (not a heading) gets its own seeded
--- baseline, size and gap (plan §16). The word keeps its slot: it is centred where the line's
--- measure put it, and grows by at most a quarter space each side.
local function vary(items, env, st)
  local card = type(env.card) == "string" and env.card or ""
  local V = T.vary
  for _, item in ipairs(items) do
    local k = 0
    local base = card .. "/" .. tostring(item.seedkey or item.id) .. "/"
    for _, op in ipairs(item.ops) do
      if op.op == "text" and op.role ~= "code" and type(op.text) == "string" then
        op.font = B.role_hand(st, op.role)
      end
      -- Headings keep their line as drawn, so the hand-drawn underline under
      -- them fits it exactly (the user's favourite look, 14 Dec 2026).
      if op.op == "text" and op.role ~= "code" and op.role ~= "heading" and type(op.text) == "string" then
        local h = op.font
        local space = env.text_width(" ", op.role, op.bold, h)
        local lh = env.line_height(op.role, h)
        local words = {}
        local x = op.x
        local pos = 1
        while true do
          local s, e = op.text:find("%S+", pos)
          if not s then break end
          if s > pos then x = x + space * (s - pos) end
          local word = op.text:sub(s, e)
          k = k + 1
          local r = hand.rng(hand.seed(base .. k))
          local ww = env.text_width(word, op.role, op.bold, h)
          local dy = floor((r() * 2 - 1) * V.baseline * lh + 0.5)
          local sc = 1 + (r() * 2 - 1) * V.size
          if ww > 0 then sc = min(sc, 1 + 0.5 * space / ww) end
          sc = floor(sc * 100 + 0.5) / 100
          local dx = (r() * 2 - 1) * V.space * space * 0.5
          words[#words + 1] = { text = word, x = floor(x + (ww - ww * sc) / 2 + dx + 0.5), dy = dy, scale = sc }
          x = x + ww
          pos = e + 1
        end
        op.words = words
      end
    end
  end
end

--- The paint box of every item: its box grown by its ink (plan §17).
local function paint_boxes(items, env)
  local all
  for _, item in ipairs(items) do
    local x0, y0, x1, y1 = item.x, item.y, item.x + (item.w or 0), item.y + (item.h or 0)
    for _, op in ipairs(item.ops) do
      if (op.op == "stroke" or op.op == "fill") and op.pts then
        local r = op.op == "stroke" and bleed.nib(op.pen or T.pen.medium, op.taper ~= false) or 0
        for i = 1, #op.pts - 1, 2 do
          local px, py = op.pts[i], op.pts[i + 1]
          if px - r < x0 then x0 = px - r end
          if px + r > x1 then x1 = px + r end
          if py - r < y0 then y0 = py - r end
          if py + r > y1 then y1 = py + r end
        end
      elseif op.op == "text" then
        local lh = env.line_height(op.role, op.font)
        local tb = bleed.of("text", { size = lh })
        local tw = env.text_width(op.text, op.role, op.bold, op.font) * (1 + T.vary.size)
        x0, y0 = min(x0, op.x - tb.l), min(y0, op.y - tb.t)
        x1, y1 = max(x1, op.x + tw + tb.r), max(y1, op.y + lh + tb.b)
      elseif op.op == "image" then
        x0, y0 = min(x0, op.x), min(y0, op.y)
        x1, y1 = max(x1, op.x + op.w), max(y1, op.y + op.h)
      end
    end
    x0, y0 = floor(x0), floor(y0)
    item.pb = { x = x0, y = y0, w = math.ceil(x1) - x0, h = math.ceil(y1) - y0 }
    if all then
      local ax1, ay1 = max(all.x + all.w, item.pb.x + item.pb.w), max(all.y + all.h, item.pb.y + item.pb.h)
      all.x, all.y = min(all.x, item.pb.x), min(all.y, item.pb.y)
      all.w, all.h = ax1 - all.x, ay1 - all.y
    else
      all = { x = item.pb.x, y = item.pb.y, w = item.pb.w, h = item.pb.h }
    end
  end
  return all
end

-- The error card ------------------------------------------------------------------------------

L.ERROR_TEXT = "This answer could not be laid out."
L.ERROR_CHARS = 200 -- characters of the page's own text shown under it

local function visible_text(root, out, n)
  if type(root) ~= "table" or n.left <= 0 then return end
  for _, k in ipairs({ "title", "text", "label", "description", "subtitle", "textMarkdown", "trigger" }) do
    local s = D.filled(root.props and root.props[k])
    if s and n.left > 0 then
      s = s:gsub("%s+", " "):sub(1, n.left)
      out[#out + 1] = s
      n.left = n.left - #s - 1
    end
  end
  for _, ch in ipairs(root.children or {}) do visible_text(ch, out, n) end
end

local logged = {}

local function error_card(root, env, why)
  if not logged[why] then
    logged[why] = true
    if type(env.log) == "function" then pcall(env.log, "openui layout: " .. tostring(why)) end
  end
  local sp = floor(T.space.s * (env.scale or 1) + 0.5)
  local w = env.fit and D.clamp(D.number(env.fit.max, env.width), 1, env.width) or env.width
  local ops = {}
  local ll, pl = env.line_height("label"), env.line_height("prose")
  local h = sp
  for _, line in ipairs(D.wrap(env, L.ERROR_TEXT, "label", w - 2 * sp, true)) do
    D.text_line(ops, line, env.x + sp, env.y + h, "label", true)
    h = h + ll
  end
  local parts = {}
  visible_text(root, parts, { left = L.ERROR_CHARS })
  local preview = table.concat(parts, " ")
  if preview ~= "" then
    h = h + floor(sp / 2)
    for _, line in ipairs(D.wrap(env, preview, "prose", w - 2 * sp)) do
      D.text_line(ops, line, env.x + sp, env.y + h, "prose")
      D.grey(ops)
      h = h + pl
    end
  end
  h = h + sp
  local s = D.seed("error", "frame")
  D.strokes(ops, hand.sketch(env.x, env.y, w, h, T.radius.m, T.style("frame"), s), T.pen.medium, s)
  local item = { id = root and root.id or "error", seedkey = "error", x = env.x, y = env.y, w = w, h = h, ops = ops }
  return { items = { item }, boxes = { [item.id] = { x = env.x, y = env.y, w = w, h = h } }, skipped = {},
    bottom = env.y + h, width = w, error = why }
end

--- Lays out the tree under `root`. See the top of this file.
function L.build(root, env0)
  local env = with_hand(env0, B.hand_of(env0.card))
  local st = B.state(env)
  local res, why = B.run(root, env, st, declare_page)
  local page
  if not res then
    page = error_card(root, env, why)
  else
    local p = setmetatable({ env = env, st = st, sp = st.sp, res = res, ox = env.x, oy = env.y, items = {},
      boxes = {}, skipped = {}, key_of = {} }, B.Paint)
    local ok, err = pcall(function() if root then p:node(root, "root") end end)
    if not ok then
      page = error_card(root, env, "paint: " .. tostring(err))
    else
      local pb = p:box("page")
      local bottom = env.y
      if root and res.boxes[root.id] then
        local b = p:box(root.id)
        bottom = b.y + b.h
      end
      page = { items = p.items, boxes = p.boxes, skipped = p.skipped, bottom = bottom,
        width = pb and pb.w or env.width, passes = st.passes }
    end
  end
  phases(page.items)
  vary(page.items, env, st)
  page.pb = paint_boxes(page.items, env)
  return page
end

--- The component types this adapter draws.
function L.supported()
  local list = {}
  for name in pairs(B.H) do list[#list + 1] = name end
  table.sort(list)
  return list
end

return L
