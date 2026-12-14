--[[
FROZEN copy of the v1 handlers for adapters/eink/layout_v1.lua (parity test only,
deleted with it).

Lists and tables of the e-ink layout: Steps, Table, FollowUpBlock and
ListBlock.

Each handler is function(page, node, x, y, w, key) -> height; see
adapters/eink/layout.lua for the page, its items and the streaming rules.
Pure Lua: no host calls, no globals.
]]

local T = require("eink.tokens")
local hand = require("eink.hand")
local D = require("eink.draw")

-- v1 drew rings without a pen phase (eink.draw's ring has one now).
local function ring_v1(ops, cx, cy, rx, ry, s)
  D.strokes(ops, hand.ellipse(cx, cy, rx, ry, T.style("mark"), s), T.pen.medium)
end

local str, filled, strings, wrap, seed = D.str, D.filled, D.strings, D.wrap, D.seed
local strokes, text_lines, text_line, centred, lh = D.strokes, D.text_lines, D.text_line, D.centred, D.lh
local ring, ink_dot = ring_v1, D.ink_dot

local H = {}

--- Steps side by side: numbered hand circles joined by a line, each title
--- and its details centred under its circle.
function H.Steps(page, node, x, y, w, key)
  local items = {}
  for _, c in ipairs(node.children) do
    if c.type == "StepsItem" then items[#items + 1] = c end
  end
  local n = #items
  if n == 0 then return 0 end
  local ll, dl = lh(page, "label"), lh(page, "data")
  local d = ll
  local cw = w / n
  local ops, h = {}, 0
  for i, it in ipairs(items) do
    local cx = x + (i - 0.5) * cw
    ring(ops, cx, y + d / 2, d / 2, d / 2, seed(key, "step", i))
    centred(page, ops, str(i), cx, y, "label", true)
    if i < n then
      strokes(ops, hand.line(cx + d / 2 + 8, y + d / 2, cx + cw - d / 2 - 8, y + d / 2, T.style("rule"),
        seed(key, "link", i)), T.pen.fine)
    end
    local ty = y + d + page.sp.xs
    local title = wrap(page.env, str(it.props.title) or "", "label", cw - page.sp.s, true)
    for j, line in ipairs(title) do centred(page, ops, line, cx, ty + (j - 1) * ll, "label", true) end
    local th = #title * ll
    local det = filled(it.props.details)
    if det then
      local lines = wrap(page.env, det, "data", cw - page.sp.s)
      for j, line in ipairs(lines) do centred(page, ops, line, cx, ty + th + (j - 1) * dl, "data") end
      th = th + #lines * dl
    end
    h = math.max(h, d + page.sp.xs + th)
  end
  page:add(node, x, y, w, h, ops)
  return h
end

--- A table in a hand frame: a bold header, a pen rule under it, fine rules
--- between rows. Columns share the width by how much they hold.
function H.Table(page, node, x, y, w, key)
  local cols, cells = {}, {}
  local rows = 0
  for _, c in ipairs(node.children) do
    if c.type == "Col" then
      cols[#cols + 1] = c
      local list = strings(c.props.data)
      cells[#cols] = list
      rows = math.max(rows, #list)
    end
  end
  if #cols == 0 then return 0 end
  local pad = page.sp.s
  local ll, dl = lh(page, "label"), lh(page, "data")
  local want, total = {}, 0
  for ci, c in ipairs(cols) do
    local m = page.env.text_width(str(c.props.label) or "", "label", true)
    for _, s in ipairs(cells[ci]) do m = math.max(m, page.env.text_width(s, "data")) end
    want[ci] = m + 2 * pad
    total = total + want[ci]
  end
  local k = w / total
  local ops = {}
  local cx = x
  local hy = y + page.sp.xs
  local colx = {}
  for ci, c in ipairs(cols) do
    colx[ci] = cx
    text_line(ops, str(c.props.label) or "", cx + pad, hy, "label", true)
    cx = cx + want[ci] * k
  end
  local ry = hy + ll + page.sp.xs
  strokes(ops, hand.line(x + 8, ry, x + w - 8, ry, T.style("rule"), seed(key, "head")), T.pen.medium)
  local rowh = dl + page.sp.s
  for r = 1, rows do
    local ty = ry + page.sp.xs + (r - 1) * rowh
    for ci = 1, #cols do text_line(ops, cells[ci][r] or "", colx[ci] + pad, ty, "data") end
    if r < rows then
      local ly = ty + dl + page.sp.s / 2
      strokes(ops, hand.line(x + 8, ly, x + w - 8, ly, T.style("rule"), seed(key, "row", r)), T.pen.fine)
    end
  end
  local h = ry - y + page.sp.xs + rows * rowh
  strokes(ops, hand.sketch(x, y, w, h, T.radius.s, T.style("frame"), seed(key, "frame")), T.pen.medium)
  page:add(node, x, y, w, h, ops)
  return h
end

--- Suggested next questions, each after a hand-drawn arrow.
function H.FollowUpBlock(page, node, x, y, w, key)
  local item = page:add(node, x, y, w, 0)
  local l = lh(page, "prose")
  local h = 0
  for i, it in ipairs(node.children) do
    if it.type == "FollowUpItem" then
      local ops, iy = {}, y + h
      local my, aw = iy + l * 0.55, 44
      local st = T.style("mark")
      strokes(ops, hand.line(x, my, x + aw, my, st, seed(key, "arrow", i)), T.pen.medium)
      strokes(ops, hand.line(x + aw - 14, my - 10, x + aw, my, st, seed(key, "head1", i)), T.pen.medium)
      strokes(ops, hand.line(x + aw - 14, my + 10, x + aw, my, st, seed(key, "head2", i)), T.pen.medium)
      local tx = x + aw + page.sp.s
      local lines = wrap(page.env, str(it.props.text) or "", "prose", w - (tx - x))
      text_lines(ops, lines, tx, iy, l, "prose")
      local row = page:add(it, x, iy, w, #lines * l, ops, "follow")
      row.text = str(it.props.text)
      h = h + #lines * l + page.sp.xs
    end
  end
  h = h > 0 and h - page.sp.xs or 0
  page:finish(item, h)
  return h
end

--- A list with numbers or hand dots; an item's action label is an
--- underlined word at the end, tapped to run the item's action.
function H.ListBlock(page, node, x, y, w, key)
  local numbered = node.props.variant == "number"
  local item = page:add(node, x, y, w, 0)
  local l, dl = lh(page, "label"), lh(page, "data")
  local h, n = 0, 0
  -- The marker column fits the widest number.
  local count = 0
  for _, it in ipairs(node.children) do
    if it.type == "ListItem" then count = count + 1 end
  end
  local mw = (numbered and page.env.text_width(count .. ".", "label", true) or l * 0.3) + page.sp.s
  for i, it in ipairs(node.children) do
    if it.type == "ListItem" then
      n = n + 1
      local ops, iy = {}, y + h
      if numbered then
        text_line(ops, n .. ".", x, iy, "label", true)
      else
        local q = l * 0.12
        ink_dot(ops, x + 6, iy + l / 2 - q, q, seed(key, "dot", i))
      end
      local tx = x + mw
      local act = str(it.props.actionLabel)
      local lines = wrap(page.env, str(it.props.title) or "", "label", w - mw, true)
      text_lines(ops, lines, tx, iy, l, "label", true)
      local ih = #lines * l
      local tap = nil
      if act then
        -- The action word follows the title, a short gap away, so it reads
        -- as part of the item; it wraps under the title when it does not fit.
        local aw = page.env.text_width(act, "label", true)
        local ax = tx + page.env.text_width(lines[#lines], "label", true) + page.sp.m
        local ay = iy + (#lines - 1) * l
        if ax + aw > x + w then ax, ay, ih = tx, iy + ih, ih + l end
        text_line(ops, act, ax, ay, "label", true)
        strokes(ops, hand.line(ax, ay + l, ax + aw, ay + l, T.style("mark"), seed(key, "act", i)), T.pen.medium)
        tap = "press"
      end
      local sub = filled(it.props.subtitle)
      if sub then
        local sl = wrap(page.env, sub, "data", w - mw)
        text_lines(ops, sl, tx, iy + ih, dl, "data")
        ih = ih + #sl * dl
      end
      page:add(it, x, iy, w, ih, ops, tap)
      h = h + ih + page.sp.s
    end
  end
  h = h > 0 and h - page.sp.s or 0
  page:finish(item, h)
  return h
end

return H
