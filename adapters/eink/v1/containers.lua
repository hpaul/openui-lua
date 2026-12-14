--[[
FROZEN copy of the v1 handlers for adapters/eink/layout_v1.lua (parity test only,
deleted with it).

Components of the e-ink layout that place other components: Stack, Card,
SectionBlock, Accordion, Tabs and Carousel.

Each handler is function(page, node, x, y, w, key) -> height; see
adapters/eink/layout.lua for the page, its items and the streaming rules.
Pure Lua: no host calls, no globals.
]]

local js = require("openui.js")
local T = require("eink.tokens")
local hand = require("eink.hand")
local D = require("eink.draw")

-- v1 drew rings without a pen phase (eink.draw's ring has one now).
local function ring_v1(ops, cx, cy, rx, ry, s)
  D.strokes(ops, hand.ellipse(cx, cy, rx, ry, T.style("mark"), s), T.pen.medium)
end

local str, filled, wrap, seed, strokes = D.str, D.filled, D.wrap, D.seed, D.strokes
local text_lines, text_line, lh, ring = D.text_lines, D.text_line, D.lh, ring_v1

local H = {}

function H.Stack(page, node, x, y, w, key)
  if node.props.direction == "row" then return page:row(node, x, y, w, key, page.sp.s) end
  return page:column(node, x, y, w, key, page.sp.m)
end

function H.Card(page, node, x, y, w, key)
  if not node.parent then
    -- The answer's outer card is the page itself: no frame.
    local item = page:add(node, x, y, w, 0)
    local h = page:column(node, x, y, w, key, page.sp.m)
    page:finish(item, h)
    return h
  end
  local pad = page.sp.s
  local item = page:add(node, x, y, w, 0)
  local h = pad
  local title = filled(node.props.title)
  if title then
    local l = lh(page, "label")
    local lines = wrap(page.env, title, "label", w - 2 * pad, true)
    text_lines(item.ops, lines, x + pad, y + h, l, "label", true)
    h = h + #lines * l + page.sp.xs
  end
  local ch = page:column(node, x + pad, y + h, w - 2 * pad, key, page.sp.s)
  h = math.max(h + ch + pad, page.min_h[node.id] or 0)
  strokes(item.ops, hand.sketch(x, y, w, h, T.radius.m, T.style("frame"), seed(key, "frame")), T.pen.medium)
  page:finish(item, h)
  return h
end

--- Sections that fold on a screen are all open on paper: each title gets
--- a small hand chevron pointing down (an open fold), its content lines up
--- under the title, and a fine pen rule separates the sections.
local function sections(page, node, x, y, w, key, kind)
  local item = page:add(node, x, y, w, 0)
  local l = lh(page, "label")
  local cw = l * 0.42
  local tx = x + cw + page.sp.s
  local h = 0
  local first = true
  for i, sec in ipairs(node.children) do
    if sec.type == kind then
      if not first then
        strokes(item.ops, hand.line(x, y + h, x + w, y + h, T.style("rule"), seed(key, "between", i)), T.pen.fine)
        h = h + page.sp.s
      end
      first = false
      local sy = y + h
      local title = str(sec.props.trigger) or ""
      local sec_item = page:add(sec, x, sy, w, 0)
      local my = sy + l * 0.42
      local st = T.style("mark")
      strokes(sec_item.ops, hand.line(x, my, x + cw / 2, my + cw * 0.55, st, seed(key, "chev1", i)), T.pen.medium)
      strokes(sec_item.ops, hand.line(x + cw / 2, my + cw * 0.55, x + cw, my, st, seed(key, "chev2", i)), T.pen.medium)
      local lines = wrap(page.env, title, "label", w - (tx - x), true)
      text_lines(sec_item.ops, lines, tx, sy, l, "label", true)
      local ch = #lines * l + page.sp.xs
      for j, c in ipairs(sec.children) do
        local cy = page:place(c, tx, sy + ch, w - (tx - x), key .. "." .. i .. "." .. j)
        if cy > 0 then ch = ch + cy + page.sp.xs end
      end
      page:finish(sec_item, ch)
      h = h + ch + page.sp.s
    end
  end
  h = h > 0 and h - page.sp.s or 0
  page:finish(item, h)
  return h
end

function H.SectionBlock(page, node, x, y, w, key) return sections(page, node, x, y, w, key, "SectionItem") end
function H.Accordion(page, node, x, y, w, key) return sections(page, node, x, y, w, key, "AccordionItem") end

--- The page the host keeps for a Tabs or Carousel (1 by default).
local function selected(page, key, n)
  local sel = page.env.selected and page.env.selected[key] or 1
  if sel < 1 or sel > n then sel = 1 end
  return sel
end

--- Tabs: the tab names in a row, the open one circled; only its content
--- is drawn. Tapping a name opens it (the host keeps which one is open).
function H.Tabs(page, node, x, y, w, key)
  local tabs = {}
  for _, c in ipairs(node.children) do
    if c.type == "TabItem" then tabs[#tabs + 1] = c end
  end
  if #tabs == 0 then return 0 end
  local sel = selected(page, key, #tabs)
  local item = page:add(node, x, y, w, 0)
  local l = lh(page, "label")
  local cx = x
  local pad = page.sp.s
  for i, tab in ipairs(tabs) do
    local name = str(tab.props.trigger) or str(tab.props.value) or str(i)
    local tw = page.env.text_width(name, "label", i == sel)
    local ops = {}
    text_line(ops, name, cx + pad, y + page.sp.xs, "label", i == sel)
    if i == sel then
      ring(ops, cx + pad + tw / 2, y + page.sp.xs + l / 2, tw / 2 + pad, l / 2 + page.sp.xs, seed(key, "tab", i))
    end
    local tap = page:add({ id = "tab:" .. key .. ":" .. i }, cx, y, tw + 2 * pad, l + 2 * page.sp.xs, ops, "page")
    tap.key, tap.page = key, i
    cx = cx + tw + 2 * pad + page.sp.s
  end
  local h = l + 2 * page.sp.xs + page.sp.s
  for j, c in ipairs(tabs[sel].children) do
    local ch = page:place(c, x, y + h, w, key .. "." .. sel .. "." .. j)
    if ch > 0 then h = h + ch + page.sp.s end
  end
  h = h - page.sp.s
  page:finish(item, h)
  return h
end

--- Carousel: one slide at a time in a hand frame, with "1 / 3" and two
--- hand arrows to turn slides (the host keeps which slide shows).
function H.Carousel(page, node, x, y, w, key)
  local slides = {}
  if js.is_array(node.props.children) then
    for _, slide in ipairs(node.props.children) do
      if js.is_array(slide) then slides[#slides + 1] = slide end
    end
  end
  if #slides == 0 then return 0 end
  local sel = selected(page, key, #slides)
  local item = page:add(node, x, y, w, 0)
  local pad = page.sp.s
  local h = pad
  for j, c in ipairs(slides[sel]) do
    local ch = page:place(c, x + pad, y + h, w - 2 * pad, key .. "." .. sel .. "." .. j)
    if ch > 0 then h = h + ch + page.sp.s end
  end
  local l = lh(page, "label")
  local count = sel .. " / " .. #slides
  local cw = page.env.text_width(count, "label")
  local ny = y + h
  text_line(item.ops, count, x + (w - cw) / 2, ny, "label")
  local st = T.style("mark")
  local function arrow(ax, dir, i)
    local ops = {}
    local my = ny + l / 2
    strokes(ops, hand.line(ax - 18 * dir, my, ax + 18 * dir, my, st, seed(key, "arrow", i)), T.pen.medium)
    strokes(ops, hand.line(ax + 6 * dir, my - 10, ax + 18 * dir, my, st, seed(key, "head", i)), T.pen.medium)
    strokes(ops, hand.line(ax + 6 * dir, my + 10, ax + 18 * dir, my, st, seed(key, "head2", i)), T.pen.medium)
    local target = sel + dir
    if target < 1 then target = #slides elseif target > #slides then target = 1 end
    local tap = page:add({ id = "slide:" .. key .. ":" .. dir }, ax - 30, ny - 6, 60, l + 12, ops, "page")
    tap.key, tap.page = key, target
  end
  arrow(x + (w - cw) / 2 - 50, -1, 1)
  arrow(x + (w + cw) / 2 + 50, 1, 2)
  h = h + l + pad
  strokes(item.ops, hand.sketch(x, y, w, h, T.radius.m, T.style("frame"), seed(key, "frame")), T.pen.medium)
  page:finish(item, h)
  return h
end

return H
